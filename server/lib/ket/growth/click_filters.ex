defmodule Ket.Growth.ClickFilters do
  @moduledoc """
  Click-counting filters of short links and referral links (05 §14.2): which visits of `/l/<slug>`, `/r/<code>` or
  `redirects.resolve` count as a click. A filtered visit still redirects; it is recorded as
  `$link_click_filtered` / `$referral_click_filtered` with the matched rule instead of the click event.

  Env settings key `link_filters` holds six lists (`normalize/1` validates them):

    * `ua_block` / `ua_allow`: user-agent entries, a case-insensitive substring, or `/regex/` (case-insensitive).
    * `ip_block` / `ip_allow`: IPv4 or IPv6 addresses and CIDRs (`10.0.0.0/8`, `2001:db8::/32`).
    * `presets_block` / `presets_allow`: ids of the shipped user-agent presets (`Ket.Ingest.Bots.presets/0`),
      added by reference so they follow Ket's updates.

  Precedence: a visit that matches any allow entry (UA, IP or preset) counts, even when a block entry matches too;
  else a visit that matches a block entry is filtered; else it counts. An allowlist alone changes nothing.

  `compile/1` turns the lists into matchers once (the UA substrings and preset entries become one
  `:binary.compile_pattern/1`); `Ket.Growth.Redirects` caches the compiled filters per env and node.
  """
  alias Ket.Error
  alias Ket.Ingest.Bots

  @lists ~w(ua_block ua_allow ip_block ip_allow presets_block presets_allow)
  @max_entries 200
  @max_bytes 256
  # the user agent is matched on its first bytes; regexes run with a bounded backtracking budget
  @ua_bytes 1024
  @match_limit 100_000

  @type rule :: %{
          list: String.t(),
          type: String.t(),
          value: String.t(),
          preset: String.t() | nil
        }
  @type compiled :: :none | %{allow: map(), block: map()}

  @doc "The setting's list names."
  def lists, do: @lists

  @doc "The shipped presets (`Ket.Ingest.Bots.presets/0`)."
  def presets, do: Bots.presets()

  @doc "An env's stored filters with every list present (`[]` when unset)."
  @spec get(map() | nil) :: %{String.t() => [String.t()]}
  def get(settings) do
    f = (settings || %{})["link_filters"] || %{}
    Map.new(@lists, &{&1, List.wrap(f[&1])})
  end

  @doc """
  Validates and normalizes filter lists (string or atom keys; absent lists are left out): entries trimmed and
  deduplicated, at most #{@max_entries} per list and #{@max_bytes} bytes each, regexes compiled, IPs and CIDRs
  parsed (CIDRs masked to their network), preset ids known.
  """
  @spec normalize(map()) :: {:ok, %{String.t() => [String.t()]}} | {:error, Error.t()}
  def normalize(given) when is_map(given) do
    given = Map.new(given, fn {k, v} -> {to_string(k), v} end)

    case Map.keys(given) -- @lists do
      [] -> Enum.reduce_while(given, {:ok, %{}}, &put_list/2)
      extra -> invalid("unknown filter lists: #{Enum.join(extra, ", ")}")
    end
  end

  def normalize(_), do: invalid("filters must be an object")

  defp put_list({k, v}, {:ok, acc}) do
    case list(k, v) do
      {:ok, l} -> {:cont, {:ok, Map.put(acc, k, l)}}
      {:error, _} = e -> {:halt, e}
    end
  end

  defp list(k, v) when is_list(v) do
    entries = v |> Enum.map(&trim/1) |> Enum.uniq()

    cond do
      length(entries) > @max_entries ->
        invalid("#{k} holds at most #{@max_entries} entries")

      not Enum.all?(entries, &(is_binary(&1) and &1 != "" and byte_size(&1) <= @max_bytes)) ->
        invalid("#{k}: each entry is a non-empty string of at most #{@max_bytes} bytes")

      true ->
        map_entries(k, entries)
    end
  end

  defp list(k, nil), do: list(k, [])
  defp list(k, _), do: invalid("#{k} must be a list of strings")

  defp trim(s) when is_binary(s), do: String.trim(s)
  defp trim(s), do: s

  defp map_entries(k, entries) do
    Enum.reduce_while(entries, {:ok, []}, fn e, {:ok, acc} ->
      case entry(k, e) do
        {:ok, e} -> {:cont, {:ok, [e | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, l} -> {:ok, l |> Enum.reverse() |> Enum.uniq()}
      e -> e
    end
  end

  defp entry("ua_" <> _ = k, e) do
    case regex(e) do
      nil -> {:ok, e}
      {:ok, _} -> {:ok, e}
      {:error, msg} -> invalid("#{k}: invalid regex #{e} (#{msg})", e)
    end
  end

  defp entry("ip_" <> _ = k, e) do
    case cidr(e) do
      {:ok, {_, _, _, canon}} -> {:ok, canon}
      :error -> invalid("#{k}: #{e} is not an IP address or CIDR", e)
    end
  end

  defp entry("presets_" <> _ = k, e) do
    if Enum.any?(presets(), &(&1.id == e)),
      do: {:ok, e},
      else: invalid("#{k}: unknown preset #{e}", e)
  end

  # `/source/` is a regex, anything else a substring. The source comes from a trusted member (256 bytes at most)
  # and runs with a match limit on visitor input
  # sobelow_skip ["DOS.Regex"]
  defp regex(<<"/", rest::binary>>) when byte_size(rest) >= 2 do
    if String.ends_with?(rest, "/") do
      case Regex.compile(binary_part(rest, 0, byte_size(rest) - 1), "i") do
        {:ok, re} -> {:ok, re}
        {:error, {msg, _}} -> {:error, to_string(msg)}
      end
    end
  end

  defp regex(_), do: nil

  # `{family_bits, network, prefix, canonical}` of an address or CIDR
  defp cidr(s) do
    {addr, prefix} =
      case String.split(s, "/") do
        [a] -> {a, nil}
        [a, p] -> {a, p}
        _ -> {nil, nil}
      end

    with true <- is_binary(addr),
         {:ok, ip} <- :inet.parse_strict_address(String.to_charlist(addr)),
         ip = unmap(ip),
         size = if(tuple_size(ip) == 4, do: 32, else: 128),
         {:ok, bits} <- prefix(prefix, size) do
      net = to_int(ip) |> Bitwise.bsr(size - bits) |> Bitwise.bsl(size - bits)
      text = net |> from_int(tuple_size(ip)) |> :inet.ntoa() |> to_string()

      {:ok,
       {size, Bitwise.bsr(net, size - bits), bits, if(prefix, do: "#{text}/#{bits}", else: text)}}
    else
      _ -> :error
    end
  end

  defp prefix(nil, size), do: {:ok, size}

  defp prefix(p, size) do
    case Integer.parse(p) do
      {n, ""} when n >= 0 and n <= size -> {:ok, n}
      _ -> :error
    end
  end

  # ::ffff:a.b.c.d matches IPv4 entries
  defp unmap({0, 0, 0, 0, 0, 0xFFFF, a, b}),
    do: {Bitwise.bsr(a, 8), Bitwise.band(a, 255), Bitwise.bsr(b, 8), Bitwise.band(b, 255)}

  defp unmap(ip), do: ip

  defp to_int({_, _, _, _} = ip), do: ip |> Tuple.to_list() |> Enum.reduce(0, &(&2 * 256 + &1))
  defp to_int(ip), do: ip |> Tuple.to_list() |> Enum.reduce(0, &(&2 * 65_536 + &1))

  defp from_int(n, 4), do: <<n::32>> |> :binary.bin_to_list() |> List.to_tuple()
  defp from_int(n, 8), do: List.to_tuple(for <<(x::16 <- <<n::128>>)>>, do: x)

  @doc "Compiles stored filter lists (as `get/1` returns them) into matchers; `:none` when nothing blocks."
  @spec compile(map()) :: compiled()
  def compile(f) do
    if f["ua_block"] == [] and f["ip_block"] == [] and f["presets_block"] == [] do
      :none
    else
      %{
        allow: side("allow", f["ua_allow"], f["ip_allow"], f["presets_allow"]),
        block: side("block", f["ua_block"], f["ip_block"], f["presets_block"])
      }
    end
  end

  defp side(list, ua, ip, preset_ids) do
    {res, subs} = Enum.split_with(ua, &match?({:ok, _}, regex(&1)))
    chosen = Enum.filter(presets(), &(&1.id in preset_ids))

    # custom entries first: a needle both custom and in a preset reports the custom entry
    needles =
      Enum.map(subs, &{String.downcase(&1, :ascii), {nil, &1}}) ++
        for p <- chosen, e <- p.ua, do: {String.downcase(e, :ascii), {p.id, e}}

    needles = Enum.uniq_by(needles, &elem(&1, 0))

    %{
      list: list,
      subs:
        if(needles != [],
          do: {:binary.compile_pattern(Enum.map(needles, &elem(&1, 0))), Map.new(needles)}
        ),
      res: for(r <- res, {:ok, re} <- [regex(r)], do: {r, re}),
      ips: for(e <- ip, {:ok, c} <- [cidr(e)], do: c),
      empty_ua: Enum.find_value(chosen, &(&1.empty_ua && &1.id)),
      known_bots: Enum.find_value(chosen, &(&1.known_bots && &1.id))
    }
  end

  @doc """
  Whether a visit with user agent `ua` and IP `ip` (a string; either may be nil) counts: `{:count, nil}`,
  `{:count, allow_rule}` (an allow entry overrode `block_rule`; the third element) or `{:filtered, block_rule}`.
  """
  @spec check(compiled(), String.t() | nil, String.t() | nil) ::
          {:count, nil} | {:count, rule(), rule()} | {:filtered, rule()}
  def check(:none, _ua, _ip), do: {:count, nil}

  def check(%{allow: allow, block: block}, ua, ip) do
    visit = visit(ua, ip)

    case match(block, visit) do
      nil ->
        {:count, nil}

      blocked ->
        case match(allow, visit) do
          nil -> {:filtered, blocked}
          allowed -> {:count, allowed, blocked}
        end
    end
  end

  defp visit(ua, ip) do
    ua = if is_binary(ua), do: binary_part(ua, 0, min(byte_size(ua), @ua_bytes)), else: ""

    ip =
      with true <- is_binary(ip),
           {:ok, addr} <- :inet.parse_strict_address(String.to_charlist(ip)) do
        addr = unmap(addr)
        {if(tuple_size(addr) == 4, do: 32, else: 128), to_int(addr)}
      else
        _ -> nil
      end

    %{ua: ua, lower: String.downcase(ua, :ascii), ip: ip}
  end

  defp match(side, v) do
    ip(side, v) || sub(side, v) || re(side, v) || empty(side, v) || known(side, v)
  end

  defp ip(_side, %{ip: nil}), do: nil

  defp ip(side, %{ip: {size, n}}) do
    Enum.find_value(side.ips, fn {s, net, bits, text} ->
      if s == size and Bitwise.bsr(n, size - bits) == net, do: rule(side, "ip", text, nil)
    end)
  end

  defp sub(%{subs: nil}, _v), do: nil

  defp sub(%{subs: {pattern, by}} = side, %{lower: lower}) do
    case :binary.match(lower, pattern) do
      {at, len} ->
        {preset, entry} = by[binary_part(lower, at, len)]
        rule(side, "ua", entry, preset)

      :nomatch ->
        nil
    end
  end

  defp re(side, %{ua: ua}) do
    Enum.find_value(side.res, fn {src, re} ->
      if :re.run(ua, re.re_pattern, [{:match_limit, @match_limit}, {:capture, :none}]) == :match,
        do: rule(side, "ua", src, nil)
    end)
  end

  defp empty(%{empty_ua: id} = side, %{ua: ""}) when is_binary(id), do: rule(side, "ua", "", id)
  defp empty(_side, _v), do: nil

  defp known(%{known_bots: id} = side, %{ua: ua}) when is_binary(id) do
    if Bots.known_bot?(ua), do: rule(side, "ua", "", id)
  end

  defp known(_side, _v), do: nil

  defp rule(side, type, value, preset),
    do: %{list: side.list, type: type, value: value, preset: preset}

  defp invalid(msg, entry \\ nil),
    do: {:error, Error.new(:invalid_input, msg, if(entry, do: %{entry: entry}, else: %{}))}
end
