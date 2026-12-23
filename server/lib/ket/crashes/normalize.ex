defmodule Ket.Crashes.Normalize do
  @moduledoc """
  An `event` (Sentry) or `ket.crash` item to the internal crash shape (06 §2.2.2): pure, bounded, never raises on
  hostile input. Sentry fields are largely 1:1 by design (06 §2.2.3, the plan's `SentryCompat.normalize/1` is the
  `"event"` clause here): `exception.values[]` → `exception[]`, `threads.values[]` → `threads[]`,
  `breadcrumbs.values[]` → `breadcrumbs[]`, `logentry` / `message.formatted` → `message`, `user.id` →
  `user.app_user_id`, `environment` → the `environment` tag (the Ket env comes from the key), seconds or RFC 3339
  timestamps → epoch ms.

  Bounds: `exception` ≤ 10 (the outermost kept), frames ≤ 250 per stack (the 50 oldest and the 200 newest),
  threads ≤ 64, debug images ≤ 512, breadcrumbs ≤ 100 (the newest), tags ≤ 50 (key ≤ 32 B, value ≤ 200 B),
  `extra` ≤ 16 KiB serialized (else replaced by `{"_truncated": true}`), strings ≤ 8 KiB, nested values ≤ 6
  levels and 100 entries per map or list. Frame `vars`, `user.email` / `username` / `ip_address`, request
  cookies and data, and the `Cookie` / `Authorization` request headers are not kept. URLs keep their query string
  and fragment (`request.url`, `request.query_string`, the `Referer` header, breadcrumb `url`/`from`/`to`): the PII
  scrub that follows (`Ket.Compliance.PII`, in `Ket.Crashes.Ingest`) redacts secret parameters (`token=`,
  `password=`, ...), credentials in URLs and the other findings in them.

  Clock skew (06 §2.2.2): with the envelope's `sent_at`, a skew beyond `skew_threshold_ms` (60 s) moves `ts`
  by it; then a `ts` more than 1 h ahead of the receive time becomes the receive time and one older than 365 days
  is clamped to that day (as for events, 02 §6.5).
  """

  alias Ket.Crashes.Context

  @max_exceptions 10
  @frames_old 50
  @frames_new 200
  @max_threads 64
  @max_images 512
  @max_breadcrumbs 100
  @max_tags 50
  @tag_key 32
  @tag_value 200
  @max_extra 16 * 1024
  @max_string 8 * 1024
  @short 200
  @depth 6
  @entries 100
  @max_future_ms 3_600_000
  @day_ms 86_400_000
  @max_age_days 365
  @platforms ~w(javascript node python go cocoa java native elixir cloudflare-worker other)
  @platform_alias %{
    "objc" => "cocoa",
    "swift" => "cocoa",
    "c" => "native",
    "cpp" => "native",
    "kotlin" => "java",
    "android" => "java"
  }
  @levels %{
    "debug" => "debug",
    "info" => "info",
    "log" => "info",
    "warning" => "warning",
    "warn" => "warning",
    "error" => "error",
    "fatal" => "fatal",
    "critical" => "fatal"
  }
  @contexts ~w(os browser device app runtime trace culture gpu)
  @frame_strings ~w(abs_path filename function module package raw_function symbol platform debug_id
                    instruction_addr symbol_addr image_addr addr_mode context_line)
  @image_keys ~w(type debug_id debug_file code_id code_file image_addr image_size image_vmaddr arch uuid name)
  @dropped_headers ~w(cookie authorization proxy-authorization set-cookie x-sentry-auth x-forwarded-for
                      x-real-ip forwarded cf-connecting-ip true-client-ip ket-user-token)

  @doc """
  Normalizes a decoded item payload. `type` is `"event"` or `"ket.crash"`, `header` the envelope header, `received_at`
  epoch ms. `:error` when the payload is not a JSON object.
  """
  @spec event(term(), String.t(), map(), integer()) :: {:ok, map()} | :error
  def event(%{} = e, type, header, received_at) do
    exceptions = exceptions(e)

    {:ok,
     %{
       "event_id" => event_id(e["event_id"]) || event_id(header["event_id"]) || uuid7(),
       "timestamp" => ts(e["timestamp"], type, header["sent_at"], received_at),
       "platform" => platform(e["platform"]),
       "level" => Map.get(@levels, e["level"], "error"),
       "handled" => handled(e, exceptions),
       "release" => short(e["release"]),
       "dist" => short(e["dist"]),
       # the claimed client slug (06 §2.2.2); `Ket.Crashes.Ingest` replaces it with the resolved one (§2.11)
       "client" => short(e["client"]),
       "fingerprint" => fingerprint(e["fingerprint"]),
       "exception" => exceptions,
       "message" => message(e),
       "threads" => threads(e["threads"]),
       "debug_meta" => %{"images" => images(e["debug_meta"])},
       "breadcrumbs" => breadcrumbs(e["breadcrumbs"], type),
       "contexts" => contexts(e["contexts"]),
       "tags" => tags(e["tags"], e["environment"]),
       "extra" => extra(e["extra"]),
       "request" => request(e["request"]),
       "user" => user(e["user"], type),
       "transaction" => short(e["transaction"]),
       "session_id" => short(e["session_id"]),
       "ai" => ai(e["ai"]),
       "sdk" => sdk(e["sdk"] || header["sdk"])
     }}
  end

  def event(_e, _type, _header, _received_at), do: :error

  # -- ids and time

  @doc "A UUID (Sentry 32 hex or dashed) as its canonical dashed lowercase form, or nil."
  @spec event_id(term()) :: String.t() | nil
  def event_id(id) when is_binary(id) do
    hex = id |> String.replace("-", "") |> String.downcase()

    case Base.decode16(hex, case: :lower) do
      {:ok, <<_::128>> = bin} -> uuid(bin)
      _ -> nil
    end
  end

  def event_id(_), do: nil

  defp uuid(<<a::binary-4, b::binary-2, c::binary-2, d::binary-2, e::binary-6>>),
    do: Enum.map_join([a, b, c, d, e], "-", &Base.encode16(&1, case: :lower))

  defp uuid7 do
    <<r1::12, r2::62, _::6>> = :crypto.strong_rand_bytes(10)
    uuid(<<System.system_time(:millisecond)::48, 7::4, r1::12, 2::2, r2::62>>)
  end

  defp ts(t, type, sent_at, received_at) do
    ts = epoch_ms(t, type) || received_at
    ts = skew(ts, epoch_ms(sent_at, "event"), received_at)
    oldest = (div(received_at, @day_ms) - @max_age_days) * @day_ms

    cond do
      ts > received_at + @max_future_ms -> received_at
      ts < oldest -> oldest
      true -> ts
    end
  end

  # ket.crash timestamps are epoch ms; Sentry's are epoch seconds (a float) or RFC 3339
  defp epoch_ms(t, "ket.crash") when is_integer(t), do: t
  defp epoch_ms(t, _) when is_number(t) and t >= 0 and t < 1.0e11, do: round(t * 1000)

  defp epoch_ms(t, _) when is_binary(t) and byte_size(t) <= 64 do
    case DateTime.from_iso8601(t) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp epoch_ms(_, _), do: nil

  # breadcrumb times are untrusted: outside years 1970..9999 they are dropped (renders call DateTime.from_unix)
  defp crumb_ts(t) when is_integer(t) and t >= 0 and t < 253_402_300_800_000, do: t
  defp crumb_ts(_t), do: nil

  defp skew(ts, nil, _received_at), do: ts

  defp skew(ts, sent_at, received_at) do
    threshold = Application.get_env(:ket, :ingest, [])[:skew_threshold_ms] || 60_000
    skew = received_at - sent_at
    if abs(skew) > threshold, do: ts + skew, else: ts
  end

  # -- classification

  defp platform(p) when is_binary(p) do
    p = String.downcase(p)
    if p in @platforms, do: p, else: Map.get(@platform_alias, p, "other")
  end

  defp platform(_), do: "other"

  # a top-level `handled` (ket.crash) wins; else unhandled when any mechanism says so
  defp handled(%{"handled" => h}, _) when is_boolean(h), do: h

  defp handled(_e, exceptions),
    do: not Enum.any?(exceptions, &(get_in(&1, ["mechanism", "handled"]) == false))

  defp fingerprint(list) when is_list(list),
    do: for(f <- Enum.take(list, 10), s = short(scalar(f)), do: s)

  defp fingerprint(_), do: []

  defp scalar(v) when is_binary(v), do: v
  defp scalar(v) when is_number(v) or is_boolean(v), do: to_string(v)
  defp scalar(_), do: nil

  # -- exceptions and stacks

  defp exceptions(%{"exception" => %{"values" => vs}}), do: exceptions(vs)
  defp exceptions(%{"exception" => vs}) when is_list(vs), do: exceptions(vs)
  defp exceptions(%{}), do: []

  # innermost first, outermost last (Sentry order): the last ones are kept
  defp exceptions(vs) when is_list(vs) do
    for %{} = x <- Enum.take(vs, -@max_exceptions) do
      %{
        "type" => short(x["type"]),
        "value" => text(x["value"]),
        "module" => short(x["module"]),
        "thread_id" => scalar(x["thread_id"]) |> short(),
        "mechanism" => mechanism(x["mechanism"]),
        "stacktrace" => stacktrace(x["stacktrace"])
      }
    end
  end

  defp exceptions(_), do: []

  defp mechanism(%{} = m) do
    %{
      "type" => short(m["type"]),
      "handled" => bool(m["handled"]),
      "synthetic" => bool(m["synthetic"])
    }
  end

  defp mechanism(_), do: nil

  defp stacktrace(%{"frames" => frames}) when is_list(frames) do
    frames = for %{} = f <- frames, do: f

    frames =
      if length(frames) > @frames_old + @frames_new,
        do: Enum.take(frames, @frames_old) ++ Enum.take(frames, -@frames_new),
        else: frames

    %{"frames" => Enum.map(frames, &frame/1)}
  end

  defp stacktrace(_), do: nil

  defp frame(f) do
    strings = for k <- @frame_strings, v = text(f[k]), into: %{}, do: {k, v}

    ints =
      for k <- ~w(lineno colno),
          is_integer(f[k]) and f[k] in 0..0xFFFFFFFF,
          into: %{},
          do: {k, f[k]}

    context =
      for k <- ~w(pre_context post_context),
          is_list(f[k]),
          into: %{},
          do: {k, for(l <- Enum.take(f[k], -5), s = text(l), do: s)}

    in_app = if is_boolean(f["in_app"]), do: %{"in_app" => f["in_app"]}, else: %{}
    strings |> Map.merge(ints) |> Map.merge(context) |> Map.merge(in_app)
  end

  defp threads(%{"values" => vs}), do: threads(vs)

  defp threads(vs) when is_list(vs) do
    for %{} = t <- Enum.take(vs, @max_threads) do
      %{
        "id" => scalar(t["id"]) |> short(),
        "name" => short(t["name"]),
        "crashed" => bool(t["crashed"]),
        "current" => bool(t["current"]),
        "stacktrace" => stacktrace(t["stacktrace"])
      }
    end
  end

  defp threads(_), do: []

  defp images(%{"images" => imgs}) when is_list(imgs) do
    for %{} = i <- Enum.take(imgs, @max_images) do
      for k <- @image_keys, v = short(scalar(i[k])), into: %{}, do: {k, v}
    end
  end

  defp images(_), do: []

  defp message(e) do
    text(msg(e["logentry"])) || text(msg(e["message"]))
  end

  defp msg(m) when is_binary(m), do: m
  defp msg(%{"formatted" => f}) when is_binary(f), do: f
  defp msg(%{"message" => m}) when is_binary(m), do: m
  defp msg(_), do: nil

  # -- context

  defp breadcrumbs(%{"values" => vs}, type), do: breadcrumbs(vs, type)

  defp breadcrumbs(vs, type) when is_list(vs) do
    for %{} = b <- Enum.take(vs, -@max_breadcrumbs) do
      %{
        "ts" => crumb_ts(epoch_ms(b["ts"] || b["timestamp"], type)),
        "type" => short(b["type"]),
        "category" => short(b["category"]),
        "level" => short(b["level"]),
        "message" => text(b["message"]),
        "data" => bound(b["data"], 3)
      }
    end
  end

  defp breadcrumbs(_, _), do: []

  defp contexts(%{} = c),
    do: for(k <- @contexts, is_map(c[k]), into: %{}, do: {k, bound(c[k], 3)})

  defp contexts(_), do: %{}

  defp tags(tags, environment) do
    pairs =
      case tags do
        %{} = m -> Enum.to_list(m)
        list when is_list(list) -> for [k, v] <- list, do: {k, v}
        _ -> []
      end

    pairs = if is_binary(environment), do: [{"environment", environment} | pairs], else: pairs

    pairs
    |> Enum.flat_map(fn {k, v} ->
      v = scalar(v)
      if is_binary(k) and byte_size(k) <= @tag_key and v, do: [{k, cut(v, @tag_value)}], else: []
    end)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.take(@max_tags)
    |> Map.new()
  end

  defp extra(%{} = x) do
    # `$active_flags` is bounded on its own so the 100-entry and 16 KiB limits never drop it
    {flags, x} = Map.pop(x, "$active_flags")
    x = bound(x, @depth)
    x = if byte_size(Jason.encode!(x)) > @max_extra, do: %{"_truncated" => true}, else: x

    case Context.active_flags(%{"flags" => flags}) do
      empty when empty == %{} -> x
      flags -> Map.put(x, "$active_flags", flags)
    end
  end

  defp extra(_), do: %{}

  # query strings are kept: the PII scrub in Ket.Crashes.Ingest redacts their secret parameters
  defp request(%{} = r) do
    headers =
      case r["headers"] do
        %{} = h -> Enum.to_list(h)
        list when is_list(list) -> for [k, v] <- list, do: {k, v}
        _ -> []
      end

    headers =
      for {k, v} <- Enum.take(headers, @entries),
          is_binary(k),
          String.downcase(k) not in @dropped_headers,
          s = scalar(v),
          into: %{},
          do: {short(k), text(s)}

    %{"method" => short(r["method"]), "url" => text(r["url"]), "headers" => headers}
    |> Map.merge(query_string(r["query_string"]))
  end

  defp request(_), do: nil

  # Sentry SDKs send the query apart from the URL: a string, a map or `[[k, v]]` pairs
  defp query_string(q) when is_binary(q) and q != "", do: %{"query_string" => text(q)}

  defp query_string(q) when is_map(q) or is_list(q) do
    pairs =
      for p <- Enum.take(Enum.to_list(q), @entries),
          {k, v} = pair(p),
          is_binary(k),
          v = scalar(v),
          do: {k, v}

    if pairs == [], do: %{}, else: %{"query_string" => text(URI.encode_query(pairs))}
  end

  defp query_string(_), do: %{}

  defp pair({k, v}), do: {k, v}
  defp pair([k, v]), do: {k, v}
  defp pair(_), do: {nil, nil}

  # Sentry `user.id` → app_user_id; Ket SDKs send app_user_id / anonymous_id; everything else is not kept
  defp user(%{} = u, "event"),
    do: %{"app_user_id" => short(scalar(u["id"])), "anonymous_id" => nil}

  defp user(%{} = u, _),
    do: %{
      "app_user_id" => short(scalar(u["app_user_id"])),
      "anonymous_id" => short(u["anonymous_id"])
    }

  defp user(_, _), do: %{"app_user_id" => nil, "anonymous_id" => nil}

  defp ai(%{} = a),
    do: %{
      "conversation_id" => short(a["conversation_id"]),
      "message_id" => short(a["message_id"])
    }

  defp ai(_), do: nil

  defp sdk(%{} = s), do: %{"name" => short(s["name"]), "version" => short(s["version"])}
  defp sdk(_), do: nil

  # -- bounded values

  defp bool(b) when is_boolean(b), do: b
  defp bool(_), do: nil

  defp short(s) when is_binary(s), do: cut(s, @short)
  defp short(_), do: nil

  defp text(s) when is_binary(s), do: cut(s, @max_string)
  defp text(_), do: nil

  @doc "A JSON value with depth, entry and string bounds; deeper values become nil."
  @spec bound(term(), non_neg_integer()) :: term()
  def bound(_v, 0), do: nil
  def bound(v, _) when is_binary(v), do: cut(v, @max_string)
  def bound(v, _) when is_boolean(v) or is_nil(v), do: v
  def bound(v, _) when is_float(v), do: v
  def bound(v, _) when is_integer(v) and abs(v) < 0x7FFFFFFFFFFFFFFF, do: v

  def bound(%{} = m, d) do
    for {k, v} <- Enum.take(m, @entries),
        is_binary(k),
        into: %{},
        do: {cut(k, @short), bound(v, d - 1)}
  end

  def bound(l, d) when is_list(l), do: for(v <- Enum.take(l, @entries), do: bound(v, d - 1))
  def bound(_, _), do: nil

  @doc "`s` without NUL bytes (Postgres `text` rejects them), cut to at most `max` bytes at a UTF-8 boundary."
  @spec cut(binary(), non_neg_integer()) :: binary()
  def cut(s, max), do: s |> String.replace(<<0>>, "") |> cut_bytes(max)

  defp cut_bytes(s, max) when byte_size(s) <= max, do: s
  defp cut_bytes(s, max), do: trim(binary_part(s, 0, max))

  defp trim(s) do
    if String.valid?(s) or s == "", do: s, else: trim(binary_part(s, 0, byte_size(s) - 1))
  end
end
