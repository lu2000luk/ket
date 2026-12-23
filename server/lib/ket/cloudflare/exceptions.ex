defmodule Ket.Cloudflare.Exceptions do
  @moduledoc """
  Uncaught exceptions of workers as crash occurrences (28 §19 idea 2, #587), from every path that delivers them:

    * **spans** of the OTLP export: their `exception` events, else a span whose `cloudflare.outcome` is `exception`;
    * its **logs**: `exception` records, else the invocation record with that outcome;
    * **Logpush** `workers_trace_events` and the **Tail Worker**: one `exception` record per entry of `Exceptions[]`.

  One exception seen on two paths is one occurrence: it is known by the worker, its ray id (the invocation or trace id
  when there is none) and its place among the invocation's different exceptions, and the occurrence's `event_id` is made
  from those. `Ket.Cloudflare.Dedupe` remembers it for `KET_CLOUDFLARE_DEDUPE_S`, over all nodes with Valkey.
  shortcut: the first path wins, also when a later one has the stack; keep the first for some seconds and merge once
  that matters.

  The occurrence has platform `cloudflare-worker`, the version id as release and a fingerprint of worker, type and top
  frame (the minified file's line and column change with every deploy). It passes the crash pipeline as an SDK's does:
  PII rules, the env's crash rate, the storm guard, alerts and hooks. `cloudflare.workerException` fires once for each.
  `KET_CLOUDFLARE_CRASHES=false` keeps the hook and stores no crashes.
  """
  require Logger

  alias Ket.Cloudflare
  alias Ket.Cloudflare.{Dedupe, Hooks}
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
      found when mode == :sync -> record(env_id, found, source)
      found -> later(env_id, found, source)
    end
  end

  # shortcut: a node that stops right now loses these occurrences, their log rows are stored; a queue if that hurts
  defp later(env_id, found, source) do
    {:ok, _} = Task.start(fn -> record(env_id, found, source) end)
    :ok
  end

  @doc "The exceptions among `entries`, each with the `index` it has within its invocation."
  @spec collect([tuple()]) :: [found()]
  def collect(entries) do
    entries
    |> Enum.flat_map(&exceptions/1)
    |> Enum.group_by(& &1.key)
    |> Enum.flat_map(fn {_key, found} ->
      # an outcome without details says nothing when the exception itself is there
      named = Enum.reject(found, & &1.bare?)

      if(named == [], do: Enum.take(found, 1), else: named)
      |> Enum.sort_by(& &1.ts)
      |> Enum.uniq_by(&{&1.type, &1.message})
      |> Enum.with_index(fn e, i -> Map.put(e, :index, i) end)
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
      key: {script, invocation(a, c)},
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

  # without anything that names the invocation, the moment does
  defp invocation(a, c),
    do: ray(a["cloudflare.ray_id"]) || str(a["faas.invocation_id"]) || str(c.trace_id) || c.ts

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
      digest = digest(env_id, e)
      new? = not Dedupe.seen?(env_id, digest)
      if new?, do: new(env_id, digest, e, source)
      new?
    end)
  end

  defp new(env_id, digest, e, source) do
    Dedupe.remember(env_id, digest)
    if Cloudflare.setting(:cloudflare_crashes), do: crash(env_id, digest, e, source)
    fire(env_id, digest, e, source)
  end

  defp fire(env_id, digest, e, source) do
    id = Base.encode16(digest, case: :lower)
    Hooks.fire(env_id, "cloudflare.workerException", id, fn -> ctx(env_id, e, source) end)
  end

  defp digest(env_id, e) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary({env_id, e.key, e.index}, [:deterministic]))
    |> binary_part(0, 16)
  end

  defp crash(env_id, digest, e, source) do
    case crashes().server_event(env_id, event(digest, e, source), "cloudflare") do
      {:ok, _} -> :ok
      # its log or span is stored; the crash rate of the env or a full WAL keeps the occurrence out
      {:error, error} -> Logger.warning("Cloudflare exception not stored: #{error.message}")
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

  defp top([]), do: ""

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
