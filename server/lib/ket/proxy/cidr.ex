defmodule Ket.Proxy.CIDR do
  @moduledoc """
  IP and CIDR sets for the trusted-proxy check (12 §3.2): a set is `%{4 | 6 => %{prefix_len => MapSet of prefixes}}`,
  so a lookup is one shift and one `MapSet` probe per distinct prefix length (a handful), whatever the list size.
  IPv4-mapped IPv6 addresses (`::ffff:a.b.c.d`) are matched as IPv4.
  """
  import Bitwise

  @type set :: %{optional(4 | 6) => %{non_neg_integer() => MapSet.t()}}

  @doc "Parses `10.0.0.0/8`, `::1` or `2606:4700::/32` into `{family, prefix, len}`; `:error` for anything else."
  @spec parse(String.t()) :: {:ok, {4 | 6, non_neg_integer(), non_neg_integer()}} | :error
  def parse(text) when is_binary(text) do
    with [addr | rest] when length(rest) <= 1 <- String.split(String.trim(text), "/"),
         {:ok, ip} <- :inet.parse_strict_address(to_charlist(addr)),
         {fam, n} = int(ip),
         bits = bits(fam),
         {:ok, len} <- len(rest, bits) do
      {:ok, {fam, n >>> (bits - len), len}}
    else
      _ -> :error
    end
  end

  def parse(_), do: :error

  defp len([], bits), do: {:ok, bits}

  defp len([l], bits) do
    case Integer.parse(l) do
      {n, ""} when n >= 0 and n <= bits -> {:ok, n}
      _ -> :error
    end
  end

  @doc "True when `text` is an IP or CIDR `parse/1` accepts."
  @spec valid?(String.t()) :: boolean()
  def valid?(text), do: parse(text) != :error

  @doc "A set of the valid entries of `list` (invalid ones are dropped)."
  @spec compile([String.t()]) :: set()
  def compile(list) do
    for text <- list, {:ok, {fam, prefix, len}} <- [parse(text)], reduce: %{} do
      acc ->
        Map.update(acc, fam, %{len => MapSet.new([prefix])}, fn by_len ->
          Map.update(by_len, len, MapSet.new([prefix]), &MapSet.put(&1, prefix))
        end)
    end
  end

  @doc "Whether the address tuple `ip` is in `set`."
  @spec member?(set(), :inet.ip_address()) :: boolean()
  def member?(set, ip) when map_size(set) > 0 and is_tuple(ip) do
    {fam, n} = int(ip)
    bits = bits(fam)

    set
    |> Map.get(fam, %{})
    |> Enum.any?(fn {len, prefixes} -> MapSet.member?(prefixes, n >>> (bits - len)) end)
  end

  def member?(_set, _ip), do: false

  @doc "The number of CIDRs in `set`."
  @spec size(set()) :: non_neg_integer()
  def size(set),
    do:
      set
      |> Map.values()
      |> Enum.flat_map(&Map.values/1)
      |> Enum.map(&MapSet.size/1)
      |> Enum.sum()

  @doc "`::ffff:a.b.c.d` as the IPv4 tuple; any other address unchanged."
  @spec unmap(:inet.ip_address()) :: :inet.ip_address()
  def unmap({0, 0, 0, 0, 0, 0xFFFF, hi, lo}), do: {hi >>> 8, hi &&& 0xFF, lo >>> 8, lo &&& 0xFF}
  def unmap(ip), do: ip

  defp int(ip) do
    case unmap(ip) do
      {a, b, c, d} -> {4, (a <<< 24) + (b <<< 16) + (c <<< 8) + d}
      v6 -> {6, v6 |> Tuple.to_list() |> Enum.reduce(0, &((&2 <<< 16) + &1))}
    end
  end

  defp bits(4), do: 32
  defp bits(6), do: 128
end
