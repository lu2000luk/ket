defmodule KetSdk.Flags do
  @moduledoc """
  Local flag evaluation (05 §6.3) with typed getters (05 §19, R-14). Started by `KetSdk` with `flags: true` (or
  `rules_path:`); every function takes the `KetSdk` instance name.

  - Rules: `GET /f/v1/rules` (`ETag`, `If-None-Match` → 304), kept current by the server stream
    `GET /f/v1/stream?since=<version>` (05 §6.4, through the adapter's `stream/3`; `KetSdk.HTTP.Httpc` streams with
    `:httpc`): `put` replaces the rules (also mid-stream), `patch` applies `upsert`/`delete`/`sets`/`setsDelete`, a
    `base` other than the local version refetches. Reconnects after 60 s without data with jittered backoff
    0.5 s → 30 s; after 3 failed connections, or a server that does not stream, it also polls the rules every
    `poll_interval` (30 s) until the stream delivers again. `stream: false` polls only. The loaded payload lives in
    `:persistent_term`, so reads take no lock and copy nothing.
  - `rules_path:` loads a payload file (`ket flags export`) once and never calls Ket for rules.
  - Until the first payload every evaluation returns the caller default with reason `ERROR` and error code
    `NOT_READY`; `ready/2` waits for it (default `init_timeout`, 2 s).
  - `server`-locality flags (stubs in the payload) are asked of `POST /f/v1/evaluate` in one call per context for
    every such flag, cached per context for `server_flag_ttl` (30 s), with a `remote_timeout` (50 ms): on failure
    the caller default with `ERROR` / `REMOTE_TIMEOUT` (or `REMOTE_ERROR` for a non-200 answer).
  - A read logs a `$flag_exposure` on the event queue (not `peek/4`), deduplicated for 1 h per
    `(unit, flag, variant)` in a table of at most 50,000 entries, counts toward the per-minute
    `$flag_eval_summary`, and is remembered in the reading process for crash reports (`$active_flags`).

  The context is the KIR shape (`%{"user" => %{"appId" => "u_42", "props" => %{"plan" => "pro"}}}`); atom keys and
  keyword lists are accepted and turned into strings.
  """
  use GenServer

  alias KetSdk.{Client, HTTP, JSON}
  alias KetSdk.Flags.Eval
  alias KetSdk.Flags.Eval.Result

  @hour 3_600_000
  @minute 60_000
  @stream_idle 60_000
  @max_exposed 50_000
  @max_cached 10_000

  @type name :: atom()
  @type context :: map() | keyword()

  # --- reads ---

  @doc "Waits until the first rule payload is loaded: `:ok` or `{:error, :timeout}`."
  @spec ready(name(), timeout() | nil) :: :ok | {:error, :timeout}
  def ready(name \\ KetSdk, timeout \\ nil) do
    cfg = cfg(name)

    cond do
      loaded(name) != nil -> :ok
      cfg == nil -> {:error, :timeout}
      true -> GenServer.call(server(name), :ready, timeout || cfg.init_timeout)
    end
  catch
    :exit, _ -> {:error, :timeout}
  end

  @doc "`true`/`false` for a boolean flag; logs an exposure."
  @spec enabled?(name(), context(), String.t(), boolean()) :: boolean()
  def enabled?(name, ctx, key, default \\ false), do: value(name, ctx, key, default, "boolean")

  @doc "A string flag's value; logs an exposure."
  def get_string(name, ctx, key, default), do: value(name, ctx, key, default, "string")
  @doc "A number flag's value; logs an exposure."
  def get_number(name, ctx, key, default), do: value(name, ctx, key, default, "number")

  @doc "An integer flag's value (a non-integer value gives the default, `TYPE_MISMATCH`); logs an exposure."
  def get_int(name, ctx, key, default), do: value(name, ctx, key, default, "integer")

  @doc "An enum flag's value; a value or default outside the flag's members gives the default (`TYPE_MISMATCH`)."
  def get_enum(name, ctx, key, default), do: value(name, ctx, key, default, "enum")
  @doc "Any flag's value, unchecked (JSON flags); logs an exposure."
  def get_json(name, ctx, key, default), do: value(name, ctx, key, default, "json")

  @doc "The value without an exposure."
  def peek(name, ctx, key, default), do: evaluate(name, ctx, key, default, expose: false).value

  @doc """
  The full `KetSdk.Flags.Eval.Result` (value, variant, reason, reason_detail, rule_id, flag_version, error_code…).
  Opts: `:type` (`"boolean" | "string" | "number" | "integer" | "enum" | "json"`), `:expose` (default true).
  Never raises.
  """
  @spec evaluate(name(), context(), String.t(), term(), keyword()) :: Result.t()
  def evaluate(name, ctx, key, default, opts \\ []) do
    cfg = cfg(name)
    loaded = loaded(name)

    if cfg == nil or loaded == nil do
      error(key, default, "NOT_READY")
    else
      ctx = context(ctx)
      eopts = [default: default, type: opts[:type], now: cfg.clock.()]

      {r, src} =
        case Eval.evaluate(loaded, key, ctx, eopts) do
          %Result{error_code: "NEEDS_REMOTE"} -> {remote(cfg, loaded, ctx, key, eopts), "remote"}
          r -> {r, "local"}
        end

      if opts[:expose] != false do
        count(cfg, r, src)
        expose(cfg, ctx, r, src)
        if r.variant && r.reason != "ERROR", do: KetSdk.Crash.note_flag(key, r.variant)
      end

      r
    end
  rescue
    e ->
      Client.once(:flags_eval, "flag evaluation failed: #{Exception.message(e)}")
      error(key, default, "GENERAL")
  end

  defp value(name, ctx, key, default, type),
    do: evaluate(name, ctx, key, default, type: type).value

  defp error(key, default, code),
    do: %Result{key: key, value: default, reason: "ERROR", error_code: code}

  defp cfg(name), do: :persistent_term.get({__MODULE__, name, :cfg}, nil)
  defp loaded(name), do: :persistent_term.get({__MODULE__, name}, nil)
  defp server(name), do: Module.concat(name, "Flags")

  @doc false
  def context(m) when is_struct(m), do: m
  def context(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), context(v)} end)

  def context(l) when is_list(l) do
    if JSON.kv?(l),
      do: Map.new(l, fn {k, v} -> {to_string(k), context(v)} end),
      else: Enum.map(l, &context/1)
  end

  def context(v), do: v

  @boot_fields [
    {"variant", "variant"},
    {"reasonDetail", "reasonDetail"},
    {"ruleId", "ruleId"},
    {"errorCode", "errorCode"},
    {"experimentId", "experimentId"},
    {"flagId", "id"},
    {"flagVersion", "fv"},
    {"enum", "enum"}
  ]

  @doc """
  Evaluates for `ctx` on Ket and returns the blob for the browser SDK's `bootstrap` option (05 §6.5):
  `%{"version", "contextHash", "anonymousId"?, "appUserId"?, "flags"}`. Logs no exposure (the browser does, on
  first read). Only client-visible flags, as a pk would see them, unless `client_only: false`; `keys:` limits them.
  """
  @spec bootstrap(name(), context(), keyword()) :: {:ok, map()} | {:error, term()}
  def bootstrap(name, ctx, opts \\ []) do
    cfg = cfg(name) || raise ArgumentError, "KetSdk.Flags #{inspect(name)} is not started"
    ctx = context(ctx)

    body =
      [{"context", ctx}, {"exposures", "none"}] ++
        if(opts[:keys], do: [{"keys", opts[:keys]}], else: []) ++
        if(opts[:client_only] != false, do: [{"client_only", true}], else: [])

    req = %{
      method: :post,
      url: cfg.host <> "/f/v1/evaluate",
      headers:
        [{"authorization", "Bearer " <> cfg.key}, {"content-type", "application/json"}] ++
          KetSdk.Trace.headers(),
      body: JSON.encode!(body),
      timeout: Keyword.get(opts, :timeout, 10_000)
    }

    with {:ok, 200, _, resp} <- HTTP.request(cfg.adapter, req),
         {:ok, %{} = j} <- JSON.decode(resp) do
      user = if is_map(ctx["user"]), do: ctx["user"], else: %{}
      anon = id(user["anonymousId"])
      uid = id(user["appId"])

      flags =
        for {k, %{} = f} <- j["flags"] || %{}, into: %{} do
          d =
            for {to, from} <- @boot_fields, f[from] != nil, into: %{"key" => k}, do: {to, f[from]}

          {k, Map.merge(%{"value" => f["value"], "reason" => f["reason"] || "STATIC"}, d)}
        end

      {:ok,
       %{
         "version" => if(is_integer(j["version"]), do: j["version"], else: 0),
         "contextHash" => fnv("#{anon}|#{uid}"),
         "flags" => flags
       }
       |> then(&if(anon, do: Map.put(&1, "anonymousId", anon), else: &1))
       |> then(&if(uid, do: Map.put(&1, "appUserId", uid), else: &1))}
    else
      {:ok, status, _, _} -> {:error, {:status, status}}
      {:error, _} = e -> e
      _ -> {:error, :bad_response}
    end
  end

  # FNV-1a over UTF-16 code units, base 36: the browser SDK's identity hash (sdk-js util.ts `hash`)
  @doc false
  def fnv(s) do
    import Bitwise

    for(<<u::16 <- :unicode.characters_to_binary(s, :utf8, {:utf16, :big})>>,
      reduce: 0x811C9DC5
    ) do
      h -> bxor(h, u) * 0x01000193 &&& 0xFFFFFFFF
    end
    |> Integer.to_string(36)
    |> String.downcase()
  end

  # --- server-locality flags: one /f/v1/evaluate per context, cached ---

  defp remote(cfg, loaded, ctx, key, eopts) do
    h = :crypto.hash(:sha256, :erlang.term_to_binary(ctx, [:deterministic]))
    now = eopts[:now]

    flags =
      case :ets.lookup(cfg.cache, h) do
        [{_, exp, flags}] when exp > now -> flags
        _ -> fetch_remote(cfg, loaded, ctx, h, now)
      end

    case flags do
      {:error, code} ->
        error(key, eopts[:default], code)

      %{^key => %{} = j} ->
        r = %Result{
          key: key,
          value: j["value"],
          variant: j["variant"],
          reason: j["reason"] || "STATIC",
          reason_detail: j["reasonDetail"],
          rule_id: j["ruleId"],
          flag_version: j["fv"],
          flag_id: j["id"],
          experiment_id: j["experimentId"],
          error_code: j["errorCode"],
          members: j["enum"],
          track: true
        }

        r = if r.reason == "ERROR", do: %{r | value: eopts[:default]}, else: r
        Eval.check_type(r, r.members, eopts)

      _ ->
        error(key, eopts[:default], "FLAG_NOT_FOUND")
    end
  end

  defp fetch_remote(cfg, loaded, ctx, h, now) do
    keys = for {k, %{stub: true}} <- loaded.flags, do: k
    body = JSON.encode!(%{"context" => ctx, "keys" => keys, "exposures" => "none"})

    req = %{
      method: :post,
      url: cfg.host <> "/f/v1/evaluate",
      headers:
        [{"authorization", "Bearer " <> cfg.key}, {"content-type", "application/json"}] ++
          KetSdk.Trace.headers(),
      body: body,
      timeout: cfg.remote_timeout
    }

    with {:ok, 200, _, resp} <- HTTP.request(cfg.adapter, req),
         {:ok, %{"flags" => %{} = flags}} <- JSON.decode(resp) do
      bound(cfg.cache, @max_cached, [{{:_, :"$1", :_}, [{:<, :"$1", now}], [true]}])
      :ets.insert(cfg.cache, {h, now + cfg.ttl, flags})
      flags
    else
      {:error, _} -> {:error, "REMOTE_TIMEOUT"}
      _ -> {:error, "REMOTE_ERROR"}
    end
  end

  # shortcut: a full table drops its expired entries, then everything if still full; an LRU if it ever matters
  defp bound(tab, max, expired) do
    if :ets.info(tab, :size) >= max do
      :ets.select_delete(tab, expired)
      if :ets.info(tab, :size) >= max, do: :ets.delete_all_objects(tab)
    end
  end

  # --- exposures (05 §7.1) ---

  defp expose(_, _, %Result{reason: reason}, _) when reason in ["ERROR", "UNVERIFIED"], do: :ok
  defp expose(_, _, %Result{track: false}, _), do: :ok
  defp expose(_, _, %Result{variant: nil}, _), do: :ok

  defp expose(cfg, ctx, r, src) do
    user = if is_map(ctx["user"]), do: ctx["user"], else: %{}
    app = id(user["appId"])
    anon = id(user["anonymousId"])
    unit = r.unit || app || anon
    now = cfg.clock.()
    k = {unit, r.key, r.variant}

    fresh? =
      case :ets.lookup(cfg.seen, k) do
        [{_, t}] -> now - t >= @hour
        [] -> true
      end

    if unit && (app || anon) && fresh? do
      bound(cfg.seen, @max_exposed, [{{:_, :"$1"}, [{:<, :"$1", now - @hour}], [true]}])
      :ets.insert(cfg.seen, {k, now})

      props =
        [
          {"$flag", r.key},
          {"$flag_id", r.flag_id},
          {"$variant", r.variant},
          {"$reason", r.reason},
          {"$reason_detail", r.reason_detail},
          {"$rule_id", r.rule_id},
          {"$flag_version", r.flag_version},
          {"$experiment_id", r.experiment_id},
          {"$unit", unit},
          {"$eval_source", src}
        ]
        |> Enum.reject(&is_nil(elem(&1, 1)))

      KetSdk.capture(cfg.name, %{
        event: "$flag_exposure",
        user_id: app,
        anonymous_id: anon,
        properties: props
      })
    end

    :ok
  end

  defp id(s) when is_binary(s) and s != "", do: s
  defp id(n) when is_integer(n), do: Integer.to_string(n)
  defp id(_), do: nil

  # --- the rules: download, stream (05 §6.4), polling as the fallback ---

  def child_spec(opts),
    do: %{id: {__MODULE__, opts[:name]}, start: {__MODULE__, :start_link, [opts]}}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: server(opts[:name]))

  @impl true
  def init(opts) do
    name = opts[:name]

    cfg = %{
      name: name,
      host: String.trim_trailing(opts[:host], "/"),
      key: opts[:key],
      adapter: opts[:adapter] || HTTP.Httpc,
      clock: opts[:clock] || fn -> System.system_time(:millisecond) end,
      init_timeout: Keyword.get(opts, :init_timeout, 2000),
      remote_timeout: Keyword.get(opts, :remote_timeout, 50),
      ttl: Keyword.get(opts, :server_flag_ttl, 30_000),
      cache: :ets.new(:ket_flags_remote, [:set, :public, read_concurrency: true]),
      seen: :ets.new(:ket_flags_exposed, [:set, :public, write_concurrency: true]),
      counts: :ets.new(:ket_flags_counts, [:set, :public, write_concurrency: true])
    }

    :persistent_term.put({__MODULE__, name, :cfg}, cfg)
    Process.flag(:trap_exit, true)
    Process.send_after(self(), :summary, @minute)

    s = %{
      cfg: cfg,
      raw: nil,
      etag: nil,
      waiters: [],
      poll: Keyword.get(opts, :poll_interval, 30_000),
      timeout: Keyword.get(opts, :timeout, 10_000),
      stream?: Keyword.get(opts, :stream, true),
      stream: nil,
      fails: 0,
      polling: false,
      # the one live :poll timer; polling off leaves it to fire and stop, so a flap never starts a second loop
      poll_t: nil,
      # the summary event's id: it is about this process, not a user
      proc: "anon_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    }

    case opts[:rules_path] do
      nil ->
        {:ok, s, {:continue, :start}}

      path ->
        {:ok, payload} = path |> File.read!() |> JSON.decode()
        {:ok, put(s, payload)}
    end
  end

  @impl true
  def handle_continue(:start, s) do
    s = fetch(s)
    {:noreply, if(s.stream?, do: open(s), else: polling(s, true))}
  end

  @impl true
  def handle_call(:ready, from, s) do
    if loaded(s.cfg.name),
      do: {:reply, :ok, s},
      else: {:noreply, %{s | waiters: [from | s.waiters]}}
  end

  @impl true
  def handle_info(:poll, %{polling: true} = s) do
    {:noreply, fetch(%{s | poll_t: Process.send_after(self(), :poll, s.poll)})}
  end

  def handle_info(:poll, s), do: {:noreply, %{s | poll_t: nil}}

  def handle_info(:reopen, s), do: {:noreply, if(s.stream, do: s, else: open(s))}
  def handle_info(:summary, s), do: {:noreply, summary(s, true)}

  def handle_info({:ket_stream, h, msg}, %{stream: %{h: h}} = s),
    do: {:noreply, on_stream(s, msg)}

  def handle_info({:ket_idle, h}, %{stream: %{h: h}} = s) do
    HTTP.cancel(s.cfg.adapter, h)
    {:noreply, ended(s)}
  end

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_, s) do
    if s.stream, do: HTTP.cancel(s.cfg.adapter, s.stream.h)
    summary(s, false)
    :persistent_term.erase({__MODULE__, s.cfg.name})
    :persistent_term.erase({__MODULE__, s.cfg.name, :cfg})
  end

  defp fetch(s) do
    %{cfg: cfg} = s
    etag = if s.etag, do: [{"if-none-match", s.etag}], else: []

    req = %{
      method: :get,
      url: cfg.host <> "/f/v1/rules",
      headers: [{"authorization", "Bearer " <> cfg.key}, {"accept-encoding", "gzip"} | etag],
      body: nil,
      timeout: s.timeout
    }

    case HTTP.request(cfg.adapter, req) do
      {:ok, 200, headers, body} ->
        body =
          if HTTP.header(headers, "content-encoding") == "gzip",
            do: :zlib.gunzip(body),
            else: body

        {:ok, payload} = JSON.decode(body)
        %{put(s, payload) | etag: HTTP.header(headers, "etag")}

      {:ok, 304, _, _} ->
        s

      other ->
        Client.once(
          :rules,
          "flag rules fetch failed: #{inspect(other, limit: 5)}; keeping the last rules"
        )

        s
    end
  rescue
    e ->
      Client.once(:rules_bad, "flag rules could not be loaded: #{Exception.message(e)}")
      s
  end

  # a full payload (`/f/v1/rules`, or a stream `put`, also in the middle of a stream)
  defp put(s, %{"flags" => flags} = payload) when is_list(flags) do
    loaded = Eval.load(payload)
    :persistent_term.put({__MODULE__, s.cfg.name}, loaded)
    # shortcut: any rules change drops the whole remote cache, not only the flags it touched
    :ets.delete_all_objects(s.cfg.cache)
    Enum.each(s.waiters, &GenServer.reply(&1, :ok))
    %{s | waiters: [], raw: payload}
  end

  defp put(s, _), do: s

  # nil when the patch does not apply to the local version: the caller refetches
  defp patch(%{raw: %{"version" => v} = raw} = s, %{"base" => v} = p) do
    del = MapSet.new(List.wrap(p["delete"]))
    up = List.wrap(p["upsert"])
    gone = MapSet.union(del, MapSet.new(up, & &1["key"]))
    keep = Enum.reject(raw["flags"], &MapSet.member?(gone, &1["key"]))
    sets = Map.drop(Map.merge(raw["sets"] || %{}, p["sets"] || %{}), List.wrap(p["setsDelete"]))

    put(
      s,
      %{raw | "flags" => keep ++ up} |> Map.merge(%{"sets" => sets, "version" => p["version"]})
    )
  end

  defp patch(_, _), do: nil

  defp polling(s, on) do
    if on and s.poll_t == nil,
      do: %{s | polling: true, poll_t: Process.send_after(self(), :poll, s.poll)},
      else: %{s | polling: on}
  end

  defp open(s) do
    %{cfg: cfg} = s

    since =
      case s.raw do
        %{"version" => v} when is_integer(v) -> "?since=#{v}"
        _ -> ""
      end

    req = %{
      method: :get,
      url: cfg.host <> "/f/v1/stream" <> since,
      headers: [{"authorization", "Bearer " <> cfg.key}, {"accept", "text/event-stream"}],
      body: nil,
      timeout: s.timeout
    }

    case HTTP.stream(cfg.adapter, req, self()) do
      {:ok, h} -> idle(%{s | stream: %{h: h, buf: "", got: false, idle: nil}})
      {:error, _} -> down(s)
    end
  end

  # 60 s without data: reconnect
  defp idle(%{stream: st} = s) do
    if st.idle, do: Process.cancel_timer(st.idle)
    %{s | stream: %{st | idle: Process.send_after(self(), {:ket_idle, st.h}, @stream_idle)}}
  end

  defp on_stream(s, {:status, 200, hs}) do
    if String.starts_with?(HTTP.header(hs, "content-type") || "", "text/event-stream"),
      do: idle(s),
      else: down(s)
  end

  # not an event stream (an old server, a 503 shedding load, a proxy): poll, and try again in 60 s
  defp on_stream(s, {:status, _, _}), do: down(s)

  defp on_stream(s, {:data, chunk}) do
    s = idle(s)
    {done, [rest]} = Enum.split(String.split(s.stream.buf <> chunk, ~r/\r?\n\r?\n/), -1)
    Enum.reduce(done, %{s | stream: %{s.stream | buf: rest}}, &sse/2)
  end

  defp on_stream(s, _done_or_error), do: ended(s)

  defp sse(part, %{stream: st} = s) when st != nil do
    {ev, data} =
      part
      |> String.split(~r/\r?\n/)
      |> Enum.reduce({"", []}, fn line, {ev, data} ->
        case String.split(line, ":", parts: 2) do
          ["event", v] -> {String.replace_prefix(v, " ", ""), data}
          ["data", v] -> {ev, [String.replace_prefix(v, " ", "") | data]}
          _ -> {ev, data}
        end
      end)

    with true <- ev != "" and data != [],
         {:ok, j} <- JSON.decode(data |> Enum.reverse() |> Enum.join("\n")) do
      s = polling(%{s | stream: %{st | got: true}, fails: 0}, false)

      case ev do
        "put" -> put(s, j)
        "patch" -> patch(s, j) || resync(s)
        _ -> s
      end
    else
      _ -> s
    end
  end

  # a later part of a chunk after a resync closed the stream
  defp sse(_, s), do: s

  # `base` is not the local version: drop the stream, refetch, reopen
  defp resync(s) do
    HTTP.cancel(s.cfg.adapter, s.stream.h)
    s |> close() |> fetch() |> open()
  end

  defp close(%{stream: nil} = s), do: s

  defp close(%{stream: st} = s) do
    if st.idle, do: Process.cancel_timer(st.idle)
    %{s | stream: nil}
  end

  # a connection ended: jittered backoff 0.5 s → 30 s; after 3 failures in a row poll as well
  defp ended(s) do
    fails = if s.stream.got, do: 0, else: s.fails + 1
    s = %{close(s) | fails: fails}
    ms = min(30_000, trunc(500 * 2 ** max(0, min(fails, 10) - 1) * (1 + :rand.uniform())))
    Process.send_after(self(), :reopen, ms)
    if fails >= 3, do: polling(s, true), else: s
  end

  defp down(s) do
    if s.stream, do: HTTP.cancel(s.cfg.adapter, s.stream.h)
    Process.send_after(self(), :reopen, 60_000)
    s |> close() |> polling(true)
  end

  # --- eval counts (05 §6.3): one `$flag_eval_summary` per minute ---

  defp count(_cfg, %Result{error_code: "FLAG_NOT_FOUND"}, _), do: :ok

  defp count(cfg, r, src),
    do: :ets.update_counter(cfg.counts, {r.key, r.variant, src}, 1, {nil, 0})

  defp summary(s, again?) do
    if again?, do: Process.send_after(self(), :summary, @minute)
    rows = :ets.tab2list(s.cfg.counts)
    for {k, n} <- rows, do: :ets.update_counter(s.cfg.counts, k, -n)
    :ets.select_delete(s.cfg.counts, [{{:_, 0}, [], [true]}])
    now = s.cfg.clock.()

    if rows != [] do
      evals =
        for {{key, variant, src}, n} <- rows,
            do: [flag_key: key, variant: variant, source: src, evals: n]

      KetSdk.capture(s.cfg.name, %{
        event: "$flag_eval_summary",
        anonymous_id: s.proc,
        timestamp: now - rem(now, @minute),
        properties: [{"$evals", evals}]
      })
    end

    s
  end
end
