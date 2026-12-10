defmodule Ket.Trace do
  @moduledoc """
  The request recorder (13 §13): spans of one public request, kept in the request process's own dictionary and
  handed to the tail decision (`Ket.Traces`) at the end. Not the OpenTelemetry SDK (13 §13.1): nothing is shared,
  nothing is sampled at the head, and the whole trace is dropped for free when the decision says so.

  `start/1` (in `KetWeb.PathDispatch`) opens the root span; `span/3`, `start_span/3` + `end_span/2`, `event/2`,
  `set/1`, `cached/0`, `error/1`, `phase/1` and `aggregate/5` record into the current span (the innermost open
  one); `var/2` and `vars/1` set the decision variables (13 §16.2); `finish/0` closes everything, collects the
  spans of other processes and returns the finished trace (the dictionary is cleared: Bandit reuses the process for
  keep-alive requests). Without a trace in the process (no request, `KET_TRACES=off`, recording stopped by the
  env's settings) every call is one dictionary read and, for `span/3`, the function call.

  Other processes: `ctx/0` gives a handle a Task or a call that does its own work passes to `child/2`; the child's
  spans come back as one `{:ket_spans, ref, spans}` message that `finish/0` waits for at most 5 ms (later ones
  are dropped and counted in `late`). Spans returned in a reply are added with `merge/1`.

  Caps (13 §13.3): `max_spans` spans (default 512) and 64 KiB per trace; past either, a span merges into one
  aggregate per `(parent, name)` (`ket.aggregate.count`, `.total_ns`, `.max_ns`; at most 64 such, then dropped and
  counted). Per span at most 32 attributes (values cut at 1 KiB) and 16 events; anything cut sets
  `ket.truncated`.

  A span is a map: `id` and `parent` (8 bytes), `name`, `kind` (`:server | :internal | :client | :producer`),
  `start` and `end` (ns since the root's start), `status` (`:ok | :error`), `message`, `attrs` (string keys),
  `events` (`%{name, at, attrs}`, oldest first).
  """
  use Boundary, deps: [Ket.Cluster], exports: [Edge, Links]

  alias Ket.Cluster.NodeInfo
  alias Ket.Trace.Links

  @key :ket_trace
  @max_attrs 32
  @max_events 16
  @max_value 1024
  @max_bytes 65_536
  @max_aggs 64
  @late_ms 5
  @span_bytes 96

  @type span :: %{
          id: <<_::64>>,
          parent: <<_::64>> | nil,
          name: String.t(),
          kind: :server | :internal | :client | :producer,
          start: non_neg_integer(),
          end: non_neg_integer() | nil,
          status: :ok | :error,
          message: String.t() | nil,
          attrs: map(),
          events: [map()]
        }

  @type ctx :: {pid(), reference(), <<_::64>>, integer()}

  @doc """
  Opens the trace of this process. `meta`: `trace_id` (16 bytes, required), `root_span_id` (default random),
  `parent_span_id`, `tracestate`, `request_id`, `name` of the root, `max_spans` (64–2048, default 512), `vars`
  (initial decision variables), `on_env` (a `fun(env_id, vars) -> :record | {:record, max_spans} |
  {:partial, reason} | :off` called once by `env/1`, so the env's settings can stop recording early, 13 §16.5).
  """
  @spec start(map() | keyword()) :: map()
  def start(meta) do
    meta = Map.new(meta)
    now = System.monotonic_time(:nanosecond)
    root_id = meta[:root_span_id] || :crypto.strong_rand_bytes(8)

    root = %{
      id: root_id,
      parent: meta[:parent_span_id],
      name: meta[:name] || "request",
      kind: :server,
      start: 0,
      end: nil,
      status: :ok,
      message: nil,
      attrs: %{},
      events: []
    }

    t = %{
      ref: make_ref(),
      trace_id: Map.fetch!(meta, :trace_id),
      root_id: root_id,
      parent_span_id: meta[:parent_span_id],
      tracestate: meta[:tracestate],
      request_id: meta[:request_id],
      t0: now,
      wall0: System.os_time(:nanosecond),
      recording: :full,
      max_spans: clamp_spans(meta[:max_spans]),
      stack: [root_id],
      open: %{root_id => root},
      spans: [],
      count: 1,
      bytes: @span_bytes,
      aggs: %{},
      vars: Map.new(meta[:vars] || %{}),
      phase: :pre_response,
      first_byte: nil,
      response_end: nil,
      dropped: 0,
      late: 0,
      pending: 0,
      truncated: false,
      env: nil,
      head: nil,
      capture: %{},
      on_env: meta[:on_env]
    }

    Process.put(@key, t)
    Map.take(t, [:trace_id, :root_id, :ref])
  end

  @doc "True while this process records a trace."
  @spec active?() :: boolean()
  def active?, do: match?(%{recording: :full}, Process.get(@key))

  @doc "The request id (`req_…`) of the trace in this process, or nil."
  @spec request_id() :: String.t() | nil
  def request_id do
    case Process.get(@key) do
      %{request_id: id} -> id
      _ -> nil
    end
  end

  @doc "Times `fun` as a child span of the current one (re-raises after marking the span an error)."
  @spec span(String.t(), keyword() | map(), (-> result)) :: result when result: term()
  def span(name, attrs \\ [], fun) do
    case start_span(name, attrs) do
      nil ->
        fun.()

      id ->
        try do
          result = fun.()
          end_span(id)
          result
        catch
          kind, reason ->
            end_span(id, error: Exception.format_banner(kind, reason))
            :erlang.raise(kind, reason, __STACKTRACE__)
        end
    end
  end

  @doc """
  Opens a child span of the current one and makes it current; returns its handle for `end_span/2` (nil when not
  recording). Over a cap the handle stands for an aggregate (no span is opened).
  """
  @spec start_span(String.t(), keyword() | map(), atom()) :: term()
  def start_span(name, attrs \\ [], kind \\ :internal) do
    case Process.get(@key) do
      %{recording: :full} = t ->
        {handle, t} = open(t, name, attrs, kind)
        Process.put(@key, t)
        handle

      _ ->
        nil
    end
  end

  @doc "Closes the span `handle` (from `start_span/3`); `attrs` are added, `error: message` marks it failed."
  @spec end_span(term(), keyword() | map()) :: :ok
  def end_span(handle, attrs \\ [])
  def end_span(nil, _attrs), do: :ok

  def end_span(handle, attrs) do
    case Process.get(@key) do
      %{recording: :full} = t -> Process.put(@key, close(t, handle, attrs, now(t)))
      _ -> :ok
    end

    :ok
  end

  @doc "Adds an event (a point in time with attributes, e.g. a log line) to the current span."
  @spec event(String.t(), keyword() | map()) :: :ok
  def event(name, attrs \\ []) do
    update(fn t ->
      at = now(t)
      current(t, fn s, t -> add_event(s, t, %{name: name, at: at, attrs: clean(attrs)}) end)
    end)
  end

  @doc "Sets attributes on the current span."
  @spec set(keyword() | map()) :: :ok
  def set(attrs), do: update(fn t -> current(t, &put_attrs(&1, &2, attrs)) end)

  @doc "Marks the current span's result as coming from a cache (`ket.cached`)."
  @spec cached() :: :ok
  def cached, do: set(%{"ket.cached" => true})

  @doc "Marks the current span failed with `message` (counts in `trace.error_count`)."
  @spec error(String.t()) :: :ok
  def error(message) do
    update_any(fn t ->
      current(t, fn s, t ->
        {%{s | status: :error, message: cut(to_string(message))}, t}
      end)
    end)
  end

  @doc """
  `phase(:post_response)` once the client has its last byte: a `response.end` event on the root, and spans opened
  later carry `ket.phase = post_response`.
  """
  @spec phase(:post_response) :: :ok
  def phase(:post_response) do
    update_any(fn
      %{phase: :post_response} = t ->
        t

      t ->
        at = now(t)
        t = %{t | phase: :post_response, response_end: at}
        root_event(t, "response.end", at)
    end)
  end

  @doc "Notes the first byte sent to the client (TTFB, a `first_byte` event on the root); later calls are ignored."
  @spec first_byte() :: :ok
  def first_byte do
    update_any(fn
      %{first_byte: nil} = t ->
        at = now(t)
        root_event(%{t | first_byte: at}, "first_byte", at)

      t ->
        t
    end)
  end

  @doc """
  Adds `n` occurrences of a hot loop (`total_ns` in all, the longest `max_ns`) to the aggregate span `name` under
  the current span (13 §15.3): one span however many chunks, events or flags.
  """
  @spec aggregate(
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          keyword() | map()
        ) ::
          :ok
  def aggregate(name, n, total_ns, max_ns, attrs \\ []) do
    update(fn t ->
      at = now(t)
      add_agg(t, {parent(t), name}, n, total_ns, max_ns, at, attrs)
    end)
  end

  @doc """
  Times `fun` as `n` more occurrences of the aggregate span `name` under the current span (13 §15.3): a batch of
  events, flags or rows is one aggregate however large.
  """
  @spec aggregate_time(String.t(), non_neg_integer(), keyword() | map(), (-> result)) :: result
        when result: term()
  def aggregate_time(name, n, attrs \\ [], fun) do
    if active?() do
      t0 = System.monotonic_time(:nanosecond)
      result = fun.()
      d = System.monotonic_time(:nanosecond) - t0
      aggregate(name, n, d, d, attrs)
      result
    else
      fun.()
    end
  end

  @doc """
  Links the current span to the subsystem record its work produced or used (13 §15.5): `ket.link.kind`,
  `ket.link.id` and, with `parent:`, `ket.link.parent`. `kind` must be in `Ket.Trace.Links` (an unknown kind
  raises, so a new link without its registry entry fails its tests).
  """
  @spec link(String.t(), String.t(), keyword()) :: :ok
  def link(kind, id, opts \\ []) do
    Links.check!(kind)

    attrs = %{"ket.link.kind" => kind, "ket.link.id" => to_string(id)}
    attrs = if p = opts[:parent], do: Map.put(attrs, "ket.link.parent", to_string(p)), else: attrs
    set(attrs)
  end

  @doc """
  Links the current (aggregate) span to several records of one kind: `ket.link.ids` (at most 16 `kind:id`
  strings), then `ket.link.more` = how many were left out (13 §15.5).
  """
  @spec link_ids(String.t(), [String.t()]) :: :ok
  def link_ids(_kind, []), do: :ok

  def link_ids(kind, ids) do
    Links.check!(kind)
    {shown, rest} = ids |> Enum.map(&to_string/1) |> Enum.uniq() |> Enum.split(16)
    attrs = %{"ket.link.kind" => kind, "ket.link.ids" => Enum.map(shown, &(kind <> ":" <> &1))}
    set(if rest == [], do: attrs, else: Map.put(attrs, "ket.link.more", length(rest)))
  end

  # the trace header's links (13 §17.1 `request_traces.links`): every linked record once, at most 32
  defp links(spans) do
    spans
    |> Enum.flat_map(fn
      %{attrs: %{"ket.link.kind" => k, "ket.link.id" => id}} -> [k <> ":" <> id]
      %{attrs: %{"ket.link.ids" => ids}} when is_list(ids) -> ids
      _ -> []
    end)
    |> Enum.uniq()
    |> Enum.take(32)
  end

  @doc """
  Adds a span that already ended: `start_ns` and `end_ns` are offsets from the root's start (`offset/0`). For work
  timed elsewhere: an app-DB query from its telemetry, the shim's bridge and script spans (03 §14.2). Opts: `kind`,
  `parent` (default the current span), `events`; an `error` attribute marks it failed. Returns its id (nil when not
  recording).
  """
  @spec record(String.t(), integer(), integer(), keyword() | map(), keyword()) :: binary() | nil
  def record(name, start_ns, end_ns, attrs \\ %{}, opts \\ []) do
    case Process.get(@key) do
      %{recording: :full} = t ->
        {error, attrs} = attrs |> clean() |> Map.pop("error")
        start_ns = max(start_ns, 0)

        s = %{
          id: :crypto.strong_rand_bytes(8),
          parent: opts[:parent] || parent(t),
          name: name,
          kind: opts[:kind] || :internal,
          start: start_ns,
          end: max(end_ns, start_ns),
          status: if(error, do: :error, else: :ok),
          message: error && cut(to_string(error)),
          attrs: %{},
          events:
            opts |> Keyword.get(:events, []) |> Enum.take(@max_events) |> Enum.map(&clean_event/1)
        }

        {s, t} = put_attrs(s, t, phase_attr(attrs, t))
        t = %{t | bytes: t.bytes + Enum.reduce(s.events, 0, &(&2 + event_bytes(&1)))}
        Process.put(@key, add_finished(s, t))
        s.id

      _ ->
        nil
    end
  end

  @doc "Nanoseconds since the root's start while this process records (for `record/5`), else nil."
  @spec offset() :: non_neg_integer() | nil
  def offset do
    case Process.get(@key) do
      %{recording: :full} = t -> now(t)
      _ -> nil
    end
  end

  @doc """
  The W3C `traceparent` for an outbound call made now (13 §12.2): the request's trace id and the current span,
  flag `01` while recorded; nil without a trace in this process.
  """
  @spec traceparent() :: String.t() | nil
  def traceparent do
    case Process.get(@key) do
      %{recording: r, trace_id: <<_::128>> = tid} = t when r in [:full, :partial] ->
        span = if r == :full, do: parent(t), else: t.root_id
        flags = if r == :full, do: "01", else: "00"

        "00-" <>
          Base.encode16(tid, case: :lower) <>
          "-" <> Base.encode16(span, case: :lower) <> "-" <> flags

      _ ->
        nil
    end
  end

  @doc """
  The env's span detail switches (13 §16.1 `capture`: `db_statements`, `script_logs`), set by the head decision;
  `capture?/1` reads one (on unless switched off).
  """
  @spec capture(map()) :: :ok
  def capture(c) when is_map(c),
    do: update_any(&Map.put(&1, :capture, Map.new(c, fn {k, v} -> {to_string(k), v} end)))

  @spec capture?(String.t()) :: boolean()
  def capture?(name) do
    case Process.get(@key) do
      %{capture: c} -> Map.get(c, name) != false
      _ -> true
    end
  end

  @doc """
  The app-DB query handler (Ecto telemetry, attached by `Ket.Traces`): a `db.query` client span per query run in a
  recording request process, with the statement template (bound values are parameters, never in the text) when
  `capture.db_statements` is on (13 §15.2, §20.1).
  """
  @spec handle_query(list(), map(), map(), term()) :: :ok
  def handle_query(_event, measurements, metadata, _config) do
    query_span(measurements, metadata)
  rescue
    # :telemetry detaches a handler that raises: one odd metadata shape must not end db.query spans on the node
    _ -> :ok
  end

  defp query_span(measurements, metadata) do
    case Process.get(@key) do
      %{recording: :full} = t ->
        total = System.convert_time_unit(measurements[:total_time] || 0, :native, :nanosecond)
        at = now(t)

        attrs =
          %{
            "db.system.name" => db_system(metadata[:repo]),
            "db.collection.name" => metadata[:source]
          }
          |> Map.reject(fn {_, v} -> is_nil(v) end)

        attrs =
          if capture?("db_statements") and is_binary(metadata[:query]),
            do: Map.put(attrs, "db.query.text", metadata[:query]),
            else: attrs

        record("db.query", at - total, at, attrs, kind: :client)
        :ok

      _ ->
        :ok
    end
  end

  defp db_system(repo) when is_atom(repo) and repo != nil do
    if repo |> Atom.to_string() |> String.ends_with?(".PG"), do: "postgresql", else: "sqlite"
  end

  defp db_system(_), do: nil

  @doc """
  Notes that the cache `name` answered (13 §16.2 `cache.hits`: `flags_snapshot`, `kex`, `vault`, `bundle`,
  `ai_response`, `shard_profile`); the current span is marked `ket.cached`.
  """
  @spec cache_hit(String.t()) :: :ok
  def cache_hit(name) do
    case Process.get(@key) do
      %{vars: vars} = t ->
        hits = Map.get(vars, "cache.hits", [])
        hits = if name in hits, do: hits, else: hits ++ [name]
        Process.put(@key, %{t | vars: Map.put(vars, "cache.hits", hits)})
        cached()

      _ ->
        :ok
    end
  end

  @doc "Updates decision variable `name` with `fun` (`default` when unset), like `Map.update/4`."
  @spec var_update(String.t(), term(), (term() -> term())) :: :ok
  def var_update(name, default, fun) do
    case Process.get(@key) do
      %{vars: vars} = t ->
        Process.put(@key, %{t | vars: Map.update(vars, name, default, fun)})
        :ok

      _ ->
        :ok
    end
  end

  @doc ~s|Sets one decision variable (13 §16.2), e.g. `var("request.route", "/f/v1/evaluate")`.|
  @spec var(String.t(), term()) :: :ok
  def var(name, value), do: vars(%{name => value})

  @doc "Sets decision variables (string keys); `put_new: true` keeps values already set."
  @spec vars(map(), keyword()) :: :ok
  def vars(vars, opts \\ []) do
    case Process.get(@key) do
      %{vars: old} = t ->
        new = if opts[:put_new], do: Map.merge(vars, old), else: Map.merge(old, vars)
        Process.put(@key, %{t | vars: new})
        :ok

      _ ->
        :ok
    end
  end

  @doc """
  The variables of who is calling, from a `Ket.Actor` (or a map with its fields), kept when already set: the first
  authentication of a request wins. `op` is the Op name of an API or MCP call.
  """
  @spec actor(map(), String.t() | nil) :: :ok
  def actor(actor, op \\ nil) do
    if Process.get(@key) do
      env =
        case Map.get(actor, :env_ids) do
          [env_id] -> env_id
          _ -> nil
        end

      vars(
        %{
          "auth.kind" => auth_kind(actor),
          "auth.key_id" => Map.get(actor, :key_id) || "",
          "auth.member_id" => member_id(actor)
        }
        # authentication comes before the Op is known: only a named Op claims request.op
        |> then(&if(op, do: Map.put(&1, "request.op", op), else: &1)),
        put_new: true
      )

      if env, do: env(env)
    end

    :ok
  end

  defp auth_kind(%{key_kind: k}) when is_atom(k) and k != nil, do: auth_name(k)
  defp auth_kind(%{kind: :member}), do: "session"
  defp auth_kind(%{kind: k}) when is_atom(k) and k != nil, do: Atom.to_string(k)
  defp auth_kind(_), do: "none"

  defp auth_name(k) when k in [:pk, :sk, :vk, :pat, :sat], do: Atom.to_string(k)
  defp auth_name(_), do: "oauth"

  defp member_id(%{kind: :member, id: id}) when is_binary(id), do: id
  defp member_id(%{on_behalf_of: id}) when is_binary(id), do: id
  defp member_id(_), do: ""

  @doc """
  The request's environment (the first one named wins): sets `env.id` and lets the trace's `on_env` callback
  apply that env's head settings once (13 §16.5): keep recording (optionally with the env's `max_spans`), keep only
  the root (`:partial`, for `record_ratio`), or stop (`:off`, recording disabled or the type pre-filter).
  """
  @spec env(String.t()) :: :ok
  def env(env_id) when is_binary(env_id) do
    case Process.get(@key) do
      %{env: nil} = t ->
        t = %{t | env: env_id, vars: Map.put(t.vars, "env.id", env_id)}
        Process.put(@key, t)
        # the callback may set variables itself: apply its answer to the trace as it is afterwards
        apply_head(t.on_env && t.on_env.(env_id, t.vars))

      _ ->
        :ok
    end
  end

  def env(_), do: :ok

  @doc "The env the request named, or nil."
  @spec env_id() :: String.t() | nil
  def env_id do
    case Process.get(@key) do
      %{env: env} -> env
      _ -> nil
    end
  end

  @doc false
  # the head decision of `env/1`
  def apply_head(decision) do
    t = Process.get(@key)

    t =
      case decision do
        {:record, max} -> %{t | max_spans: clamp_spans(max)}
        {:partial, reason} -> %{drop_spans(t, :partial) | head: reason}
        :off -> %{drop_spans(t, :off) | head: :disabled}
        _ -> t
      end

    Process.put(@key, t)
    :ok
  end

  defp drop_spans(t, mode) do
    root = Map.fetch!(t.open, t.root_id)

    %{
      t
      | recording: mode,
        open: %{t.root_id => root},
        stack: [t.root_id],
        spans: [],
        aggs: %{},
        count: 1
    }
  end

  @doc "The recording mode: `:full`, `:partial` (root only, 13 §16.5), `:off`, or nil without a trace."
  @spec recording() :: :full | :partial | :off | nil
  def recording do
    case Process.get(@key) do
      %{recording: r} -> r
      _ -> nil
    end
  end

  @doc """
  A handle for `child/2` in another process (nil when not recording). `wait: false` for work that is done before
  this request ends (a bridge call answered within the invocation): `finish/0` takes its spans when they are there
  but does not wait for them.
  """
  @spec ctx(keyword()) :: ctx() | nil
  def ctx(opts \\ []) do
    case Process.get(@key) do
      %{recording: :full} = t ->
        if opts[:wait] != false, do: Process.put(@key, %{t | pending: t.pending + 1})
        {self(), t.ref, parent(t), t.t0}

      _ ->
        nil
    end
  end

  @doc """
  Runs `fun` in this (other) process with its spans recorded under the `ctx` span, and sends them to the request
  process (`{:ket_spans, ref, spans}`). `ctx` nil runs `fun` as it is.
  """
  @spec child(ctx() | nil, (-> result)) :: result when result: term()
  def child(nil, fun), do: fun.()

  def child({owner, ref, parent, t0}, fun) do
    prev = Process.get(@key)

    Process.put(@key, %{
      ref: ref,
      t0: t0,
      root_id: parent,
      recording: :full,
      max_spans: 2048,
      stack: [parent],
      open: %{},
      spans: [],
      count: 0,
      bytes: 0,
      aggs: %{},
      vars: %{},
      phase: :pre_response,
      dropped: 0,
      truncated: false,
      child: true
    })

    try do
      fun.()
    after
      t = Process.get(@key)
      if prev, do: Process.put(@key, prev), else: Process.delete(@key)
      send(owner, {:ket_spans, ref, on_node(owner, finished_spans(t, now(t)))})
    end
  end

  @doc false
  # a child on another node (a shard owner call, 13 §13.2): its spans name that node and its replica and region
  # (`Ket.Cluster.NodeInfo`, 27 §15), so the waterfall labels them; attributes the span set itself win
  def on_node(owner, spans) when node(owner) == node(), do: spans

  def on_node(_owner, spans) do
    info = NodeInfo.all()[node()] || %{}

    attrs =
      for {k, v} <- [
            {"ket.node", to_string(node())},
            {"ket.replica_id", info[:replica_id]},
            {"ket.replica_region", info[:region]}
          ],
          v != nil,
          into: %{},
          do: {k, v}

    Enum.map(spans, fn
      %{attrs: a} = s when is_map(a) -> %{s | attrs: Map.merge(attrs, a)}
      s -> s
    end)
  end

  @doc "Adds spans another process recorded (a reply's spans) to this trace, under the caps."
  @spec merge([span()]) :: :ok
  def merge(spans) when is_list(spans) do
    update(fn t -> Enum.reduce(spans, t, &add_finished/2) end)
  end

  @doc """
  Ends the trace of this process: waits up to 5 ms for the spans of `child/2` processes still running, closes the
  open spans and the root, and clears the process dictionary. Returns the finished trace or nil:
  `trace_id`, `root_span_id`, `parent_span_id`, `tracestate`, `request_id`, `start_unix_ns`, `duration_ns`,
  `ttfb_ns` and `response_end_ns` (nil when not noted), `recording` and `head` (the reason a head decision
  stopped it), `env_id`, `spans` (root first), `vars`, `links` (≤ 32 `kind:id` strings of the spans' `ket.link.*`,
  13 §15.5), `span_count`, `error_count`, `dropped`, `late`, `truncated`.
  """
  @spec finish() :: map() | nil
  def finish do
    case Process.delete(@key) do
      %{child: true} = t ->
        Process.put(@key, t)
        nil

      %{} = t ->
        do_finish(t)

      nil ->
        nil
    end
  end

  defp do_finish(t) do
    t = collect(t, System.monotonic_time(:millisecond) + @late_ms)
    at = now(t)
    spans = finished_spans(t, at)
    errors = Enum.count(spans, &(&1.status == :error))

    %{
      trace_id: t.trace_id,
      root_span_id: t.root_id,
      parent_span_id: t.parent_span_id,
      tracestate: t.tracestate,
      request_id: t.request_id,
      start_unix_ns: t.wall0,
      duration_ns: at,
      ttfb_ns: t.first_byte,
      response_end_ns: t.response_end,
      recording: t.recording,
      head: t.head,
      spans: spans,
      vars: t.vars,
      env_id: t.env,
      links: links(spans),
      span_count: length(spans),
      error_count: errors,
      dropped: t.dropped,
      late: t.late,
      truncated: t.truncated
    }
  end

  # the spans of child processes: those already here, then wait (bounded) only for the ones still announced
  defp collect(t, deadline) do
    receive do
      {:ket_spans, ref, spans} when ref == t.ref ->
        t = Enum.reduce(spans, %{t | pending: max(t.pending - 1, 0)}, &add_finished/2)
        collect(t, deadline)

      # a previous request's late spans (Bandit reuses the process): dropped
      {:ket_spans, _old, _} ->
        collect(t, deadline)
    after
      wait(t, deadline) ->
        late = if t.pending > 0, do: t.pending, else: 0
        %{t | late: t.late + late}
    end
  end

  defp wait(%{pending: 0}, _), do: 0
  defp wait(_, deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # every span closed at `at` (the open ones too), root first, aggregates last
  defp finished_spans(t, at) do
    open =
      for {_id, s} <- t.open do
        s = %{s | end: at, events: Enum.reverse(s.events)}
        if s.id == t[:root_id] and not Map.get(t, :child, false), do: root_attrs(s, t), else: s
      end

    {roots, rest} = Enum.split_with(open, &(&1.id == t[:root_id]))
    aggs = for {_, a} <- t.aggs, do: a
    roots ++ Enum.reverse(t.spans) ++ Enum.sort_by(rest, & &1.start) ++ aggs
  end

  defp root_attrs(s, t) do
    extra =
      if t.truncated or t.dropped > 0,
        do: %{"ket.truncated" => true, "ket.dropped_spans" => t.dropped},
        else: %{}

    %{s | attrs: Map.merge(s.attrs, extra)}
  end

  ## internals

  defp now(%{t0: t0}), do: System.monotonic_time(:nanosecond) - t0

  defp update(fun) do
    case Process.get(@key) do
      %{recording: :full} = t -> Process.put(@key, fun.(t))
      _ -> :ok
    end

    :ok
  end

  # also for a root-only trace: what the decision reads (TTFB, response end, errors) is still noted
  defp update_any(fun) do
    case Process.get(@key) do
      %{recording: r} = t when r in [:full, :partial] -> Process.put(@key, fun.(t))
      _ -> :ok
    end

    :ok
  end

  defp clamp_spans(nil), do: 512
  defp clamp_spans(n) when is_integer(n), do: n |> max(64) |> min(2048)

  # the current span: the innermost open one (in a child process before its first span: none, so the change is lost)
  defp current(t, fun) do
    id = hd(t.stack)

    case t.open do
      %{^id => s} ->
        {s, t} = fun.(s, t)
        %{t | open: Map.put(t.open, id, s)}

      _ ->
        t
    end
  end

  defp root_event(t, name, at) do
    case t.open do
      %{} = open when is_map_key(open, t.root_id) ->
        root = Map.fetch!(open, t.root_id)
        {root, t} = add_event(root, t, %{name: name, at: at, attrs: %{}})
        %{t | open: Map.put(open, t.root_id, root)}

      _ ->
        t
    end
  end

  # the innermost recorded span: an aggregated span (over a cap) is only a marker on the stack, so what is set in it
  # is not put on its parent, and its children count under that parent
  defp parent(t), do: Enum.find(t.stack, &is_binary/1)

  defp open(t, name, attrs, kind) do
    parent = parent(t)
    at = now(t)

    if t.count >= t.max_spans or t.bytes >= @max_bytes do
      marker = {:agg, parent, name, at, attrs}
      {marker, %{t | stack: [marker | t.stack]}}
    else
      id = :crypto.strong_rand_bytes(8)

      s = %{
        id: id,
        parent: parent,
        name: name,
        kind: kind,
        start: at,
        end: nil,
        status: :ok,
        message: nil,
        attrs: %{},
        events: []
      }

      {s, t} = put_attrs(s, t, phase_attr(attrs, t))

      t = %{
        t
        | open: Map.put(t.open, id, s),
          stack: [id | t.stack],
          count: t.count + 1,
          bytes: t.bytes + @span_bytes + byte_size(name)
      }

      {id, t}
    end
  end

  defp phase_attr(attrs, %{phase: :post_response}),
    do: Map.put(clean(attrs), "ket.phase", "post_response")

  defp phase_attr(attrs, _), do: attrs

  defp close(t, {:agg, parent, name, start, attrs} = marker, more, at) do
    dur = at - start
    t = %{t | stack: List.delete(t.stack, marker)}
    add_agg(t, {parent, name}, 1, dur, dur, at, Map.merge(clean(attrs), clean(more)))
  end

  defp close(t, id, attrs, at) when is_binary(id) do
    case Map.pop(t.open, id) do
      {nil, _} ->
        t

      {s, open} ->
        {error, attrs} = attrs |> clean() |> Map.pop("error")
        {s, t} = put_attrs(%{s | end: at}, %{t | open: open}, attrs)
        s = if error, do: %{s | status: :error, message: cut(to_string(error))}, else: s
        s = %{s | events: Enum.reverse(s.events)}
        %{t | spans: [s | t.spans], stack: List.delete(t.stack, id)}
    end
  end

  defp close(t, _, _, _), do: t

  defp add_agg(t, key, n, total, max_ns, at, more) do
    case t.aggs do
      %{^key => a} ->
        attrs = sum_bytes(a.attrs, clean(more))

        a = %{
          a
          | end: max(a.end, at),
            attrs: %{
              attrs
              | "ket.aggregate.count" => attrs["ket.aggregate.count"] + n,
                "ket.aggregate.total_ns" => attrs["ket.aggregate.total_ns"] + total,
                "ket.aggregate.max_ns" => max(attrs["ket.aggregate.max_ns"], max_ns)
            }
        }

        %{t | aggs: Map.put(t.aggs, key, a), truncated: t.truncated or overflow?(t)}

      _ when map_size(t.aggs) >= @max_aggs ->
        %{t | dropped: t.dropped + n, truncated: true}

      _ ->
        {parent, name} = key

        a = %{
          id: :crypto.strong_rand_bytes(8),
          parent: parent,
          name: name,
          kind: :internal,
          start: max(at - total, 0),
          end: at,
          status: :ok,
          message: nil,
          attrs: %{},
          events: []
        }

        {a, t} = put_attrs(a, t, phase_attr(more, t))

        a = %{
          a
          | attrs:
              Map.merge(a.attrs, %{
                "ket.aggregate.count" => n,
                "ket.aggregate.total_ns" => total,
                "ket.aggregate.max_ns" => max_ns
              })
        }

        %{t | aggs: Map.put(t.aggs, key, a), truncated: t.truncated or overflow?(t)}
    end
  end

  # `ket.bytes` of an aggregate adds up over its occurrences (stream chunk bytes)
  defp sum_bytes(attrs, more) do
    case more do
      %{"ket.bytes" => b} when is_integer(b) -> Map.update(attrs, "ket.bytes", b, &(&1 + b))
      _ -> attrs
    end
  end

  defp overflow?(t), do: t.count >= t.max_spans or t.bytes >= @max_bytes

  # a finished span from another process: kept under the caps, else folded into its (parent, name) aggregate
  defp add_finished(%{id: _, start: start, end: e} = s, t)
       when is_integer(start) and is_integer(e) do
    if overflow?(t) do
      add_agg(t, {s.parent, s.name}, 1, e - start, e - start, e, %{})
    else
      %{
        t
        | spans: [s | t.spans],
          count: t.count + 1,
          bytes: t.bytes + @span_bytes + byte_size(s.name) + attrs_bytes(s.attrs)
      }
    end
  end

  defp add_finished(_, t), do: t

  defp attrs_bytes(attrs),
    do: Enum.reduce(attrs, 0, fn {k, v}, acc -> acc + byte_size(k) + value_bytes(v) end)

  defp put_attrs(s, t, attrs) do
    Enum.reduce(clean(attrs), {s, t}, fn {k, v}, {s, t} ->
      cond do
        Map.has_key?(s.attrs, k) ->
          {%{s | attrs: Map.put(s.attrs, k, v)}, t}

        map_size(s.attrs) >= @max_attrs ->
          {%{s | attrs: Map.put(s.attrs, "ket.truncated", true)}, %{t | truncated: true}}

        true ->
          {%{s | attrs: Map.put(s.attrs, k, v)},
           %{t | bytes: t.bytes + byte_size(k) + value_bytes(v)}}
      end
    end)
  end

  defp add_event(s, t, ev) do
    if length(s.events) >= @max_events,
      do: {%{s | attrs: Map.put(s.attrs, "ket.truncated", true)}, %{t | truncated: true}},
      else: {%{s | events: [ev | s.events]}, %{t | bytes: t.bytes + event_bytes(ev)}}
  end

  # an event recorded elsewhere (the shim's `utils.trace`): same caps as `event/2`
  defp clean_event(ev) do
    attrs =
      if is_map(ev[:attrs]),
        do: ev.attrs |> clean() |> Enum.take(@max_attrs) |> Map.new(),
        else: %{}

    %{name: cut(to_string(ev[:name])), at: ev[:at], attrs: attrs}
  end

  defp event_bytes(ev), do: 32 + byte_size(ev.name) + attrs_bytes(ev.attrs)

  # string keys; strings cut at 1 KiB, other values as they are (numbers, booleans, lists of those)
  defp clean(attrs) do
    Map.new(attrs, fn {k, v} -> {to_string(k), value(v)} end)
  end

  defp value(v) when is_binary(v), do: cut(v)
  defp value(v) when is_number(v) or is_boolean(v) or is_nil(v), do: v
  defp value(v) when is_atom(v), do: Atom.to_string(v)
  defp value(v) when is_list(v), do: v |> Enum.take(64) |> Enum.map(&value/1)
  defp value(v), do: cut(inspect(v, limit: 20))

  defp cut(v) when byte_size(v) > @max_value,
    do: v |> binary_part(0, @max_value) |> valid_prefix(3)

  defp cut(v), do: v

  # a cut inside a UTF-8 sequence drops its bytes (at most 3), so valid text stays valid
  defp valid_prefix(v, 0), do: v

  defp valid_prefix(v, n) do
    if String.valid?(v), do: v, else: valid_prefix(binary_part(v, 0, byte_size(v) - 1), n - 1)
  end

  defp value_bytes(v) when is_binary(v), do: byte_size(v)
  defp value_bytes(v) when is_list(v), do: 8 * length(v)
  defp value_bytes(_), do: 8
end
