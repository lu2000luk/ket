defmodule KetSdk.Crash do
  @moduledoc """
  Crash reporting (06 §2): `ket.crash` items in a crash envelope to `POST /i/v1/envelope` (06 §2.2.1–§2.2.2),
  started by `KetSdk` unless `crashes: false`.

  - `KetSdk.Crash.Handler`, a `:logger` handler (installed unless `capture_logger: false`), turns crash reports
    (`proc_lib` crashes, `gen_server` / `gen_statem` terminations, Task failures, anything logged at error with
    `crash_reason` metadata such as a Plug adapter's request crash) into crashes with `handled: false`.
  - `KetSdk.capture_exception/3` and `KetSdk.capture_message/3` report by hand (`handled: true`).
  - Each crash carries `release`, `environment` and `client` (options), the user from the process's Logger
    metadata (`KetSdk.set_user/2`: `:ket_user_id`, `:ket_anonymous_id`), the request `KetSdk.Plug` saw, the
    `$active_flags` (`{key: variant}`, ≤ 50) read in the process (05 §7.1) under `extra`, and the Logger
    `request_id` as a tag.
  - Bounded: at most `crash_rate` crashes a minute (default 10) and 30 queued envelopes; what is dropped is told to
    the server in a `client_report` item. One request in flight; 429/5xx/network errors retry with backoff (3
    tries, honouring `Retry-After`); 401/403 pause sending for an hour.
  - `sample_rate` (1.0), `ignore` (exception modules, or regexes on the message) and `before_send_crash`
    (`fn item -> item | nil end`, on the `ket.crash` map with string keys) filter crashes. Plug exceptions with a
    status below 500 (`Plug.Exception`) are not crashes.
  """
  use GenServer
  require Logger

  alias KetSdk.{Client, HTTP, JSON, Wire}

  @version Mix.Project.config()[:version]
  @max_queue 30
  @max_flags 50
  @tries 3
  @hour 3_600_000
  @minute 60_000
  @compress_over 4096
  @flags_key :"$ket_active_flags"
  @request_key :"$ket_request"
  @seen_key :"$ket_crash_seen"
  @system_apps [:elixir, :stdlib, :kernel, :logger, :compiler, :ket_sdk, :plug, :bandit] ++
                 [
                   :cowboy,
                   :ranch,
                   :plug_cowboy,
                   :phoenix,
                   :thousand_island,
                   :oban,
                   :ecto,
                   :db_connection
                 ]

  # --- in the reporting process ---

  @doc false
  def note_flag(key, variant) do
    m = Process.get(@flags_key, %{})

    if map_size(m) < @max_flags or is_map_key(m, key),
      do: Process.put(@flags_key, Map.put(m, key, variant))

    :ok
  end

  @doc "Sets the request context for crashes reported by this process (`KetSdk.Plug` calls it)."
  @spec set_request(map() | nil) :: :ok
  def set_request(req) do
    Process.put(@request_key, req)
    :ok
  end

  @doc """
  Reports `kind` (`:error`, `:exit`, `:throw`) / `reason` with `stack`. Opts: `:handled` (true), `:level`
  (`"error"`), `:mechanism`, `:user_id`, `:anonymous_id`, `:tags`, `:extra`, `:request`, `:fingerprint`, `:meta`
  (Logger metadata; default the process's). Never raises.
  """
  @spec report(atom(), :error | :exit | :throw, term(), Exception.stacktrace(), keyword()) :: :ok
  def report(name, kind, reason, stack, opts \\ []) do
    {kind, reason, stack} = unwrap(kind, reason, stack)

    with %{} = cfg <- :persistent_term.get({__MODULE__, name}, nil),
         true <- fresh?(reason, opts),
         {type, value} = describe(kind, reason, stack),
         false <- ignored?(cfg, reason, value),
         true <- :rand.uniform() <= cfg.sample_rate do
      ex = %{
        "type" => type,
        "value" => value,
        "mechanism" => %{"type" => opts[:mechanism] || "generic", "handled" => handled(opts)},
        "stacktrace" => %{"frames" => frames(stack, cfg.in_app)}
      }

      send_item(name, cfg, item(cfg, [{"exception", [ex]}], opts))
    end

    :ok
  rescue
    _ -> :ok
  end

  @doc "Reports a message (no exception). Same opts as `report/5`; level `\"info\"` unless given."
  @spec message(atom(), String.t(), keyword()) :: :ok
  def message(name, msg, opts \\ []) do
    case :persistent_term.get({__MODULE__, name}, nil) do
      nil ->
        :ok

      cfg ->
        send_item(
          name,
          cfg,
          item(cfg, [{"message", to_string(msg)}], Keyword.put_new(opts, :level, "info"))
        )
    end

    :ok
  rescue
    _ -> :ok
  end

  # an exit carrying an exception and its stack (a gen_server or Task crash) is that exception
  defp unwrap(:exit, {e, st}, _) when is_exception(e) and is_list(st), do: {:error, e, st}
  defp unwrap(kind, reason, stack), do: {kind, reason, stack}

  # a crash is often logged twice by the dying process (gen_server terminate, then the proc_lib crash report),
  # or reported by hand and then logged by the adapter: an unhandled report of the last reason is skipped
  defp fresh?(reason, opts) do
    h = :erlang.phash2(reason)
    dup? = Process.get(@seen_key) == h
    Process.put(@seen_key, h)
    handled(opts) or not dup?
  end

  defp handled(opts), do: Keyword.get(opts, :handled, true)

  defp describe(:error, reason, stack) do
    e = Exception.normalize(:error, reason, stack)
    {inspect(e.__struct__), safe_message(e)}
  end

  defp describe(kind, reason, _),
    do: {to_string(kind), inspect(reason, limit: 50, printable_limit: 1000)}

  defp safe_message(e) do
    Exception.message(e)
  rescue
    _ -> inspect(e, limit: 50)
  end

  defp ignored?(cfg, reason, value) do
    plug_4xx?(reason) or
      Enum.any?(cfg.ignore, fn
        %Regex{} = re -> value =~ re
        mod when is_atom(mod) -> is_struct(reason, mod)
        _ -> false
      end)
  end

  defp plug_4xx?(reason) do
    is_exception(reason) and Code.ensure_loaded?(Plug.Exception) and
      apply(Plug.Exception, :status, [reason]) < 500
  rescue
    _ -> false
  end

  defp frames(stack, in_app) when is_list(stack),
    do: stack |> Enum.reverse() |> Enum.map(&frame(&1, in_app))

  defp frames(_, _), do: []

  defp frame({mod, fun, arity, loc}, in_app) when is_atom(mod) do
    arity = if is_list(arity), do: length(arity), else: arity

    %{
      "module" => inspect(mod),
      "function" => "#{fun}/#{arity}",
      "filename" => to_string(loc[:file] || ""),
      "lineno" => loc[:line],
      "in_app" => in_app?(mod, in_app)
    }
  end

  defp frame({fun, arity, loc}, _) do
    %{"function" => "#{inspect(fun)}/#{if is_list(arity), do: length(arity), else: arity}"}
    |> Map.put("filename", to_string(loc[:file] || ""))
    |> Map.put("lineno", loc[:line])
  end

  defp frame(other, _), do: %{"function" => inspect(other, limit: 10)}

  defp in_app?(mod, in_app) do
    case :application.get_application(mod) do
      {:ok, app} when is_list(in_app) -> app in in_app
      {:ok, app} -> app not in @system_apps
      :undefined -> false
    end
  end

  defp item(cfg, body, opts) do
    meta = Keyword.get_lazy(opts, :meta, fn -> Map.new(Logger.metadata()) end)
    now = cfg.clock.()
    flags = Process.get(@flags_key, %{})
    tags = Map.new(opts[:tags] || %{}, fn {k, v} -> {to_string(k), to_string(v)} end)

    tags =
      if rid = meta[:request_id], do: Map.put_new(tags, "request_id", to_string(rid)), else: tags

    extra = Map.new(opts[:extra] || %{}, fn {k, v} -> {to_string(k), v} end)
    extra = if flags != %{}, do: Map.put(extra, "$active_flags", flags), else: extra

    user = %{
      "app_user_id" => opts[:user_id] || meta[:ket_user_id],
      "anonymous_id" => opts[:anonymous_id] || meta[:ket_anonymous_id]
    }

    ([
       {"event_id", Wire.uuidv7(now)},
       {"timestamp", now},
       {"platform", "elixir"},
       {"level", to_string(opts[:level] || "error")},
       {"handled", handled(opts)},
       {"release", cfg.release},
       {"environment", cfg.environment},
       {"client", cfg.client},
       {"fingerprint", opts[:fingerprint]}
     ] ++
       body ++
       [
         {"contexts", contexts()},
         {"tags", tags},
         {"extra", extra},
         {"request", opts[:request] || Process.get(@request_key)},
         {"user", user}
       ])
    |> Enum.reject(&is_nil(elem(&1, 1)))
    |> Map.new()
  end

  defp contexts do
    {family, os} = :os.type()

    %{
      "runtime" => %{"name" => "elixir", "version" => System.version()},
      "os" => %{"name" => "#{family}/#{os}"},
      "otp" => %{"version" => to_string(:erlang.system_info(:otp_release))}
    }
  end

  defp send_item(name, cfg, item) do
    case cfg.before_send.(item) do
      nil ->
        :ok

      item ->
        # encoded here, so a value JSON cannot hold fails this report and not the sender
        entry = {item["event_id"], JSON.encode!(item)}
        pid = GenServer.whereis(Module.concat(name, "Crash"))

        case pid && Process.info(pid, :message_queue_len) do
          {:message_queue_len, n} when n < 100 -> GenServer.cast(pid, {:crash, entry})
          _ -> :ok
        end
    end
  end

  # --- the sender ---

  def child_spec(opts),
    do: %{id: {__MODULE__, opts[:name]}, start: {__MODULE__, :start_link, [opts]}, shutdown: 6000}

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Module.concat(opts[:name], "Crash"))

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    name = opts[:name]
    clock = opts[:clock] || fn -> System.system_time(:millisecond) end

    cfg = %{
      release: opts[:release],
      environment: opts[:environment],
      client: opts[:client],
      sample_rate: Keyword.get(opts, :sample_rate, 1.0),
      ignore: List.wrap(opts[:ignore]),
      in_app: opts[:in_app],
      before_send: opts[:before_send_crash] || (& &1),
      clock: clock
    }

    :persistent_term.put({__MODULE__, name}, cfg)
    handler = Module.concat(name, "CrashHandler")

    if Keyword.get(opts, :capture_logger, true) do
      :logger.remove_handler(handler)

      :ok =
        :logger.add_handler(handler, KetSdk.Crash.Handler, %{level: :error, config: %{name: name}})
    end

    {:ok,
     %{
       name: name,
       handler: handler,
       url: String.trim_trailing(opts[:host], "/") <> "/i/v1/envelope",
       key: opts[:key],
       adapter: opts[:adapter] || HTTP.Httpc,
       timeout: Keyword.get(opts, :timeout, 10_000),
       rate: Keyword.get(opts, :crash_rate, 10),
       clock: clock,
       window: {0, 0},
       queue: [],
       dropped: %{},
       # the drop counts the request in flight reports in its client_report
       reported: %{},
       inflight: nil,
       tries: 0,
       next_at: 0,
       paused_until: 0,
       timer: nil
     }}
  end

  @impl true
  def handle_cast({:crash, item}, s) do
    now = s.clock.()
    {start, n} = if now - elem(s.window, 0) >= @minute, do: {now, 0}, else: s.window

    s =
      cond do
        n >= s.rate ->
          drop(s, "ratelimit_backoff", 1)

        length(s.queue) >= @max_queue ->
          # the head stays while it is in flight: result/2 pops it, so the oldest waiting one goes
          queue =
            case {s.inflight, s.queue} do
              {nil, [_ | rest]} -> rest
              {_, [head, _ | rest]} -> [head | rest]
            end

          %{drop(s, "queue_overflow", 1) | queue: queue ++ [item]}

        true ->
          %{s | queue: s.queue ++ [item]}
      end

    {:noreply, pump(%{s | window: {start, n + 1}})}
  end

  @impl true
  def handle_call(:stats, _, s),
    do: {:reply, %{queued: length(s.queue), dropped: s.dropped, inflight: s.inflight != nil}, s}

  def handle_call(:flush, _, s), do: {:reply, :ok, s |> await(s.timeout + 1000) |> drain(1)}

  @impl true
  def handle_info(:tick, s), do: {:noreply, pump(%{s | timer: nil})}

  def handle_info({:DOWN, ref, :process, _, reason}, %{inflight: {_, ref}} = s) do
    res = with({:ket_result, r} <- reason, do: r, else: (other -> {:error, other}))
    {:noreply, %{s | inflight: nil} |> result(res) |> pump()}
  end

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_, s) do
    :logger.remove_handler(s.handler)
    s |> await(2000) |> drain(1)
    :persistent_term.erase({__MODULE__, s.name})
  end

  defp drop(s, reason, n), do: %{s | dropped: Map.update(s.dropped, reason, n, &(&1 + n))}

  defp pump(%{inflight: nil, queue: [item | _]} = s) do
    now = s.clock.()

    if now < s.next_at or now < s.paused_until do
      arm(s, max(s.next_at, s.paused_until) - now)
    else
      req = request(s, item, now)
      adapter = s.adapter
      {pid, ref} = spawn_monitor(fn -> exit({:ket_result, HTTP.request(adapter, req)}) end)
      %{s | inflight: {pid, ref}, reported: s.dropped}
    end
  end

  defp pump(s), do: s

  defp arm(%{timer: nil} = s, ms), do: %{s | timer: Process.send_after(self(), :tick, max(ms, 0))}
  defp arm(s, _), do: s

  defp request(s, item, now) do
    body = envelope(item, s.dropped, now)

    {body, enc} =
      if byte_size(body) >= @compress_over do
        if Wire.zstd?(),
          do: {Wire.compress(body, :zstd), "zstd"},
          else: {:zlib.gzip(body), "gzip"}
      else
        {body, nil}
      end

    headers =
      [{"authorization", "Bearer " <> s.key}, {"content-type", "application/x-ket-envelope"}] ++
        if(enc, do: [{"content-encoding", enc}], else: [])

    %{method: :post, url: s.url, headers: headers, body: body, timeout: s.timeout}
  end

  @doc false
  def envelope({event_id, payload}, dropped, now) do
    sdk = [name: "ket.elixir", version: @version]
    header = JSON.encode!(sdk: sdk, sent_at: JSON.iso_ms(now), event_id: event_id)

    report =
      if dropped != %{} do
        discarded = for {r, n} <- dropped, do: [reason: r, category: "error", quantity: n]

        [
          part(
            "client_report",
            JSON.encode!(timestamp: JSON.iso_ms(now), discarded_events: discarded)
          )
        ]
      else
        []
      end

    IO.iodata_to_binary([header, "\n", part("ket.crash", payload) | report])
  end

  defp part(type, payload) do
    h = JSON.encode!(type: type, length: byte_size(payload), content_type: "application/json")
    [h, "\n", payload, "\n"]
  end

  defp result(%{queue: [_ | rest]} = s, res) do
    status = with({:ok, st, _, _} <- res, do: st, else: (_ -> 0))
    now = s.clock.()

    cond do
      status in 200..299 ->
        left = Map.merge(s.dropped, s.reported, fn _, a, b -> a - b end)

        %{
          s
          | queue: rest,
            tries: 0,
            next_at: 0,
            dropped: Map.filter(left, fn {_, n} -> n > 0 end)
        }

      status in [401, 403] ->
        Logger.warning("[ket] crash ingest answered #{status}: crashes paused for 1 h")
        %{drop(s, "send_error", length(s.queue)) | queue: [], paused_until: now + @hour}

      (status == 0 or status >= 500 or status in [408, 429]) and s.tries + 1 < @tries ->
        wait = max(trunc(:rand.uniform() * 1000 * 2 ** s.tries), retry_after(res))
        %{s | tries: s.tries + 1, next_at: now + wait}

      true ->
        %{drop(s, "network_error", 1) | queue: rest, tries: 0, next_at: 0}
    end
  end

  defp retry_after({:ok, _, headers, _}) do
    case Integer.parse(HTTP.header(headers, "retry-after") || "") do
      {sec, ""} -> sec * 1000
      _ -> 0
    end
  end

  defp retry_after(_), do: 0

  defp await(%{inflight: nil} = s, _), do: s

  defp await(%{inflight: {pid, ref}} = s, ms) do
    receive do
      {:DOWN, ^ref, :process, _, reason} ->
        res = with({:ket_result, r} <- reason, do: r, else: (other -> {:error, other}))
        result(%{s | inflight: nil}, res)
    after
      ms ->
        Process.exit(pid, :kill)
        %{s | inflight: nil}
    end
  end

  # what is queued, one try each (flush and shutdown)
  defp drain(%{queue: [item | _], paused_until: p} = s, _) do
    now = s.clock.()

    if now < p do
      s
    else
      res = HTTP.request(s.adapter, request(s, item, now))
      s = result(%{s | tries: @tries, reported: s.dropped}, res)
      drain(s, 1)
    end
  end

  defp drain(s, _), do: s

  @doc false
  def once(kind, msg), do: Client.once(kind, msg)
end

defmodule KetSdk.Crash.Handler do
  @moduledoc """
  The `:logger` handler behind `KetSdk.Crash`: error-level events that carry a crash (a `crash_reason` in the
  metadata, a `proc_lib` crash report, a `gen_server` / `gen_statem` termination) become `ket.crash` items. It runs in
  the logging process, which for a crash report is the process that died, so its Logger metadata, active flags and
  request are the crash's.
  """

  @doc false
  def log(%{level: level, msg: msg, meta: meta}, %{config: %{name: name}}) do
    with true <- level in [:error, :critical, :alert, :emergency],
         {kind, reason, stack} <- crash(msg, meta) do
      KetSdk.Crash.report(name, kind, reason, stack,
        handled: false,
        mechanism: "logger",
        level: if(level == :error, do: "error", else: "fatal"),
        meta: meta
      )
    end

    :ok
  rescue
    _ -> :ok
  end

  defp crash(_, %{crash_reason: {reason, stack}}) when is_list(stack) do
    cond do
      is_exception(reason) -> {:error, reason, stack}
      match?({:nocatch, _}, reason) -> {:throw, elem(reason, 1), stack}
      true -> {:exit, reason, stack}
    end
  end

  defp crash({:report, %{label: {:proc_lib, :crash}, report: [info | _]}}, _)
       when is_list(info) do
    case info[:error_info] do
      {kind, reason, stack} when is_list(stack) -> {kind, reason, stack}
      _ -> nil
    end
  end

  defp crash({:report, %{label: {mod, :terminate}, reason: {reason, stack}}}, _)
       when mod in [:gen_server, :gen_statem, :gen_event] and is_list(stack) do
    if is_exception(reason), do: {:error, reason, stack}, else: {:exit, reason, stack}
  end

  defp crash(_, _), do: nil
end
