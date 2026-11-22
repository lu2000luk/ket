defmodule Ket.Keys.Grants do
  @moduledoc """
  R-19 key grants (01 §4.5): validation of the stored form, compilation into the cache row, globs and CIDRs.

  Stored form (`api_keys.grants`, ≤ 50 entries), string keys:

      %{"perm" => "flags:write" | "flags:*"}  or  %{"role" => "developer"}
      + %{"envs" => ["env_…"] | "*"}  or  %{"projects" => ["prj_…"] | "*"}     ("*": every project of the org)
      + optional %{"match" => %{"flag" => "checkout-*" | ["a-*", "b"]}}        (matchers below, glob with `*` only)

  Compiled (`compile/2`): `%{resource => [grant], roles: [grant]}`, a grant `{who, scope, match}` with
  `who` = `{:perm, p}` | `{:role, r}`, `scope` = `:all` | `{:projects, set}` | `{:envs, env_set, project_set}`,
  `match` = nil | `%{matcher => [parts]}` (a glob split on `*`). Nothing in it is a regex or a reference, so the row
  can be broadcast to other nodes. `Ket.Authz` evaluates it; whether a permission exists is its business, so an
  unknown permission or role here only never matches (fail closed).
  """

  @matchers ~w(flag script branch insight dashboard)
  @max 50
  @max_ids 100
  @max_patterns 20
  @max_cidrs 100
  @pattern ~r/\A[A-Za-z0-9_.\-\/*:]{1,200}\z/
  @perm ~r/\A[a-z_]+:([a-z_]+|\*)\z/
  @role ~r/\A[a-z_]{1,64}\z/

  def matchers, do: @matchers

  @doc "Validates and normalizes a grant list (atom or string keys): `{:ok, [map]}` or `{:error, message}`."
  @spec validate(term()) :: {:ok, [map()]} | {:error, String.t()}
  def validate(grants) when is_list(grants) and length(grants) <= @max do
    grants
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {g, i}, {:ok, acc} ->
      case grant(stringify(g)) do
        {:ok, n} -> {:cont, {:ok, [n | acc]}}
        {:error, m} -> {:halt, {:error, "grants[#{i}]: #{m}"}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      e -> e
    end
  end

  def validate(list) when is_list(list), do: {:error, "at most #{@max} grants"}
  def validate(_), do: {:error, "must be a list"}

  defp stringify(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), stringify(v)} end)
  defp stringify(l) when is_list(l), do: Enum.map(l, &stringify/1)
  defp stringify(v), do: v

  defp grant(%{} = g) do
    with :ok <- known_keys(g),
         {:ok, who} <- who(g),
         {:ok, scope} <- scope(g),
         {:ok, match} <- match(g["match"]) do
      {:ok,
       who |> Map.merge(scope) |> then(&if(match, do: Map.put(&1, "match", match), else: &1))}
    end
  end

  defp grant(_), do: {:error, "must be an object"}

  defp known_keys(g) do
    case Map.keys(g) -- ~w(perm role envs projects match) do
      [] -> :ok
      extra -> {:error, "unknown fields #{Enum.join(extra, ", ")}"}
    end
  end

  defp who(%{"perm" => _, "role" => _}), do: {:error, "perm and role are exclusive"}

  defp who(%{"perm" => p}) when is_binary(p) do
    if Regex.match?(@perm, p), do: {:ok, %{"perm" => p}}, else: {:error, "bad perm #{inspect(p)}"}
  end

  defp who(%{"role" => r}) when is_binary(r) do
    if Regex.match?(@role, r), do: {:ok, %{"role" => r}}, else: {:error, "bad role #{inspect(r)}"}
  end

  defp who(_), do: {:error, "needs perm or role"}

  defp scope(%{"envs" => _, "projects" => _}), do: {:error, "envs and projects are exclusive"}
  defp scope(%{"envs" => v}), do: ids("envs", v, "env")
  defp scope(%{"projects" => v}), do: ids("projects", v, "prj")
  defp scope(_), do: {:error, "needs envs or projects"}

  defp ids(field, "*", _prefix), do: {:ok, %{field => "*"}}

  defp ids(field, [_ | _] = ids, prefix) when length(ids) <= @max_ids do
    if Enum.all?(ids, &match?({:ok, _}, Ket.ID.decode(&1, prefix))),
      do: {:ok, %{field => Enum.uniq(ids)}},
      else: {:error, "#{field} must be #{prefix}_ ids"}
  end

  defp ids(field, _, prefix),
    do: {:error, "#{field} must be \"*\" or 1..#{@max_ids} #{prefix}_ ids"}

  defp match(nil), do: {:ok, nil}

  defp match(%{} = m) when map_size(m) > 0 do
    Enum.reduce_while(m, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      pats = List.wrap(v)

      cond do
        k not in @matchers ->
          {:halt, {:error, "unknown matcher #{inspect(k)} (#{Enum.join(@matchers, ", ")})"}}

        pats == [] or length(pats) > @max_patterns ->
          {:halt, {:error, "match.#{k} needs 1..#{@max_patterns} patterns"}}

        not Enum.all?(pats, &(is_binary(&1) and Regex.match?(@pattern, &1))) ->
          {:halt, {:error, "match.#{k}: patterns are `[A-Za-z0-9_.-/:*]{1,200}`"}}

        true ->
          {:cont, {:ok, Map.put(acc, k, Enum.uniq(pats))}}
      end
    end)
  end

  defp match(_), do: {:error, "match must be a non-empty object"}

  @doc """
  Compiles a stored grant list. `env_projects` maps `env_…` → `prj_…` (live environments) so an env-scoped grant
  also reaches project-level resources of those projects. `:invalid` for a malformed list (no permission).
  """
  @spec compile(term(), %{String.t() => String.t()}) :: map() | :invalid
  def compile(grants, env_projects \\ %{}) do
    case validate(grants) do
      {:ok, list} ->
        Enum.reduce(list, %{}, fn g, acc ->
          c = {who_c(g), scope_c(g, env_projects), match_c(g["match"])}
          Map.update(acc, index_key(g), [c], &(&1 ++ [c]))
        end)

      {:error, _} ->
        :invalid
    end
  end

  defp index_key(%{"perm" => p}), do: p |> String.split(":") |> hd()
  defp index_key(%{"role" => _}), do: :roles

  defp who_c(%{"perm" => p}), do: {:perm, p}
  defp who_c(%{"role" => r}), do: {:role, r}

  defp scope_c(%{"envs" => "*"}, _), do: :all
  defp scope_c(%{"projects" => "*"}, _), do: :all
  defp scope_c(%{"projects" => ids}, _), do: {:projects, MapSet.new(ids)}

  defp scope_c(%{"envs" => ids}, env_projects),
    do:
      {:envs, MapSet.new(ids),
       ids |> Enum.map(&Map.get(env_projects, &1)) |> Enum.reject(&is_nil/1) |> MapSet.new()}

  defp match_c(nil), do: nil
  defp match_c(m), do: Map.new(m, fn {k, pats} -> {k, Enum.map(pats, &String.split(&1, "*"))} end)

  @doc "Whether a compiled glob (`String.split(pattern, \"*\")`) matches `name`."
  @spec glob?([String.t()], String.t()) :: boolean()
  def glob?([only], name), do: name == only

  def glob?([first | rest], name) do
    String.starts_with?(name, first) and
      tail?(rest, binary_part(name, byte_size(first), byte_size(name) - byte_size(first)))
  end

  defp tail?([last], s), do: String.ends_with?(s, last)
  defp tail?(["" | rest], s), do: tail?(rest, s)

  # leftmost match of each middle part: it leaves the most room for the parts after it
  defp tail?([mid | rest], s) do
    case :binary.match(s, mid) do
      :nomatch -> false
      {pos, len} -> tail?(rest, binary_part(s, pos + len, byte_size(s) - pos - len))
    end
  end

  # -- IP allowlist -------------------------------------------------------------------------------------------------

  @doc "Validates a CIDR list (`10.0.0.0/8`, `2001:db8::/32`, a bare address = one host): normalized strings."
  @spec validate_cidrs(term()) :: {:ok, [String.t()]} | {:error, String.t()}
  def validate_cidrs(list) when is_list(list) and length(list) <= @max_cidrs do
    if Enum.all?(list, &match?({:ok, _}, parse_cidr(&1))),
      do: {:ok, Enum.uniq(list)},
      else: {:error, "must be CIDRs such as 10.0.0.0/8 or 2001:db8::/32"}
  end

  def validate_cidrs(_), do: {:error, "must be a list of at most #{@max_cidrs} CIDRs"}

  @doc "Compiled CIDRs `[{bits_total, network_int, prefix_len}]`; malformed entries are dropped."
  def compile_cidrs(list) when is_list(list),
    do: for(c <- list, {:ok, p} <- [parse_cidr(c)], do: p)

  def compile_cidrs(_), do: []

  defp parse_cidr(c) when is_binary(c) do
    {addr, len} =
      case String.split(c, "/") do
        [a] -> {a, nil}
        [a, l] -> {a, l}
        _ -> {nil, nil}
      end

    with a when is_binary(a) <- addr,
         {:ok, ip} <- :inet.parse_strict_address(String.to_charlist(a)),
         {total, n} = to_int(ip),
         {:ok, len} <- prefix(len, total) do
      shift = total - len
      {:ok, {total, Bitwise.bsl(Bitwise.bsr(n, shift), shift), len}}
    else
      _ -> :error
    end
  end

  defp parse_cidr(_), do: :error

  defp prefix(nil, total), do: {:ok, total}

  defp prefix(s, total) do
    case Integer.parse(s) do
      {n, ""} when n >= 0 and n <= total -> {:ok, n}
      _ -> :error
    end
  end

  @doc "Whether `ip` (a string) is inside one of the compiled CIDRs; an empty list allows any, a nil ip none."
  @spec ip_allowed?(list(), String.t() | nil) :: boolean()
  def ip_allowed?([], _ip), do: true
  def ip_allowed?(_cidrs, nil), do: false

  def ip_allowed?(cidrs, ip) when is_binary(ip) do
    case :inet.parse_strict_address(String.to_charlist(ip)) do
      {:ok, addr} ->
        {total, n} = addr |> unmap() |> to_int()

        Enum.any?(cidrs, fn {t, net, len} ->
          t == total and Bitwise.bsl(Bitwise.bsr(n, t - len), t - len) == net
        end)

      _ ->
        false
    end
  end

  # an IPv4-mapped IPv6 peer (`::ffff:1.2.3.4`, dual-stack listeners) is the IPv4 address
  defp unmap({0, 0, 0, 0, 0, 0xFFFF, hi, lo}),
    do: {Bitwise.bsr(hi, 8), Bitwise.band(hi, 255), Bitwise.bsr(lo, 8), Bitwise.band(lo, 255)}

  defp unmap(ip), do: ip

  defp to_int({a, b, c, d}), do: {32, :binary.decode_unsigned(<<a, b, c, d>>)}

  defp to_int({_, _, _, _, _, _, _, _} = t),
    do: {128, t |> Tuple.to_list() |> Enum.reduce(0, &(Bitwise.bsl(&2, 16) + &1))}
end
