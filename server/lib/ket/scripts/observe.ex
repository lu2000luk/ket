defmodule Ket.Scripts.Observe do
  @moduledoc """
  Script observability (03 §14): one record per handler invocation, called by `Ket.Scripts.Dispatch` (03 §6.3 step
  6) and, for late logs and errors, by the bridge's `invocation.complete` / `log.flush`.

  `record/1` never blocks on I/O:

    1. telemetry `[:ket, :scripts, :dispatch]` (measurement `duration_us`; metadata `env_id, hook, variant, class,
       status, script, deployment_id, trigger_id, runtime` (`:js`, `:elixir` or `:external`)), where `status` is a dispatch status: `ok`, `error`, `timeout`,
       `rejected`, `shed`, `circuit_open`, `killed`, `filtered`, `effect_rejected`, `invalid_result`;
    2. when `Ket.Scripts.Observe.Writer` runs on this node: the `script_invocations` row (03 §14.1; `invalid_result`
       is stored as `error` with `error_name` `InvalidResult`), its `script_logs` lines (script logs, then one
       `debug` line `bridge spans` with `attrs.spans`, 03 §14.2) and, when captured, the ctx snapshot (03 §14.3)
       go to the writer and to the env's OTLP exports (`Ket.Otel.Export`, 12 §6.3); `filtered` invocations only
       bump a per-minute counter;
    3. the row (as `event: hook`) is published on the live tail stream `invocations` and each log line on
       `scripts` (`Ket.Ingest.Tail`, `tail:<env_id>:<stream>`; nothing happens without a viewer).

  Capture (03 §14.3, OD-30): every invocation that ran and failed (`error`, `timeout`, `killed`,
  `effect_rejected`, `invalid_result`) is captured; `ok` ones at the env's `scripts.capture_ok_rate`
  (`Ket.Scripts.Observe.Settings`: 0.01 outside production, 0 in production by default). The snapshot is the
  exact invoke body minus config (`ctx`) with the hook, version key, granted capabilities and what the version
  answered (`output`), stored as JSON in `Ket.Storage` kind `script-ctx` and named by the row's `ctx_ref`.
  PII-tagged property values are masked in it unless the deployment holds the `pii` grant.

  Retention: the CH rows have their TTLs (30 days, logs 7); snapshots are deleted after 7 days by
  `Ket.Scripts.Jobs.PruneCaptures` and on a DSR by `forget_user/2`.
  """

  alias Ket.Ingest.Tail
  alias Ket.Otel.Export
  alias Ket.Scripts.Bridge
  alias Ket.Scripts.Observe.{Read, Redact, Writer}

  @failures [:error, :timeout, :killed, :effect_rejected, :invalid_result]
  @max_message 1024
  @max_line 4096
  @max_attrs 16_384
  @max_lines 512
  @max_spans 256
  @span_chunk 64
  @levels %{"debug" => "debug", "info" => "info", "warn" => "warn", "error" => "error"}
  @telemetry_keys [
    :env_id,
    :hook,
    :variant,
    :class,
    :status,
    :script,
    :deployment_id,
    :trigger_id,
    :runtime
  ]

  @doc """
  Records one invocation. `inv` holds `env_id, hook, variant, status, script, deployment_id, trigger_id,
  duration_us` and, when known: `class` (`:request | :post_ack | :background | :durable`), `inv_id`, `script_id`,
  `scv_id`, `version_key`, `capabilities`, `org_id`, `project_id`, `family`, `resp` (what `Runtime.invoke/4`
  returned), `ctx` (the invoke ctx), `user`, `request_id`, `attempt`, `cache` (`:hit | :miss | :bypass`, the hook
  output cache of a handler with `deps`, 03 §6.4).
  """
  @spec record(map()) :: :ok
  def record(%{duration_us: us} = inv) do
    :telemetry.execute(
      [:ket, :scripts, :dispatch],
      %{duration_us: us},
      inv |> Map.take(@telemetry_keys) |> Map.put_new(:class, nil) |> Map.put_new(:runtime, :js)
    )

    if Writer.running?(), do: store(inv)
    :ok
  end

  defp cache_label(nil), do: ""
  defp cache_label(outcome), do: Atom.to_string(outcome)

  defp store(%{status: :filtered} = inv) do
    Writer.filtered(%{
      env_id: inv.env_id,
      script_id: inv[:script_id],
      version_id: inv[:scv_id],
      deployment_id: inv[:deployment_id],
      hook: inv.hook,
      hook_class: hook_class(inv)
    })
  end

  defp store(inv) do
    now = DateTime.utc_now()
    inv_id = inv[:inv_id] || Ket.ID.generate("inv")
    resp = resp_map(inv[:resp])
    ref = if capture?(inv), do: ref(inv, inv_id, now)
    {name, message, frame} = error(inv.status, inv[:resp])

    row = %{
      env_id: inv.env_id,
      ts: now,
      inv_id: inv_id,
      script: inv[:script],
      script_id: inv[:script_id],
      version_id: inv[:scv_id],
      deployment_id: inv[:deployment_id],
      hook: inv.hook,
      hook_class: hook_class(inv),
      runtime: to_string(inv[:runtime] || :js),
      trigger_id: to_string(inv[:trigger_id] || ""),
      user_id: user_id(inv[:ctx]),
      status: stored_status(inv.status),
      error_name: name,
      error_message: message,
      error_frame: frame,
      wall_us: max(inv.duration_us, 0),
      queue_us: 0,
      cpu_us: cpu_us(resp["cpu_ms"]),
      bridge_calls: int(get_in(resp, ["bridge", "calls"])),
      bridge_us: int(get_in(resp, ["bridge", "us"])),
      effects: length(list(resp["effects"])),
      attempt: max(int(inv[:attempt] || 1), 1),
      cold: resp["cold"] == true,
      node: Atom.to_string(node()),
      proc: int(resp["proc"]),
      log_lines: 0,
      ctx_ref: ref || "",
      request_id: to_string(inv[:request_id] || ""),
      # 03 §6.4: hit | miss | bypass for handlers with deps, '' otherwise
      cache: cache_label(inv[:cache]),
      # 12 §5.3: the tool's own id of the run it started
      external_ref: to_string(resp["external_ref"])
    }

    otel(list(resp["spans"]), row)

    # the request of an external hook has its own line; its span is exported, not logged as a bridge span
    bridge = Enum.reject(list(resp["spans"]), &match?(%{"kind" => "external"}, &1))
    logs = log_rows(row, list(resp["logs"]), bridge, 0)
    row = %{row | log_lines: Enum.count(logs, &(&1.message != "bridge spans"))}
    Writer.push(row, logs, ref && capture(inv, row, resp))
    Export.script(row, logs, list(resp["spans"]), ambient_trace())
    tail(row, logs)
  end

  # the caller's OTel trace (03 §14.2), so the exported invocation span joins it (12 §6.3)
  defp ambient_trace do
    case :otel_tracer.current_span_ctx() do
      :undefined ->
        nil

      ctx ->
        trace = to_string(:otel_span.hex_trace_id(ctx))

        if trace in ["", String.duplicate("0", 32)],
          do: nil,
          else: {trace, to_string(:otel_span.hex_span_id(ctx))}
    end
  rescue
    _ -> nil
  end

  @doc """
  Late logs, errors and spans of an invocation whose sync hook returned with floating bridge calls
  (`invocation.complete`), or lines a script flushed mid-invocation (`log.flush`). `call` is the bridge context.
  Errors become `error` lines. Sequence numbers start at `seq0` so they follow the invocation's own lines.
  """
  @spec late(map(), [map()], [map()], [map()]) :: :ok
  def late(call, logs, errors, spans) do
    if Writer.running?() do
      row = %{
        env_id: call.env_id,
        inv_id: call.inv,
        script: call[:script],
        script_id: call[:script_id],
        version_id: call[:scv_id],
        hook: call[:hook] || "",
        ts: DateTime.utc_now()
      }

      err_lines =
        for e <- Enum.take(list(errors), 20), is_map(e) do
          %{
            "ts" => System.os_time(:millisecond),
            "lvl" => "error",
            "msg" => "late error #{e["name"]}: #{e["message"]}"
          }
        end

      lines = log_rows(row, list(logs) ++ err_lines, list(spans), 256)
      if lines != [], do: Writer.push(nil, lines, nil)
      Export.script(nil, lines, [], nil)
      tail(nil, lines)
    end

    :ok
  end

  @doc "The captured snapshot at `ref` (a `ctx_ref`), decoded: `{:ok, map}` or `{:error, :not_found | :invalid}`."
  @spec load_capture(String.t()) :: {:ok, map()} | {:error, :not_found | :invalid}
  def load_capture(ref) do
    with {:ok, json} <- Ket.Storage.get(ref) |> found(),
         {:ok, %{"ctx" => _} = snap} <- Jason.decode(json) do
      {:ok, snap}
    else
      {:error, :not_found} -> {:error, :not_found}
      _ -> {:error, :invalid}
    end
  end

  defp found({:ok, _} = ok), do: ok
  defp found(_), do: {:error, :not_found}

  @doc "Deletes the captured ctx snapshots of `user_id` (`usr_`) in `env_id` (DSR erasure, 03 §14.3). `{:ok, n}`."
  @spec forget_user(String.t(), String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def forget_user(env_id, user_id, opts \\ []) do
    with {:ok, refs} <- Read.capture_refs(env_id, %{user_id: user_id}, opts),
         do: {:ok, Enum.count(refs, &(Ket.Storage.delete(&1) == :ok))}
  end

  @doc """
  Deletes the snapshots captured between 10 and 7 days ago (03 §14.3: 7-day lifecycle), run daily by
  `Ket.Scripts.Jobs.PruneCaptures`. `{:ok, deleted}`.
  shortcut: a three-day window over `script_invocations.ctx_ref`; a pruner down for longer leaves older
  snapshots behind (reads already treat them as expired). List storage by age once `Ket.Storage` has lifecycles.
  """
  @spec prune_captures(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def prune_captures(opts \\ []) do
    with {:ok, refs} <- Read.expired_refs(opts),
         do: {:ok, Enum.count(refs, &(Ket.Storage.delete(&1) == :ok))}
  end

  # --- rows --------------------------------------------------------------------------------------------------

  defp capture?(%{status: status, ctx: ctx} = inv) when ctx != nil do
    inv[:org_id] != nil and inv[:project_id] != nil and
      (status in @failures or
         (status == :ok and :rand.uniform() < Writer.capture_ok_rate(inv.env_id)))
  end

  defp capture?(_inv), do: false

  defp ref(inv, inv_id, now),
    do:
      Ket.Storage.key(
        %{org_id: inv.org_id, project_id: inv.project_id, env_id: inv.env_id},
        "script-ctx",
        inv_id,
        "json",
        now
      )

  defp capture(inv, row, resp) do
    %{
      project_id: inv.project_id,
      pii?: Enum.any?(inv[:capabilities] || [], &(&1 in ["pii", "pii:read"])),
      snapshot: %{
        "v" => 1,
        "inv_id" => row.inv_id,
        "env_id" => row.env_id,
        "ts" => DateTime.to_unix(row.ts, :millisecond),
        "hook" => row.hook,
        "family" => inv[:family],
        "hook_class" => row.hook_class,
        "script" => row.script,
        "script_id" => row.script_id,
        "deployment_id" => row.deployment_id,
        "scv_id" => row.version_id,
        "version_key" => inv[:version_key],
        "capabilities" => inv[:capabilities] || [],
        "trigger_id" => row.trigger_id,
        "user_id" => row.user_id,
        "request_id" => row.request_id,
        "ctx" => inv.ctx,
        # 03 §11: a returned or effected secret value never lands in a capture (the bridge still holds them here)
        "output" =>
          Bridge.scrub(row.inv_id, %{
            "status" => Atom.to_string(inv.status),
            "result" => resp["result"],
            "effects" => list(resp["effects"]),
            "error" => error_view(row)
          })
      }
    }
  end

  defp error_view(%{error_name: ""}), do: nil
  defp error_view(row), do: %{"name" => row.error_name, "message" => row.error_message}

  defp log_rows(row, logs, spans, seq0) do
    now = System.os_time(:millisecond)

    lines =
      for l <- Enum.take(logs, @max_lines), is_map(l) do
        %{
          ts: line_ts(l["ts"], now),
          level: Map.get(@levels, l["lvl"], "info"),
          message: l["msg"] |> to_string() |> Redact.scrub() |> trunc(@max_line),
          attrs: attrs(l["attrs"])
        }
      end

    spans = Enum.take(for(s <- spans, is_map(s), do: s), @max_spans)

    # several lines of @span_chunk, so one line's attrs stay under @max_attrs and decode whole
    span_line =
      for chunk <- Enum.chunk_every(spans, @span_chunk),
          do: %{ts: now, level: "debug", message: "bridge spans", attrs: attrs(%{spans: chunk})}

    (lines ++ span_line)
    |> Enum.with_index(seq0)
    |> Enum.map(fn {l, seq} ->
      Map.merge(l, %{
        env_id: row.env_id,
        inv_id: row.inv_id,
        script: row.script,
        script_id: row.script_id,
        version_id: row.version_id,
        hook: row.hook,
        seq: min(seq, 65_535)
      })
    end)
  end

  defp line_ts(ms, _now) when is_integer(ms) and ms > 0, do: ms
  defp line_ts(ms, now) when is_float(ms) and ms > 0, do: round(ms) |> max(0) |> min(now + 60_000)
  defp line_ts(_, now), do: now

  defp attrs(nil), do: ""

  defp attrs(a) do
    case Jason.encode(a) do
      {:ok, json} -> json |> Redact.scrub() |> fit_attrs()
      _ -> ""
    end
  end

  defp tail(row, logs) do
    if row, do: Tail.publish_rows(row.env_id, "invocations", [tail_row(row)])

    case logs do
      [%{env_id: env} | _] ->
        Tail.publish_rows(env, "scripts", Enum.map(logs, &tail_log/1))

      [] ->
        :ok
    end
  end

  defp tail_row(row) do
    row
    |> Map.take(~w(inv_id script script_id deployment_id hook hook_class trigger_id user_id status
         error_name wall_us bridge_calls effects cold log_lines runtime external_ref)a)
    |> Map.merge(%{
      event: row.hook,
      ts: row.ts,
      error_message: trunc(row.error_message, 256),
      captured: row.ctx_ref != ""
    })
  end

  defp tail_log(l) do
    %{
      event: l.hook,
      inv_id: l.inv_id,
      script: l.script,
      seq: l.seq,
      ts: DateTime.from_unix!(l.ts, :millisecond),
      level: l.level,
      message: trunc(l.message, 1024),
      attrs: trunc(l.attrs, 512)
    }
  end

  # 03 §14.2: the shim's bridge spans as children of the caller's OpenTelemetry span, when there is one (the SDK
  # exports them when KET_TELEMETRY_OTLP_ENDPOINT is configured; without a current span this is a no-op)
  defp otel([], _row), do: :ok

  defp otel(spans, row) do
    if :otel_tracer.current_span_ctx() != :undefined do
      tracer = :opentelemetry.get_application_tracer(__MODULE__)
      now = :opentelemetry.timestamp()
      start = now - System.convert_time_unit(row.wall_us, :microsecond, :native)
      parent = :otel_ctx.get_current()

      for %{"op" => op} = s <- Enum.take(spans, @max_spans) do
        at = start + System.convert_time_unit(int(s["start_offset_us"]), :microsecond, :native)
        dur = System.convert_time_unit(int(s["dur_us"]), :microsecond, :native)

        span =
          :otel_tracer.start_span(parent, tracer, "script.bridge " <> to_string(op), %{
            start_time: at,
            attributes: %{
              "ket.script" => to_string(row.script),
              "ket.hook" => row.hook,
              "ket.bridge.status" => to_string(s["status"])
            }
          })

        :otel_span.end_span(span, at + dur)
      end
    end

    :ok
  rescue
    _ -> :ok
  end

  defp hook_class(inv) do
    case inv[:class] do
      c when c in [:request, :post_ack] -> "sync"
      :background -> "background"
      :durable -> "durable"
      nil -> if inv[:variant] == :background, do: "background", else: "sync"
    end
  end

  defp stored_status(:invalid_result), do: "error"
  defp stored_status(s), do: Atom.to_string(s)

  # 12 §5.3: `status_<code>`, `connect`, `tls`, `timeout`, `invalid_result` or `circuit_open`, and the answer's excerpt
  defp error(status, {:ok, %{:external => _, "error" => e}}) when status != :ok,
    do: {e["name"], trunc(e["message"], @max_message), ""}

  defp error(:invalid_result, _), do: {"InvalidResult", "the result does not match the hook", ""}

  defp error(:effect_rejected, _),
    do: {"EffectRejected", "an effect is unknown or not allowed in this hook", ""}

  defp error(_status, {:ok, %{"error" => %{} = e}}) do
    {e["name"] |> to_string() |> trunc(100),
     e["message"] |> to_string() |> Redact.scrub() |> trunc(@max_message),
     e["stack"] |> frame() |> Redact.scrub()}
  end

  defp error(_status, {:error, %Ket.Error{code: code, message: msg}}),
    do: {Atom.to_string(code), msg |> to_string() |> Redact.scrub() |> trunc(@max_message), ""}

  defp error(_status, _), do: {"", "", ""}

  # shortcut: the stack's top frame as the runtime printed it; source-map resolution needs stored source maps
  # (the build pipeline, #52) and the crash symbolicator (#87)
  defp frame(stack) when is_binary(stack) do
    stack
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.find("", &String.starts_with?(&1, "at "))
    |> trunc(512)
  end

  defp frame(_), do: ""

  defp user_id(ctx) when is_map(ctx) do
    user = Map.get(ctx, :user) || Map.get(ctx, "user")

    id =
      if is_map(user), do: Map.get(user, :id) || Map.get(user, "id")

    if is_binary(id) and match?({:ok, _}, Ket.ID.decode(id, "usr")), do: id
  end

  defp user_id(_), do: nil

  defp resp_map({:ok, %{} = m}), do: m
  defp resp_map(_), do: %{}

  defp cpu_us(ms) when is_number(ms) and ms >= 0, do: min(round(ms * 1000), 4_294_967_295)
  defp cpu_us(_), do: nil

  defp int(n) when is_integer(n) and n >= 0, do: n
  defp int(_), do: 0

  defp list(l) when is_list(l), do: l
  defp list(_), do: []

  # attrs past @max_attrs keep a valid JSON object (a prefix of the JSON text as a string), never cut mid-value;
  # half the limit leaves room for the escaping of quotes and backslashes
  defp fit_attrs(json) when byte_size(json) <= @max_attrs, do: json
  defp fit_attrs(json), do: Jason.encode!(%{"truncated" => trunc(json, div(@max_attrs, 2))})

  defp trunc(s, n) when byte_size(s) <= n, do: s

  defp trunc(s, n) do
    # never split a UTF-8 sequence
    s |> binary_part(0, n) |> String.chunk(:valid) |> Enum.filter(&String.valid?/1) |> Enum.join()
  end
end
