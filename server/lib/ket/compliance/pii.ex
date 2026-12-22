defmodule Ket.Compliance.PII do
  @moduledoc """
  PII detection and redaction at ingest (06 §5.4.2), pure Elixir (spike C-S2 skipped, Milestone E ruling): pure
  functions, no process calls.

  `scrub/4` walks a JSON-like term (maps with string keys, lists, scalars) and scans string values only (never map
  keys). Each string first gets one byte pass (`stats/1`) plus one `:binary.matches/2` for the fixed markers (`eyJ`,
  `://`, key prefixes); most strings exit there with no candidate. Only the candidate detectors run their regex
  and validator:

  | Detector | Class | Prefilter | Validator |
  |---|---|---|---|
  | `url_credentials` | secret | `://` and `@` | userinfo before the host |
  | `sensitive_param` | secret | `=` (at the start or after `?`, `&`, `;`, `#`) | the parameter name, downcased without `-`/`_`, in `@secret_params` (password, token, access_token, code, otp, key, sig, signature, x-amz-signature, oauth_token, client_secret, session, ...) |
  | `auth_header` | secret | map key; `earer` in text | key (downcased, no `-`/`_`) in authorization, cookie, set-cookie, x-api-key, proxy-authorization or `@secret_keys` (password, token, accessToken, client-secret, private_key, passphrase, ...); in text `Bearer <token>` (≥ 12 chars with a digit) |
  | `api_key` | secret | `sk-`, `sk_live_`, `sk_test_`, `rk_live_`, `ghp_`, `github_pat_`, `xox[abp]-`, `AKIA`, `AIza`, `ket_sk_` / `_vk_` / `_pat_` / `_sat_`, `-----BEGIN` | prefix-specific charset and length; PEM private keys only |
  | `jwt` | secret | `eyJ` | 3 base64url segments, the header JSON parses |
  | `credit_card` | secret | ≥ 13 digits in a run (spaces/dashes) | Luhn + IIN length table |
  | `iban` | secret | capitals and ≥ 8 digits | mod-97, 15–34 chars |
  | `us_ssn` | secret | ≥ 9 digits with `-` | area/group/serial rules |
  | `email` | contact | `@` | RFC 5322-lite |
  | `phone` | contact | `+`, or ≥ 10 digits in a run | `+` and 8–15 digits (E.164), or the `(ddd) ddd-dddd` shape |
  | `ip_address` | identifier | 3 dots or 2 colons | `:inet` strict parse (IPv6: ≥ 3 groups) |
  | custom | per rule | none | the env's `:re` pattern with a match limit (fail closed: a value too large or too hard to check is one hit) |

  As built (Milestone E): a bare digit run is never a phone (order ids and epoch timestamps would be); phones need
  `+` or the national separator shape.

  Actions (`Ket.Compliance.PII.Policy`): `redact` → `"[redacted:<detector>]"`, `hash` → `"h:" <> base32(HMAC-SHA256
  (pepper, value))[0..16]` (pseudonymization, not anonymization), `drop_property` (the map entry or list element
  goes), `drop_event` (redacted here; the caller drops the item, `drop_event?/1`), `flag_only` (kept, reported:
  callers add `$pii_detected`, `flagged/1`), `keep` (nothing, not reported).

  `mask/2` is the read side (OD-26, 06 §5.4.3) for callers without `pii:read`: contact values become `j***@e***.com` /
  `+44 *** *** 123`, IPs `[ip]`, anything else found `[masked:<detector>]`; the term keeps its shape.
  """

  alias Ket.Compliance.PII.Policy

  @type finding :: %{
          class: Policy.class(),
          detector: atom() | String.t(),
          path: [String.t()],
          action: Policy.action()
        }

  # names are compared downcased with `-` and `_` removed (`accessToken`, `access-token`, `ACCESS_TOKEN` alike)
  @header_keys ~w(authorization cookie setcookie xapikey proxyauthorization)
  @secret_keys ~w(password passwd pwd passphrase token accesstoken refreshtoken idtoken authtoken oauthtoken
                  sessiontoken securitytoken xamzsecuritytoken secret clientsecret apikey apisecret privatekey
                  credential credentials auth)
  @secret_params @secret_keys ++
                   ~w(pass session sessionid sid code otp key sig signature xamzsignature xamzcredential jwt)
  @markers ~w(eyJ :// earer sk- sk_live_ sk_test_ rk_live_ ghp_ github_pat_ xoxa- xoxb- xoxp- AKIA AIza ket_sk_
              ket_vk_ ket_pat_ ket_sat_ -----BEGIN)
  @api_markers @markers -- ~w(eyJ :// earer)
  @match_limit [{:match_limit, 1_000_000}, {:match_limit_recursion, 100_000}]
  @custom_max 1_048_576
  # issuer identification numbers: {prefix digits, prefixes, card lengths} (Visa, Mastercard, Amex, Discover, JCB,
  # Diners, UnionPay, Maestro)
  @iin [
    {1, [4], [13, 16, 19]},
    {2, 51..55, [16]},
    {4, 2221..2720, [16]},
    {2, [34, 37], [15]},
    {4, [6011], 16..19},
    {3, 644..649, 16..19},
    {2, [65], 16..19},
    {4, 3528..3589, 16..19},
    {3, 300..305, 14..19},
    {2, [36, 38, 39], 14..19},
    {2, [62], 16..19},
    {2, [50, 56, 57, 58], 13..19},
    {1, [6], 13..19}
  ]

  @url_credentials ~r/(?<=:\/\/)[^\/\s?#@]+(?=@)/
  @param ~r/(?:^|(?<=[?&;#]))([A-Za-z][A-Za-z0-9_.\-]{0,63})=([^&#\s]+)/
  # free text `Authorization: Bearer <token>`: a digit is required so prose ("bearer authentication") passes
  @bearer ~r/(?<=[Bb]earer )(?!eyJ)(?=[A-Za-z0-9._~+\/\-]*\d)[A-Za-z0-9._~+\/\-]{12,}=*/
  @api_key ~r/(?<![A-Za-z0-9_\-])(?:sk-[A-Za-z0-9_\-]{20,}|(?:sk|rk)_(?:live|test)_[A-Za-z0-9]{16,}|ghp_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{22,}|xox[abp]-[A-Za-z0-9\-]{10,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_\-]{35}|ket_(?:sk|vk|pat|sat)_[0-9A-Za-z]{16,})|-----BEGIN [A-Z ]*PRIVATE KEY(?: BLOCK)?-----[A-Za-z0-9+\/=\s:\-]*?(?:-----END [A-Z ]*PRIVATE KEY(?: BLOCK)?-----|\z)/
  @jwt ~r/(?<![A-Za-z0-9_\-])eyJ[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]*/
  # not inside a word or a dashed id (a UUID's digit groups can pass Luhn)
  @card ~r/(?<![A-Za-z\d\-])\d(?:[ \-]?\d){12,18}(?![A-Za-z\d]|-\d)/
  @iban ~r/(?<![A-Za-z0-9])[A-Z]{2}\d{2}(?: ?[A-Z0-9]){11,30}(?![A-Za-z0-9])/
  @ssn ~r/(?<![\d\-])(\d{3})-(\d{2})-(\d{4})(?![\d\-])/
  # lookbehind: only the start of a local-part run is tried, so `aaa…a@` stays linear
  @email ~r/(?<![A-Za-z0-9._%+\-])[A-Za-z0-9._%+\-]{1,64}@[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)*\.[A-Za-z]{2,}/
  @phone_intl ~r/(?<![\w+])\+\d[\d \-.()]{6,20}\d(?!\d)/
  @phone_national ~r/(?<![\d\-.])\(?\d{3}\)?[ .\-]\d{3}[ .\-]\d{4}(?![\d\-]|\.\d)/
  @ipv4 ~r/(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?!\d|\.\d)/
  @ipv6 ~r/(?<![0-9A-Fa-f:])(?:[0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}(?![0-9A-Fa-f:])/

  @doc """
  Scrubs `term` for `context` under `policy`: `{scrubbed, findings}` (findings in walk order, paths root first,
  list indexes as strings). Options (each a list or `MapSet` of keys; structural fields: ids, symbols, versions):
  `skip`, keys whose values are not scanned at any depth; `top_skip`, the same at the top level of `term` only;
  `free`, keys whose subtree is free-form app data (`extra`, `tags`, breadcrumb `data`), where `skip` stops
  applying.
  """
  @spec scrub(term(), Policy.context(), Policy.t(), keyword()) :: {term(), [finding()]}
  def scrub(term, context, %Policy{} = policy, opts \\ []) do
    ctx = Map.merge(skips(opts), %{context: context, policy: policy})

    case walk(term, [], nil, ctx, []) do
      {:drop, fs} -> {nil, Enum.reverse(fs)}
      {v, fs} -> {v, Enum.reverse(fs)}
    end
  end

  @doc "Whether a finding asks for the whole item to be dropped."
  @spec drop_event?([finding()]) :: boolean()
  def drop_event?(findings), do: Enum.any?(findings, &(&1.action == :drop_event))

  @doc "The detectors of the `flag_only` findings (for `$pii_detected`), unique, as strings."
  @spec flagged([finding()]) :: [String.t()]
  def flagged(findings),
    do: for(%{action: :flag_only, detector: d} <- findings, uniq: true, do: to_string(d))

  @doc """
  `term` masked for a reader without `pii:read` (OD-26): every string's contact values, IPs and other findings
  replaced, shapes and other values unchanged. All built-in detectors run whatever the env disabled at ingest
  (a disabled detector must not unmask reads), plus `policy`'s custom ones. Options as for `scrub/4`.
  """
  @spec mask(term(), Policy.t(), keyword()) :: term()
  def mask(term, policy \\ Policy.default(), opts \\ []) do
    ctx = Map.put(skips(opts), :policy, %{policy | detectors: Keyword.keys(Policy.builtins())})
    mask_walk(term, true, ctx)
  end

  defp mask_walk(s, _top?, ctx) when is_binary(s), do: mask_string(s, ctx.policy)

  defp mask_walk(%{} = m, top?, ctx) when not is_struct(m) do
    Map.new(m, fn {k, v} ->
      if skip?(ctx, k, top?), do: {k, v}, else: {k, mask_walk(v, false, descend(ctx, k))}
    end)
  end

  defp mask_walk(l, _top?, ctx) when is_list(l), do: Enum.map(l, &mask_walk(&1, false, ctx))
  defp mask_walk(v, _top?, _ctx), do: v

  defp skips(opts) do
    %{
      skip: MapSet.new(opts[:skip] || []),
      top: MapSet.new(opts[:top_skip] || []),
      free: MapSet.new(opts[:free] || [])
    }
  end

  defp skip?(ctx, k, top?),
    do: MapSet.member?(ctx.skip, k) or (top? and MapSet.member?(ctx.top, k))

  # free-form app data below: structural skip keys no longer apply
  defp descend(ctx, k),
    do: if(MapSet.member?(ctx.free, k), do: %{ctx | skip: MapSet.new()}, else: ctx)

  # `accessToken`, `access-token` and `ACCESS_TOKEN` compare alike
  defp norm(k) when is_binary(k), do: k |> String.downcase() |> String.replace(["-", "_"], "")
  defp norm(k), do: k

  # -- the walk

  defp walk(%{} = m, path, _key, ctx, fs) when not is_struct(m) do
    Enum.reduce(m, {%{}, fs}, fn {k, v}, {acc, fs} ->
      case entry(k, v, [to_string(k) | path], ctx, fs) do
        {:drop, fs} -> {acc, fs}
        {v, fs} -> {Map.put(acc, k, v), fs}
      end
    end)
  end

  defp walk(l, path, key, ctx, fs) when is_list(l) do
    {items, fs} =
      l
      |> Enum.with_index()
      |> Enum.reduce({[], fs}, fn {v, i}, {acc, fs} ->
        case walk(v, [Integer.to_string(i) | path], key, ctx, fs) do
          {:drop, fs} -> {acc, fs}
          {v, fs} -> {[v | acc], fs}
        end
      end)

    {Enum.reverse(items), fs}
  end

  defp walk(s, path, key, ctx, fs) when is_binary(s), do: string(s, path, key, ctx, fs)
  defp walk(v, _path, _key, _ctx, fs), do: {v, fs}

  defp entry(k, v, path, ctx, fs) do
    lk = norm(k)

    cond do
      v == nil or skip?(ctx, k, match?([_], path)) ->
        {v, fs}

      lk in @header_keys and :auth_header in ctx.policy.detectors ->
        whole(v, :auth_header, path, ctx, fs)

      lk in @secret_keys and :sensitive_param in ctx.policy.detectors ->
        whole(v, :sensitive_param, path, ctx, fs)

      true ->
        walk(v, path, k, descend(ctx, k), fs)
    end
  end

  # a secret-named key: the whole value is the secret
  defp whole(v, detector, path, ctx, fs) do
    action = Policy.action(ctx.policy, :secret, ctx.context)
    f = finding(:secret, detector, Enum.reverse(path), action)

    case action do
      a when a in [:redact, :drop_event] -> {placeholder(detector), [f | fs]}
      :hash -> {hash(ctx.policy, text(v)), [f | fs]}
      :drop_property -> {:drop, [f | fs]}
      :flag_only -> {v, [f | fs]}
      :keep -> {v, fs}
    end
  end

  defp text(v) when is_binary(v), do: v
  defp text(v), do: Jason.encode!(v)

  # -- strings

  defp string(s, path, key, ctx, fs) do
    case candidates(s, ctx.policy) do
      [] -> {s, fs}
      ds -> Enum.reduce_while(ds, {s, fs}, &detect(&1, &2, path, key, ctx))
    end
  end

  defp detect({detector, class}, {s, fs}, path, key, ctx) do
    case hits(detector, s) do
      [] ->
        {:cont, {s, fs}}

      hits ->
        action = action(ctx, class, key)
        name = name(detector)

        if action == :keep do
          {:cont, {s, fs}}
        else
          fs = [finding(class, name, Enum.reverse(path), action) | fs]
          apply_action(action, name, s, hits, ctx, fs)
        end
    end
  end

  defp name({:custom, name, _re}), do: name
  defp name(d), do: d

  defp apply_action(:drop_property, _d, _s, _hits, _ctx, fs), do: {:halt, {:drop, fs}}
  defp apply_action(:flag_only, _d, s, _hits, _ctx, fs), do: {:cont, {s, fs}}

  defp apply_action(:hash, _d, s, hits, ctx, fs),
    do: {:cont, {splice(s, hits, &hash(ctx.policy, &1)), fs}}

  defp apply_action(_redact, d, s, hits, _ctx, fs),
    do: {:cont, {splice(s, hits, fn _ -> placeholder(d) end), fs}}

  # the declared person traits keep their contact values in event props (06 §5.4.2 table)
  defp action(%{context: :event_props, policy: p}, :contact, key) when is_binary(key) do
    if MapSet.member?(p.traits, key), do: :keep, else: Policy.action(p, :contact, :event_props)
  end

  defp action(ctx, class, _key), do: Policy.action(ctx.policy, class, ctx.context)

  defp finding(class, detector, path, action) when is_list(path),
    do: %{class: class, detector: detector, path: path, action: action}

  defp placeholder(d), do: "[redacted:#{d}]"

  @doc "The `hash` action's pseudonym of `value` under `policy`'s env pepper (`h:` and 16 base32 characters)."
  @spec pseudonym(Policy.t(), String.t()) :: String.t()
  def pseudonym(%Policy{} = policy, value) when is_binary(value), do: hash(policy, value)

  defp hash(policy, value) do
    token = :crypto.mac(:hmac, :sha256, policy.pepper, value) |> Base.encode32(padding: false)
    "h:" <> binary_part(token, 0, 16)
  end

  # `hits` are `{start, length}` byte ranges, non-overlapping, any order
  defp splice(s, hits, fun) do
    {parts, last} =
      hits
      |> Enum.sort()
      |> Enum.reduce({[], 0}, fn {start, len}, {acc, pos} ->
        if start < pos,
          do: {acc, pos},
          else:
            {[fun.(binary_part(s, start, len)), binary_part(s, pos, start - pos) | acc],
             start + len}
      end)

    IO.iodata_to_binary(Enum.reverse([binary_part(s, last, byte_size(s) - last) | parts]))
  end

  # -- prefilter: one byte pass and one marker search per string

  @doc false
  # the candidate detectors of `s` in run order: `[{detector, class}]`
  def candidates(s, %Policy{} = p) do
    st = stats(s)
    marks = markers(s)

    builtin =
      for {d, class} <- Policy.builtins(),
          d in p.detectors,
          candidate?(d, st, marks),
          do: {d, class}

    builtin ++ for({name, class, re} <- p.custom, do: {{:custom, name, re}, class})
  end

  defp candidate?(:url_credentials, st, m), do: st.at and "://" in m
  defp candidate?(:sensitive_param, st, _m), do: st.eq
  defp candidate?(:auth_header, _st, m), do: "earer" in m
  defp candidate?(:api_key, _st, m), do: Enum.any?(m, &(&1 in @api_markers))
  defp candidate?(:jwt, _st, m), do: "eyJ" in m
  defp candidate?(:credit_card, st, _m), do: st.max_run >= 13
  defp candidate?(:iban, st, _m), do: st.upper and st.digits >= 8
  defp candidate?(:us_ssn, st, _m), do: st.max_run >= 9 and st.dash
  defp candidate?(:email, st, _m), do: st.at
  defp candidate?(:phone, st, _m), do: (st.plus and st.digits >= 8) or st.max_run >= 10
  defp candidate?(:ip_address, st, _m), do: st.dots >= 3 or st.colons >= 2

  defp markers(s) do
    case :binary.matches(s, marker_pattern()) do
      [] -> []
      ms -> for {at, len} <- ms, uniq: true, do: binary_part(s, at, len)
    end
  end

  # compiled once per node (a compiled pattern cannot live in a module attribute)
  defp marker_pattern do
    case :persistent_term.get({__MODULE__, :markers}, nil) do
      nil ->
        cp = :binary.compile_pattern(@markers)
        :persistent_term.put({__MODULE__, :markers}, cp)
        cp

      cp ->
        cp
    end
  end

  @doc false
  def stats(s),
    do:
      stats(s, %{
        at: false,
        plus: false,
        eq: false,
        dash: false,
        upper: false,
        dots: 0,
        colons: 0,
        digits: 0,
        run: 0,
        max_run: 0
      })

  defp stats(<<c, rest::binary>>, st) when c in ?0..?9 do
    run = st.run + 1
    stats(rest, %{st | digits: st.digits + 1, run: run, max_run: max(st.max_run, run)})
  end

  defp stats(<<c, rest::binary>>, st) when c in [?\s, ?(, ?)], do: stats(rest, st)
  defp stats(<<?-, rest::binary>>, st), do: stats(rest, %{st | dash: true})
  defp stats(<<?., rest::binary>>, st), do: stats(rest, %{st | dots: st.dots + 1})
  defp stats(<<?:, rest::binary>>, st), do: stats(rest, %{st | colons: st.colons + 1, run: 0})
  defp stats(<<?@, rest::binary>>, st), do: stats(rest, %{st | at: true, run: 0})
  defp stats(<<?+, rest::binary>>, st), do: stats(rest, %{st | plus: true, run: 0})
  defp stats(<<?=, rest::binary>>, st), do: stats(rest, %{st | eq: true, run: 0})

  defp stats(<<c, rest::binary>>, st) when c in ?A..?Z,
    do: stats(rest, %{st | upper: true, run: 0})

  defp stats(<<_, rest::binary>>, st), do: stats(rest, %{st | run: 0})
  defp stats(<<>>, st), do: st

  # -- detectors: `{start, length}` byte ranges of validated hits

  @doc false
  def hits(:url_credentials, s), do: ranges(@url_credentials, s)

  def hits(:sensitive_param, s) do
    for [_, name, v] <- Regex.scan(@param, s, return: :index),
        norm(slice(s, name)) in @secret_params,
        do: v
  end

  def hits(:auth_header, s), do: ranges(@bearer, s)

  def hits(:api_key, s), do: ranges(@api_key, s)
  def hits(:jwt, s), do: @jwt |> ranges(s) |> Enum.filter(&jwt?(slice(s, &1)))
  def hits(:credit_card, s), do: @card |> ranges(s) |> Enum.filter(&card?(digits(slice(s, &1))))
  def hits(:iban, s), do: @iban |> ranges(s) |> Enum.flat_map(&iban(s, &1))

  def hits(:us_ssn, s),
    do: for([r, a, g, n] <- Regex.scan(@ssn, s, return: :index), ssn?(s, a, g, n), do: r)

  def hits(:email, s), do: ranges(@email, s)

  def hits(:phone, s) do
    intl = @phone_intl |> ranges(s) |> Enum.filter(&(length(digits(slice(s, &1))) in 8..15))
    intl ++ Enum.reject(ranges(@phone_national, s), &overlaps?(&1, intl))
  end

  def hits(:ip_address, s) do
    v4 =
      @ipv4
      |> ranges(s)
      |> Enum.filter(&match?({:ok, _}, :inet.parse_ipv4strict_address(c(s, &1))))

    v6 =
      if String.contains?(s, ":"),
        do: @ipv6 |> ranges(s) |> Enum.filter(&ipv6?(slice(s, &1))),
        else: []

    v4 ++ v6
  end

  def hits({:custom, _name, _re}, s) when byte_size(s) > @custom_max, do: [{0, byte_size(s)}]

  def hits({:custom, _name, re}, s) do
    case :re.run(s, re, [:global, :report_errors, {:capture, :first, :index} | @match_limit]) do
      {:match, ms} -> for [{start, len}] <- ms, len > 0, do: {start, len}
      :nomatch -> []
      # fail closed: too hard to check is one hit, the whole value
      {:error, _} -> if s == "", do: [], else: [{0, byte_size(s)}]
    end
  end

  def hits(_detector, _s), do: []

  defp ranges(re, s), do: for([r | _] <- Regex.scan(re, s, return: :index), do: r)

  defp slice(s, {start, len}), do: binary_part(s, start, len)
  defp c(s, r), do: s |> slice(r) |> String.to_charlist()

  defp overlaps?({a, l}, others), do: Enum.any?(others, fn {b, m} -> a < b + m and b < a + l end)

  defp ipv6?(v) do
    groups = v |> String.split(":") |> Enum.count(&(&1 != ""))
    groups >= 3 and match?({:ok, _}, :inet.parse_ipv6strict_address(String.to_charlist(v)))
  end

  defp jwt?(v) do
    [header | _] = String.split(v, ".")

    with {:ok, json} <- Base.url_decode64(header, padding: false),
         {:ok, %{}} <- Jason.decode(json) do
      true
    else
      _ -> false
    end
  end

  defp digits(s), do: for(<<c <- s>>, c in ?0..?9, do: c - ?0)

  defp card?(ds) when length(ds) in 13..19, do: luhn?(ds) and iin?(ds, length(ds))
  defp card?(_), do: false

  defp luhn?(ds) do
    sum =
      ds
      |> Enum.reverse()
      |> Enum.with_index()
      |> Enum.reduce(0, fn
        {d, i}, acc when rem(i, 2) == 1 -> acc + if(d * 2 > 9, do: d * 2 - 9, else: d * 2)
        {d, _}, acc -> acc + d
      end)

    rem(sum, 10) == 0
  end

  defp iin?(ds, n) do
    Enum.any?(@iin, fn {k, prefixes, lengths} ->
      n in lengths and Integer.undigits(Enum.take(ds, k)) in prefixes
    end)
  end

  # the regex may take the next word too: drop space-separated groups from the end until mod-97 holds
  defp iban(s, {start, len}) do
    v = binary_part(s, start, len)

    case iban_len(v) do
      nil -> []
      n -> [{start, n}]
    end
  end

  defp iban_len(v) do
    compact = String.replace(v, " ", "")

    cond do
      byte_size(compact) < 15 ->
        nil

      byte_size(compact) <= 34 and mod97?(compact) ->
        byte_size(v)

      String.contains?(v, " ") ->
        v |> String.split(" ") |> Enum.drop(-1) |> Enum.join(" ") |> iban_len()

      true ->
        nil
    end
  end

  defp mod97?(<<head::binary-size(4), rest::binary>>) do
    n =
      for <<c <- rest <> head>>, into: "" do
        if c in ?0..?9, do: <<c>>, else: Integer.to_string(c - ?A + 10)
      end

    rem(String.to_integer(n), 97) == 1
  end

  defp ssn?(s, a, g, n) do
    {a, g, n} = {slice(s, a), slice(s, g), slice(s, n)}
    a not in ["000", "666"] and a < "900" and g != "00" and n != "0000"
  end

  # -- masking on read

  defp mask_string(s, policy) do
    case candidates(s, policy) do
      [] ->
        s

      ds ->
        Enum.reduce(ds, s, &mask_hits/2)
    end
  end

  defp mask_hits({d, class}, s) do
    case hits(d, s) do
      [] -> s
      hits -> splice(s, hits, &masked(d, class, &1))
    end
  end

  defp masked(:email, _class, v) do
    [local, domain] = String.split(v, "@", parts: 2)
    labels = String.split(domain, ".")
    "#{first(local)}***@#{first(hd(labels))}***.#{List.last(labels)}"
  end

  defp masked(:phone, _class, v) do
    ds = v |> digits() |> Enum.map_join(&Integer.to_string/1)
    tail = String.slice(ds, -3, 3)

    if String.starts_with?(v, "+"),
      do: "+#{String.slice(ds, 0, 2)} *** *** #{tail}",
      else: "*** *** #{tail}"
  end

  defp masked(:ip_address, _class, _v), do: "[ip]"
  defp masked({:custom, name, _}, _class, _v), do: "[masked:#{name}]"
  defp masked(d, _class, _v), do: "[masked:#{d}]"

  defp first(<<c::utf8, _::binary>>), do: <<c::utf8>>
  defp first(_), do: ""
end
