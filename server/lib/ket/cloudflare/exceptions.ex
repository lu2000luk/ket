defmodule Ket.Cloudflare.Exceptions do
  @moduledoc """
  Uncaught exceptions of workers as crash occurrences (28 §19 idea 2, #587), from every path that delivers them:

    * **spans** of the OTLP export: their `exception` events, else a span whose `cloudflare.outcome` is `exception`;
    * its **logs**: `exception` records, else the invocation record with that outcome;
    * **Logpush** `workers_trace_events` and the **Tail Worker**: one `exception` record per entry of `Exceptions[]`.

  One exception seen on two paths is one occurrence: it is known by the worker, its invocation and its place among the
  invocation's different exceptions, and the occurrence's `event_id` is made from those. The invocation is its ray id;
  without one (cron, queue, alarm) the schedule or the start time, which the paths share, and its invocation id.
  `Ket.Cloudflare.Dedupe` remembers it for `KET_CLOUDFLARE_DEDUPE_S`, over all nodes with Valkey, once it is stored: what
  a full WAL or the crash rate refused can still come over the next path.

  A path that only knows the outcome waits `KET_CLOUDFLARE_EXCEPTION_WAIT_S` for one with the type, message and stack.

  The occurrence has platform `cloudflare-worker`, the version id as release and a fingerprint of worker, type and top
  frame (the minified file's line and column change with every deploy), or the normalized message without a stack. It
  passes the crash pipeline as an SDK's does: PII rules, the env's crash rate, the storm guard, alerts and hooks.
  `cloudflare.workerException` fires once for each.
  `KET_CLOUDFLARE_CRASHES=false` keeps the hook and stores no crashes.
  """
  require Logger

  alias Ket.Cloudflare
  alias Ket.Cloudflare.{Dedupe, Hooks}
  alias Ket.Cloudflare.Logpush.Mapper
  alias Ket.Trace.Edge, as: Header
  alias Ket.Traces.{Read, Store, Workers}

  @max_per_batch 1_000
  @max_frames 50
  @type found :: %{atom() => term()}

  @doc """
  Records the exceptions among `entries` (normalized OTLP entries that are stored already) of `env_id`, off the caller's
  process. `source`: `otlp`, `logpush` or `tail`.
  """
  @spec seen(String.t(), [tuple()], String.t()) :: :ok
  def seen(env_id, entries, source) do
    mode = Application.get_env(:ket, Cloudflare, [])[:exceptions]

    case mode != :off && collect(entries) do
      found when found in [false, []] -> :ok
      found -> now_or_later(env_id, found, source, mode)
    end
  end

  # shortcut: a node that stops loses the occurrences that run or wait, their rows are stored; a queue if that hurts
  defp now_or_later(env_id, found, source, mode) do
    wait = wait_ms()
    {bare, named} = Enum.split_with(found, &(&1.bare? and wait > 0))

    if bare != [],
      do: {:ok, _} = :timer.apply_after(wait, __MODULE__, :record, [env_id, bare, source])

    cond do
      named == [] -> :ok
      mode == :sync -> record(env_id, named, source)
      true -> {:ok, _} = Task.start(fn -> record(env_id, named, source) end)
    end

    :ok
  end

  # no longer than the named one is remembered
  defp wait_ms do
    min(
      Cloudflare.setting(:cloudflare_exception_wait_s),
      Cloudflare.setting(:cloudflare_dedupe_s)
    ) * 1000
  end

  @doc "The exceptions among `entries`, each with the `index` it has within its invocation."
  @spec collect([tuple()]) :: [found()]
  def collect(entries) do
    found = Enum.flat_map(entries, &exceptions/1)

    # an item that only has the invocation id belongs to the one that also has the ray id or the start
    first = for %{keys: [key | others]} <- found, k <- others, into: %{}, do: {k, key}

    found
    |> Enum.group_by(&Map.get(first, hd(&1.keys), hd(&1.keys)))
    |> Enum.flat_map(fn {key, found} ->
      keys = Enum.uniq([key | Enum.flat_map(found, & &1.keys)])

      # an outcome without details says nothing when the exception itself is there
      named = Enum.reject(found, & &1.bare?)

      if(named == [], do: Enum.take(found, 1), else: named)
      |> Enum.sort_by(& &1.ts)
      |> Enum.uniq_by(&{&1.type, &1.message})
      |> Enum.with_index(fn e, i -> Map.merge(e, %{index: i, keys: keys}) end)
    end)
    |> Enum.take(@max_per_batch)
  end

  defp exceptions({:otel_span, c}) do
    a = attrs(c)
    events = for %{"name" => "exception"} = e <- list(c.events), do: e["attributes"] || %{}

    cond do
      events != [] ->
        for e <- events, do: found(c, a, e, false)

      a["cloudflare.outcome"] == "exception" ->
        message = if c.status_message in ["", "exception"], do: nil, else: c.status_message
        [found(c, a, Map.put_new(a, "exception.message", message), a["exception.type"] == nil)]

      true ->
        []
    end
  end

  defp exceptions({:otel_log, %{event_name: "exception"} = c}) do
    a = attrs(c)
    [found(c, a, a, false)]
  end

  # the invocation record of Workers Logs in the OTLP export
  defp exceptions({:otel_log, %{source: "cloudflare"} = c}) do
    a = attrs(c)

    if a["cloudflare.outcome"] == "exception" and
         a["$cloudflare.$metadata.type"] == "cf-worker-event" do
      e = Map.put_new(a, "exception.message", a["$cloudflare.$metadata.error"])
      [found(c, a, e, a["exception.type"] == nil)]
    else
      []
    end
  end

  defp exceptions(_entry), do: []

  defp found(c, a, e, bare?) do
    script = str(a["cloudflare.script_name"]) || str(a["faas.name"]) || c.service_name

    %{
      keys: for(id <- invocation(a, c), do: {script, id}),
      bare?: bare?,
      ts: c.ts,
      script: script,
      version: str(a["cloudflare.script_version.id"]),
      ray: ray(a["cloudflare.ray_id"]),
      trace_id: str(c.trace_id),
      span_id: str(c.span_id),
      type: str(e["exception.type"]) || "Error",
      message: str(e["exception.message"]) || "The Worker threw an exception.",
      stack: str(e["exception.stacktrace"]),
      method: str(a["http.request.method"]),
      url: str(a["url.full"])
    }
  end

  # What names the invocation, first what every path has; without anything the moment does.
  # shortcut: runs of one worker that start in the same ms without a ray id are one; use more of the event if it matters
  defp invocation(a, c) do
    ids = [ray(a["cloudflare.ray_id"]) || run(a, c), str(a["faas.invocation_id"])]

    case Enum.reject(ids, &is_nil/1) do
      [] -> [str(c.trace_id) || c.ts]
      ids -> ids
    end
  end

  # a cron run by its minute, any other by its start
  defp run(a, c) do
    scheduled = Mapper.time_ns(a["cloudflare.scheduled_time"])
    started = Mapper.time_ns(a["cloudflare.event_time"])

    cond do
      scheduled -> {:cron, str(a["faas.cron"]), round(scheduled / 60_000_000_000)}
      started -> {:at, div(started, 1_000_000)}
      match?(%{parent_span_id: ""}, c) -> {:at, c.ts}
      true -> nil
    end
  end

  defp ray(id) do
    case Header.ray(id) do
      {ray, _colo} -> ray
      nil -> nil
    end
  end

  # --- recording ----------------------------------------------------------------------------------------------------

  @doc "Stores what is new among `found` and fires the hook for it: how many were new."
  @spec record(String.t(), [found()], String.t()) :: non_neg_integer()
  def record(env_id, found, source) do
    Enum.count(found, fn e ->
      digests = Enum.map(e.keys, &digest(env_id, &1, e.index))
      new? = not seen_before?(env_id, digests)
      if new?, do: new(env_id, digests, e, source)
      new?
    end)
  end

  defp new(env_id, [digest | _] = digests, e, source) do
    # marked apart: a crash that was refused is tried again on the next path, its hook is not
    hooks = Enum.map(digests, &("hook:" <> &1))
    fire? = not seen_before?(env_id, hooks)
    if fire?, do: remember(env_id, hooks)

    stored? =
      not Cloudflare.setting(:cloudflare_crashes) or crash(env_id, digest, e, source) == :ok

    if stored?, do: remember(env_id, digests)
    if fire?, do: fire(env_id, digest, e, source)
  end

  defp seen_before?(env_id, digests), do: Enum.any?(digests, &Dedupe.seen?(env_id, &1))
  defp remember(env_id, digests), do: Enum.each(digests, &Dedupe.remember(env_id, &1))

  defp fire(env_id, digest, e, source) do
    id = Base.encode16(digest, case: :lower)
    Hooks.fire(env_id, "cloudflare.workerException", id, fn -> ctx(env_id, e, source) end)
  end

  defp digest(env_id, key, index) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary({env_id, key, index}, [:deterministic]))
    |> binary_part(0, 16)
  end

  defp crash(env_id, digest, e, source) do
    case crashes().server_event(env_id, event(digest, e, source), "cloudflare") do
      {:ok, _} ->
        :ok

      # its log or span is stored; the crash rate of the env or a full WAL keeps the occurrence out
      {:error, error} ->
        Logger.warning("Cloudflare exception not stored: #{error.message}")
        :error
    end
  end

  # Ket.Crashes reaches Ket.Cloudflare through Ket.AlertRules, so the boundary cannot name it
  defp crashes, do: Module.concat(["Ket", "Crashes", "Ingest"])

  defp event(digest, e, source) do
    frames = frames(e.stack)

    %{
      "event_id" => Base.encode16(digest, case: :lower),
      "timestamp" => e.ts / 1000,
      "platform" => "cloudflare-worker",
      "level" => "error",
      "handled" => false,
      "release" => e.version,
      "fingerprint" => ["cloudflare-worker", e.script, e.type, top(frames)],
      "exception" => %{
        "values" => [
          %{
            "type" => e.type,
            "value" => e.message,
            "mechanism" => %{"type" => "cloudflare", "handled" => false},
            "stacktrace" => if(frames != [], do: %{"frames" => frames})
          }
        ]
      },
      "transaction" => e.script,
      "contexts" => %{"trace" => %{"trace_id" => e.trace_id, "span_id" => e.span_id}},
      "request" => if(e.url, do: %{"url" => e.url, "method" => e.method}),
      "tags" =>
        for(
          {k, v} <- [
            {"cloudflare.script_name", e.script},
            {"cloudflare.ray_id", e.ray},
            {"cloudflare.source", source},
            {"trace_id", e.trace_id}
          ],
          v != nil,
          into: %{},
          do: {k, v}
        )
    }
  end

  @frame ~r/^\s*at (?:async )?(?:(.+?) \()?(.+?)(?::(\d+))?(?::(\d+))?\)?$/

  @doc false
  # a V8 stack as crash frames, the throwing one last
  def frames(nil), do: []

  def frames(stack) do
    stack
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      case Regex.run(@frame, String.trim_trailing(line)) do
        [_, fun, file | at] ->
          [line_no, col] = Enum.map([Enum.at(at, 0), Enum.at(at, 1)], &number/1)

          [
            %{
              "function" => if(fun == "", do: "<anonymous>", else: fun),
              "filename" => file,
              "lineno" => line_no,
              "colno" => col,
              "in_app" => not String.starts_with?(file, ["node:", "cloudflare:", "native"])
            }
          ]

        nil ->
          []
      end
    end)
    |> Enum.take(@max_frames)
    |> Enum.reverse()
  end

  defp number(s) when s in [nil, ""], do: nil
  defp number(s), do: String.to_integer(s)

  # the level, type and message, its numbers and ids taken out
  defp top([]), do: "{{ default }}"

  defp top(frames) do
    f = List.last(frames)
    "#{f["function"]} #{f["filename"]}"
  end

  # --- the hook -----------------------------------------------------------------------------------------------------

  defp ctx(env_id, e, source) do
    %{
      "worker" => e.script,
      "version" => e.version,
      "rayId" => e.ray,
      "exception" => %{"name" => e.type, "message" => e.message, "stack" => e.stack},
      "requestId" => request_id(env_id, e),
      "traceId" => e.trace_id,
      "spanId" => e.span_id,
      "source" => source,
      "at" => e.ts
    }
  end

  # the kept trace of the ray id, of this env or of a request that named none
  defp request_id(_env_id, %{ray: nil}), do: nil

  defp request_id(env_id, e) do
    window = Workers.window_ms()
    opts = Keyword.get(Application.get_env(:ket, Ket.Cloudflare.Logpush, []), :read, [])

    filters = %{
      edge_request_id: e.ray,
      from: DateTime.from_unix!(e.ts - window, :millisecond),
      to: DateTime.from_unix!(e.ts + window, :millisecond),
      limit: 1
    }

    Enum.find_value([env_id, Store.instance_env()], fn env ->
      case Read.list(env, filters, opts) do
        {:ok, %{requests: [r | _]}} -> r.request_id
        _ -> nil
      end
    end)
  end

  defp attrs(%{attrs: json}) do
    case Jason.decode(json) do
      {:ok, %{} = a} -> a
      _ -> %{}
    end
  end

  defp list(json) do
    case Jason.decode(json) do
      {:ok, l} when is_list(l) -> l
      _ -> []
    end
  end

  defp str(s) when is_binary(s) and s != "", do: s
  defp str(_), do: nil
end
