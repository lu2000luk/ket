defmodule Ket.Otel.Export do
  @moduledoc """
  Per-env OTLP export (12 §6.3, #238): script invocations, AI proxy requests, script logs, kept request traces
  (13 §14, #258) and (opt-in) crash occurrences of an environment go to every `otlp` integration (`Ket.Integrations.Kinds.Otlp`, capability
  `telemetry_sink`) that resolves in it, and to every observability kind install with `telemetry_sink`
  (`Ket.Integrations.Obs`, #397, #398: every kind with an export capability), in the vendor's wire format
  (`Ket.Integrations.Obs.post/4`: OTLP, Zipkin v2, Loki push, Prometheus remote write) for the signals its matrix
  exports. Ket's own process telemetry stays with #125 (the global Erlang SDK, which cannot route per env).

  One process per node (every node: scripts, the AI proxy and the crash pipeline all report here). The callers
  (`Ket.Scripts.Observe`, `Ket.AI.Observe`, `Ket.Crashes.Pipeline`) first ask `wanted?/1`, an ETS read: an env's
  installs are loaded here (app DB, outside the request path) and cached for 30 s; a miss answers false and loads.
  An `otlp` integration change (`Ket.Integrations.topic/0`, after commit, every node) reloads every known env at once;
  the buffer of an install that no longer resolves is dropped (`reason: :removed`).
  Records then arrive by cast and are turned into spans and log records per install (`Ket.Otel.Export.Build`:
  the install's `signals`, `bridge_spans`, `ai_content`, `service_name`), sampled per trace at the install's
  `sample_ratio` (errors always kept: failed invocations, failed AI requests, error log lines, crashes).

  Each install has a buffer, flushed every `flush_ms` (1 s) or at `batch` (512) items by a task (one in flight per
  install). A flush posts traces and logs; on a retryable answer (429, 502, 503, 504, transport errors) it waits the
  `Retry-After` delay (capped at `max_retry_after_ms`, 30 s; exponential from 1 s without one) and tries again, up to
  `attempts` (3) in all, then drops. Every resource carries `service.instance.id` and `deployment.environment.name`
  (21 §5.1). `destinations/1` and `deliver/3` send one request to an install now (`request_traces.export`).
  Drops are counted with telemetry `[:ket, :otlp, :export, :dropped]` (`%{items}`,
  `%{signal, reason}`: `retries_exhausted`, `rejected`, `buffer_full`, `overload`, `removed`, `invalid` (a record
  that cannot be built)), metric
  `ket_otlp_export_dropped_total`; telemetry is lossy by design, the source rows stay in Ket. Past `max_buffer`
  (10,000) items per install the oldest are dropped, and casts are refused while the mailbox holds more than
  `max_queue` (10,000) messages.

  Options (`config :ket, Ket.Otel.Export`): `flush_ms`, `batch`, `max_buffer`, `max_queue`, `attempts`,
  `max_retry_after_ms`, `sleep` (a 1-arity fun, tests). `enabled: false` leaves the process out.
  """
  use GenServer
  require Logger

  alias Ket.Integrations.{Kinds, Obs}
  alias Ket.Integrations.Kinds.Otlp
  alias Ket.Otel.Export.Build

  @envs :ket_otlp_export_envs
  @ttl_ms 30_000
  @defaults [
    flush_ms: 1_000,
    batch: 512,
    max_buffer: 10_000,
    max_queue: 10_000,
    attempts: 3,
    max_retry_after_ms: 30_000,
    sleep: &Process.sleep/1
  ]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Whether the export process runs (`config :ket, Ket.Otel.Export, enabled: false` leaves it out)."
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(Application.get_env(:ket, __MODULE__, []), :enabled, true)

  @doc "Whether `env_id` has an OTLP export install (cached; a miss answers false and loads them)."
  @spec wanted?(String.t() | nil) :: boolean()
  def wanted?(nil), do: false

  def wanted?(env_id) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@envs, env_id) do
      [{_, wanted, exp}] when exp > now ->
        wanted

      found ->
        if :ets.insert_new(@envs, {{:loading, env_id}}),
          do: GenServer.cast(__MODULE__, {:load, env_id})

        match?([{_, true, _}], found)
    end
  rescue
    ArgumentError -> false
  end

  @doc """
  A script invocation: its `Ket.Scripts.Observe` row (nil for late lines), log rows, bridge spans and the ambient
  `{trace_hex, span_hex}` (or nil).
  """
  @spec script(map() | nil, [map()], [map()], {String.t(), String.t()} | nil) :: :ok
  def script(row, logs, spans, parent) do
    env_id = (row || List.first(logs) || %{})[:env_id]
    if wanted?(env_id), do: push(env_id, {:script, row, logs, spans, parent})
    :ok
  end

  @doc "An AI proxy request: its `Ket.AI.Observe` row and the bodies the writer stores (nil below `full`)."
  @spec ai(map(), map() | nil) :: :ok
  def ai(row, bodies) do
    if wanted?(row.env_id), do: push(row.env_id, {:ai, row, bodies})
    :ok
  end

  @doc """
  A kept request trace (`Ket.Traces.Store`): its spans (absolute unix ns, `ket.link.*` attributes and OTel span
  links already set); `error?` keeps it whatever the install's `sample_ratio` says. Exported by installs whose
  `signals` hold `request_traces`, with `ket.link.url` added (`Ket.Otel.Export.Build.request_spans/4`).
  """
  @spec request_trace(String.t(), [map()], boolean()) :: :ok
  def request_trace(env_id, spans, error?) do
    if wanted?(env_id), do: push(env_id, {:request_trace, env_id, spans, error?})
    :ok
  end

  @doc """
  `{trace_id, span_id}` (raw bytes) of the span this export gives a linked record (13 §15.5): a script invocation
  (`inv_`) or an AI request (`air_`; `inbound_trace` is the request's adopted trace id, the AI span's trace then).
  """
  @spec span_ref(String.t(), String.t(), binary() | nil) :: {binary(), binary()}
  defdelegate span_ref(kind, id, inbound_trace), to: Build

  @doc "A crash occurrence (`Ket.Otel.Export.Build.crash_log/2`)."
  @spec crash(String.t(), map()) :: :ok
  def crash(env_id, crash) do
    if wanted?(env_id), do: push(env_id, {:crash, env_id, crash})
    :ok
  end

  @doc "Reloads `env_id`'s installs now (after an integration change; tests)."
  @spec reload(String.t()) :: :ok
  def reload(env_id), do: GenServer.call(__MODULE__, {:reload, env_id}, 30_000)

  @doc "Posts everything buffered and waits for the flushes in flight. For tests and shutdown."
  @spec flush() :: :ok
  def flush, do: GenServer.call(__MODULE__, :flush_all, 120_000)

  defp push(env_id, item) do
    with pid when is_pid(pid) <- Process.whereis(__MODULE__),
         {:message_queue_len, n} <- Process.info(pid, :message_queue_len) do
      if n > config([], :max_queue),
        do: dropped(1, "all", :overload),
        else: GenServer.cast(pid, {:item, env_id, item})
    end
  end

  # --- server ---------------------------------------------------------------------------------------------------

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    if :ets.whereis(@envs) == :undefined, do: :ets.new(@envs, [:named_table, :public, :set])
    Phoenix.PubSub.subscribe(Ket.PubSub, Ket.Integrations.topic())
    {:ok, tasks} = Task.Supervisor.start_link()
    st = %{opts: opts, targets: %{}, bufs: %{}, busy: %{}, tasks: tasks, waiting: []}
    schedule(st)
    {:ok, st}
  end

  @impl true
  def handle_cast({:load, env_id}, st), do: {:noreply, load(st, env_id)}

  def handle_cast({:item, env_id, item}, st) do
    st =
      Enum.reduce(Map.get(st.targets, env_id, []), st, fn inst, st ->
        add(st, inst, safe_items(item, inst))
      end)

    {:noreply, st}
  end

  @impl true
  def handle_call({:reload, env_id}, _from, st), do: {:reply, :ok, load(st, env_id)}

  def handle_call(:flush_all, from, st) do
    st = Enum.reduce(Map.keys(st.bufs), st, &start_flush(&2, &1))

    if st.busy == %{},
      do: {:reply, :ok, st},
      else: {:noreply, %{st | waiting: [from | st.waiting]}}
  end

  @impl true
  def handle_info(:flush, st) do
    st = Enum.reduce(Map.keys(st.bufs), st, &start_flush(&2, &1))
    schedule(st)
    {:noreply, st}
  end

  def handle_info({ref, _result}, st) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, done(st, ref)}
  end

  def handle_info({:DOWN, ref, _, _, _}, st), do: {:noreply, done(st, ref)}

  def handle_info({:integrations_changed, kind}, st) do
    if exporter(kind),
      do: {:noreply, Enum.reduce(Map.keys(st.targets), st, &load(&2, &1))},
      else: {:noreply, st}
  end

  def handle_info(_msg, st), do: {:noreply, st}

  @impl true
  def terminate(_reason, st) do
    # best effort: one attempt per buffer, no retries, so shutdown is not held up by a slow collector
    for {_id, %{inst: inst} = buf} <- st.bufs do
      post(inst, "traces", Enum.reverse(buf.spans), 1, st.opts)
      post(inst, "logs", Enum.reverse(buf.logs), 1, st.opts)
    end

    :ok
  end

  defp schedule(st), do: Process.send_after(self(), :flush, config(st.opts, :flush_ms))

  # --- installs ---------------------------------------------------------------------------------------------------

  defp load(st, env_id) do
    targets = targets(env_id)
    :ets.insert(@envs, {env_id, targets != [], System.monotonic_time(:millisecond) + @ttl_ms})
    :ets.delete(@envs, {:loading, env_id})

    # an install's buffer keeps the newest settings (credentials rotate, endpoints move); a removed one's goes
    live = Map.new(targets, &{key(&1), &1})

    bufs =
      for {{_id, ^env_id} = k, buf} <- st.bufs, reduce: st.bufs do
        bufs ->
          case live do
            %{^k => i} -> Map.put(bufs, k, %{buf | inst: i})
            _ -> drop_buf(bufs, k, buf)
          end
      end

    %{st | targets: Map.put(st.targets, env_id, targets), bufs: bufs}
  rescue
    e ->
      Logger.warning("OTLP export installs of #{env_id} unavailable: #{Exception.message(e)}")
      :ets.insert(@envs, {env_id, false, System.monotonic_time(:millisecond) + 2_000})
      :ets.delete(@envs, {:loading, env_id})
      st
  end

  @doc """
  The enabled `otlp` installs (`telemetry_sink`) that resolve in `env_id`, with credentials and `:dashboard` (the
  env's dashboard URL); also read by `Ket.Obs.ProductMetrics` for the `ket_product_metrics` push.
  """
  @spec targets(String.t()) :: [map()]
  def targets(env_id), do: installs(env_id, &(&1 != nil and not match?({:push, _}, &1)))

  defp installs(env_id, wanted) do
    with %{project_id: project_id} <- Ket.Tenancy.get_environment(env_id),
         %{org_id: org_id} <- Ket.Tenancy.get_project(project_id) do
      target = %{org_id: org_id, project_id: project_id, env_id: env_id}
      base = dashboard(env_id, project_id, org_id)
      resource = resource(env_id)

      for %{row: r, overridden_by: nil} <- Ket.Integrations.list(target),
          r.enabled and "telemetry_sink" in r.provides and wanted.(exporter(r.kind)),
          {:ok, inst} <- [Ket.Integrations.resolved(r, env_id)],
          do: Map.merge(inst, %{dashboard: base, resource: resource})
    else
      _ -> []
    end
  end

  @doc """
  The resource attributes of Ket's exported data in `env_id` (21 §5.1): `service.instance.id` (this node) and
  `deployment.environment.name` (the env's slug).
  """
  @spec resource(String.t()) :: map()
  def resource(env_id) do
    env = Ket.Tenancy.get_environment(env_id)

    Map.reject(
      %{
        "service.instance.id" => to_string(node()),
        "deployment.environment.name" => env && env.slug
      },
      fn {_k, v} -> is_nil(v) end
    )
  end

  @doc """
  The enabled `telemetry_sink` installs that resolve in `env_id` and that Ket can export to (an `otlp` install or an
  observability kind), resolved with their credentials and `:dashboard` / `:resource` (as the exporter keeps them),
  and the Ket peers whose share takes a push (21 §9.4), which only the forward rules feed.
  `request_traces.export` sends to one of them.
  """
  @spec destinations(String.t()) :: [map()]
  def destinations(env_id),
    do: env_id |> installs(&(&1 != nil)) |> Enum.reject(&(receives(&1) == []))

  @doc """
  Sends an OTLP/JSON export request of `signal` to `inst` (one of `destinations/1`) now, in its wire format, without
  the buffer: `:ok`, or `{:error, message}` (also when the install does not export the signal). Retryable answers
  are retried as a flush would, up to the configured attempts.
  """
  @spec deliver(map(), String.t(), map()) :: :ok | {:error, String.t()}
  def deliver(inst, signal, req), do: deliver_attempt(inst, signal, req, 1)

  @doc """
  One attempt to send an OTLP/JSON export request of `signal` to `inst` (one of `destinations/1`), in its wire
  format: `:ok`, `{:retry, after_ms | nil}`, `{:error, message}` or `:skip` (the install does not take the signal).
  An `otlp` install and a Ket peer also get `headers`. The forwarders (`Ket.Otel.Forward.Worker`) keep their own retries.
  """
  @spec send_now(map(), String.t(), map(), map()) ::
          :ok | :skip | {:retry, non_neg_integer() | nil} | {:error, String.t()}
  def send_now(inst, signal, req, headers \\ %{}) do
    creds =
      Map.update(inst.credentials || %{}, "headers", headers, &Map.merge(&1 || %{}, headers))

    send_request(exporter(inst.kind), %{inst | credentials: creds}, signal, req)
  end

  @doc """
  What an install (`kind`, `id`) receives: the OTLP signals `traces`, `logs`, `metrics`, and of a Ket peer what its
  share takes, `events` and `alerts` too.
  """
  @spec receives(map()) :: [String.t()]
  def receives(%{kind: kind} = inst) do
    case exporter(kind) do
      :otlp -> ~w(traces logs metrics)
      {:obs, mod} -> Obs.signals(mod, "export")
      {:push, mod} -> mod.forward_signals(inst)
      nil -> []
    end
  end

  defp deliver_attempt(inst, signal, req, i) do
    attempts = config([], :attempts)

    case send_request(exporter(inst.kind), inst, signal, req) do
      :ok ->
        :ok

      :skip ->
        {:error, "#{inst.name} does not receive #{signal}"}

      {:retry, after_ms} when i < attempts ->
        config([], :sleep).(min(after_ms || 1000 * Integer.pow(2, i - 1), 5_000))
        deliver_attempt(inst, signal, req, i + 1)

      {:retry, _} ->
        {:error, "#{inst.name} is unavailable"}

      {:error, msg} ->
        {:error, msg}
    end
  end

  # how an install of `kind` is posted to: the OTLP kind itself, an observability kind's wire format, or nil
  defp exporter("otlp"), do: :otlp

  defp exporter(kind) do
    case Kinds.fetch(kind) do
      {:ok, mod} ->
        cond do
          Obs.kind?(mod) -> {:obs, mod}
          # another Ket instance (`Ket.Peering.Kind`)
          function_exported?(mod, :forward, 3) -> {:push, mod}
          true -> nil
        end

      _ ->
        nil
    end
  end

  @doc "The env's dashboard URL (`KET_PUBLIC_URL/<org>/<project>/<env>`), for `ket.link.url` (13 §15.5); nil without one."
  @spec dashboard(String.t(), String.t(), String.t()) :: String.t() | nil
  def dashboard(env_id, project_id, org_id) do
    with base when is_binary(base) <- Application.get_env(:ket, :boot, [])[:public_url],
         %{slug: env} <- Ket.Tenancy.get_environment(env_id),
         %{slug: prj} <- Ket.Tenancy.get_project(project_id),
         %{slug: org} <- Ket.Tenancy.get_org(org_id),
         do: "#{String.trim_trailing(base, "/")}/#{org}/#{prj}/#{env}",
         else: (_ -> nil)
  end

  # --- items ----------------------------------------------------------------------------------------------------

  defp items({:script, row, logs, spans, parent}, inst) do
    signals = Otlp.signals(inst)

    spans =
      if row && "script_spans" in signals,
        do: Build.script_spans(row, spans, parent, inst.config["bridge_spans"] != false),
        else: []

    logs = if "script_logs" in signals, do: Build.script_logs(logs, parent), else: []
    {sample(spans, inst), sample(logs, inst)}
  end

  defp items({:ai, row, bodies}, inst) do
    if "ai_spans" in Otlp.signals(inst),
      do: {sample([Build.ai_span(row, bodies, inst.config["ai_content"] == true)], inst), []},
      else: {[], []}
  end

  defp items({:request_trace, env_id, spans, error?}, inst) do
    if "request_traces" in Otlp.signals(inst),
      do: {sample(Build.request_spans(env_id, spans, error?, inst[:dashboard]), inst), []},
      else: {[], []}
  end

  defp items({:crash, env_id, crash}, inst) do
    if "crash_logs" in Otlp.signals(inst),
      do: {[], [Build.crash_log(env_id, crash)]},
      else: {[], []}
  end

  # one malformed record must not take the process (and every install's buffer) down
  defp safe_items(item, inst) do
    items(item, inst)
  rescue
    e ->
      Logger.warning("OTLP export skipped a record: #{Exception.message(e)}")
      dropped(1, "all", :invalid)
      {[], []}
  end

  defp sample(items, inst) do
    ratio = inst.config["sample_ratio"] || 1
    Enum.filter(items, &(&1.error or Build.sampled?(&1.trace_id, ratio)))
  end

  # --- buffers ----------------------------------------------------------------------------------------------------

  defp add(st, _inst, {[], []}), do: st

  defp add(st, inst, {spans, logs}) do
    buf = Map.get(st.bufs, key(inst), %{inst: inst, spans: [], logs: [], n: 0})
    max = config(st.opts, :max_buffer)

    buf = %{
      buf
      | spans: Enum.reverse(spans, buf.spans),
        logs: Enum.reverse(logs, buf.logs),
        n: buf.n + length(spans) + length(logs)
    }

    buf = if buf.n > max, do: trim(buf, max), else: buf
    st = %{st | bufs: Map.put(st.bufs, key(inst), buf)}
    if buf.n >= config(st.opts, :batch), do: start_flush(st, key(inst)), else: st
  end

  defp drop_buf(bufs, k, buf) do
    dropped(length(buf.spans), "traces", :removed)
    dropped(length(buf.logs), "logs", :removed)
    Map.delete(bufs, k)
  end

  # one buffer per install and env: an org install resolves with each env's override
  defp key(inst), do: {inst.id, inst.env_id}

  # the newest stay (lists are newest first)
  defp trim(buf, max) do
    spans = Enum.take(buf.spans, max)
    logs = Enum.take(buf.logs, max(max - length(spans), 0))
    dropped(length(buf.spans) - length(spans), "traces", :buffer_full)
    dropped(length(buf.logs) - length(logs), "logs", :buffer_full)
    %{buf | spans: spans, logs: logs, n: length(spans) + length(logs)}
  end

  defp start_flush(st, id) do
    case st.bufs[id] do
      %{n: n} = buf when n > 0 and not is_map_key(st.busy, id) ->
        opts = st.opts
        inst = buf.inst
        spans = Enum.reverse(buf.spans)
        logs = Enum.reverse(buf.logs)

        task =
          Task.Supervisor.async_nolink(st.tasks, fn ->
            post(inst, "traces", spans, config(opts, :attempts), opts)
            post(inst, "logs", logs, config(opts, :attempts), opts)
          end)

        %{
          st
          | bufs: Map.put(st.bufs, id, %{buf | spans: [], logs: [], n: 0}),
            busy: Map.put(st.busy, id, task.ref)
        }

      _ ->
        st
    end
  end

  defp done(st, ref) do
    busy = for {id, r} <- st.busy, r != ref, into: %{}, do: {id, r}
    st = %{st | busy: busy}

    if busy == %{} and st.waiting != [] do
      Enum.each(st.waiting, &GenServer.reply(&1, :ok))
      %{st | waiting: []}
    else
      st
    end
  end

  # --- delivery ---------------------------------------------------------------------------------------------------

  defp post(_inst, _signal, [], _attempts, _opts), do: :ok

  defp post(inst, signal, items, attempts, opts) do
    req =
      Build.request(signal, items, inst.config["service_name"] || "ket", inst[:resource] || %{})

    attempt(inst, signal, req, length(items), 1, attempts, opts)
  end

  defp attempt(inst, signal, req, n, i, attempts, opts) do
    case send_request(exporter(inst.kind), inst, signal, req) do
      :skip ->
        :ok

      :ok ->
        :telemetry.execute([:ket, :otlp, :export, :sent], %{items: n}, %{signal: signal})

      {:retry, after_ms} when i < attempts ->
        cap = config(opts, :max_retry_after_ms)
        config(opts, :sleep).(min(after_ms || 1000 * Integer.pow(2, i - 1), cap))
        attempt(inst, signal, req, n, i + 1, attempts, opts)

      {:retry, _} ->
        dropped(n, signal, :retries_exhausted)

      {:error, msg} ->
        Logger.warning("OTLP export to integration #{inst.name} failed: #{msg}")
        dropped(n, signal, :rejected)
    end
  rescue
    e ->
      Logger.warning("OTLP export to integration #{inst.name} failed: #{Exception.message(e)}")
      dropped(n, signal, :rejected)
  end

  defp send_request(:otlp, inst, signal, req), do: Otlp.post(inst, signal, req)

  # an observability kind exports the signals of its matrix only
  defp send_request({:obs, mod}, inst, signal, req) do
    if signal in Obs.signals(mod, "export"), do: Obs.post(mod, inst, signal, req), else: :skip
  end

  # `events`, `alerts` and OTLP to another Ket, with the hop header
  defp send_request({:push, mod}, inst, signal, req), do: mod.forward(inst, signal, req)

  defp send_request(nil, _inst, _signal, _req), do: {:error, "the kind no longer exports"}

  defp dropped(0, _signal, _reason), do: :ok

  defp dropped(n, signal, reason),
    do:
      :telemetry.execute([:ket, :otlp, :export, :dropped], %{items: n}, %{
        signal: signal,
        reason: reason
      })

  defp config(opts, name),
    do:
      Keyword.get(opts, name) ||
        Keyword.get(Application.get_env(:ket, __MODULE__, []), name, @defaults[name])
end
