defmodule Ket.Messaging.Journeys.Graph do
  @moduledoc """
  Journey graph validation and compile (05 §11.1, the `journeys.validate` / `journeys.publish` checks).

  `check/3` validates a draft graph against an environment and returns `{compiled, errors, warnings}`; errors and
  warnings are `%{"node", "field", "message"}` (`node` nil for journey-level ones), the shape the builder pins on
  nodes and ports. Checked: `schema` 1; the trigger (`event` with an optional `where` KEX over `event.*` and the
  user, `cohort_entered` / `cohort_exited` of a cohort with `emit_events`, `api`, `broadcast` of any cohort with an
  optional `at` (ISO 8601) and `recurrence` (`Ket.Messaging.Broadcasts.Recurrence`), run by `broadcasts.*`; a
  broadcast names a `cohort` or carries a `broadcast` block, `Ket.Messaging.Broadcasts.Block`, which its
  `send_broadcast` nodes need, #417); the entry rules (`reentry`, `max_concurrent_per_user` 1..10, `audience` KEX,
  `consent_purpose`); `exit_on`, `goal`, `on_error`; at most 200 nodes with valid ids; every node's own fields
  (templates exist with the node's channel, stored ones get pinned to their current version, repo ones follow the
  env's deployed commit; flags and variants exist; webhook connections exist); every `next` / case / arm / port
  target exists (`null` ends the enrollment); KEX compiles (server locality allowed, `vars.*`, `nodes.*`, `event.*`
  readable); the graph is acyclic except through a `wait` of at least 1 h. Custom nodes need their definition
  deployed in the env, settings valid against its `input`, every declared port wired or `null`
  (`Ket.Messaging.Journeys.CustomNodes.check/4`); every `nodes.<id>.output.<field>` that a branch, a custom node's
  bindings or a template reads names a custom node of the graph and, when its `output` lists properties, one of
  them (the read fields are pinned as the custom node's `used_fields`). Unreachable nodes are warnings.

  `compiled`: `trigger`, `broadcast` (the compiled block, if any), `entry`, `exit_on` (event names), `goal`, `on_error`, `start`, `nodes` (normalized:
  `send` nodes carry `template_id` and, for stored templates, `template_version`) and `events` (`start`, `wait`,
  `exit`, `goal` name lists for `Ket.Messaging.Journeys.Triggers`).
  """
  alias Ket.Flags.{Expr, KIR}
  alias Ket.Flags.Store, as: FlagStore
  alias Ket.Messaging.Broadcasts.{Block, Recurrence}
  alias Ket.Messaging.{Connections, Providers, Subscriptions, Templates}
  alias Ket.Messaging.Journeys.CustomNodes

  @max_nodes 200
  @node_id ~r/\A[A-Za-z0-9_-]{1,64}\z/
  @types ~w(wait wait_until branch split send send_broadcast in_app action grant_offer custom exit)
  @actions ~w(kv.set kv.delete flag.override event.track webhook)
  @triggers ~w(event cohort_entered cohort_exited api broadcast)
  @max_wait_ms 365 * 86_400_000
  @loop_wait_ms 3_600_000
  @split_total 100_000
  @local_time ~r/\A([01]\d|2[0-3]):[0-5]\d\z/
  @reserved_events ~w($journey_step)
  @kex_vars %{"vars.*" => :dyn, "nodes.*" => :dyn, "event.*" => :dyn}

  @doc "Node types the engine knows (05 §11.1)."
  def types, do: @types

  @doc "`action` node actions."
  def actions, do: @actions

  @doc "Trigger types."
  def triggers, do: @triggers

  @doc """
  Compiles a KEX condition of a journey (`branch` cases, `audience`, trigger `where`): the 05 §3.5 variables plus
  `vars.*`, `nodes.*` and `event.*`. `{:ok, loaded}` for `Ket.Flags.KIR.Eval`, or `{:error, message}`.
  """
  @spec kex(String.t()) :: {:ok, term()} | {:error, String.t()}
  def kex(src) when is_binary(src) do
    with {:ok, %{kir: kir, regex: regex}} <- Expr.compile(src, vars: @kex_vars, builtins: true),
         {:ok, loaded} <- KIR.load(kir, %{"regex" => regex}) do
      {:ok, loaded}
    else
      {:error, %{message: m, line: l, col: c}} -> {:error, "#{m} (#{l}:#{c})"}
      {:error, m} when is_binary(m) -> {:error, m}
      _ -> {:error, "does not compile"}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  def kex(_), do: {:error, "must be a KEX expression"}

  @doc """
  Validates `graph` for environment `env` (`%{id, project_id}`); `{compiled, errors, warnings}`. Opt
  `custom_nodes` (the env's definitions, `CustomNodes.list/1`) skips reading them from the scripts registry.
  """
  @spec check(map(), map(), keyword()) :: {map(), [map()], [map()]}
  def check(env, graph, opts \\ []) when is_map(graph) do
    custom = Map.new(opts[:custom_nodes] || CustomNodes.list(env.id), &{&1.slug, &1})
    st = %{env: env, errors: [], warnings: [], compiled: %{}, custom: custom, refs: []}
    nodes = if is_map(graph["nodes"]), do: graph["nodes"], else: %{}

    st =
      st
      |> schema(graph)
      |> trigger(graph["trigger"])
      |> broadcast(graph["trigger"], graph["broadcast"])
      |> entry(graph["entry"])
      |> exit_on(graph["exit_on"])
      |> goal(graph["goal"])
      |> on_error(graph["on_error"])
      |> start(graph["start"], nodes)
      |> nodes(nodes)
      |> node_refs(nodes)
      |> cycles(nodes)
      |> reachable(graph["start"], nodes)

    compiled = Map.put(st.compiled, "events", events(st.compiled))
    {compiled, Enum.reverse(st.errors), Enum.reverse(st.warnings)}
  end

  # --- journey level ------------------------------------------------------------------------------------------------

  defp schema(st, %{"schema" => 1}), do: st
  defp schema(st, _), do: err(st, nil, "schema", "must be 1")

  defp trigger(st, %{"type" => "event", "event" => ev} = t) when is_binary(ev) and ev != "" do
    cond do
      ev in @reserved_events ->
        err(st, nil, "trigger.event", "#{ev} cannot start a journey")

      is_binary(t["where"]) and match?({:error, _}, kex(t["where"])) ->
        {:error, m} = kex(t["where"])
        err(st, nil, "trigger.where", m)

      true ->
        put(st, "trigger", Map.take(t, ~w(type event where)))
    end
  end

  defp trigger(st, %{"type" => type, "cohort" => ref})
       when type in ~w(cohort_entered cohort_exited) do
    case cohort(st.env.project_id, ref) do
      {:ok, %{emit_events: true} = c} ->
        put(st, "trigger", %{"type" => type, "cohort" => c.id, "cohort_key" => c.key})

      {:ok, c} ->
        err(
          st,
          nil,
          "trigger.cohort",
          "cohort #{c.key || c.id} does not emit events (turn on emit_events)"
        )

      :error ->
        err(st, nil, "trigger.cohort", "cohort not found")
    end
  end

  defp trigger(st, %{"type" => "api"}), do: put(st, "trigger", %{"type" => "api"})

  defp trigger(st, %{"type" => "broadcast"} = t) do
    with {:ok, c} <- broadcast_cohort(st, t["cohort"]),
         {:ok, at} <- broadcast_at(t["at"]),
         :ok <- broadcast_rule(t["recurrence"]) do
      put(st, "trigger", %{
        "type" => "broadcast",
        "cohort" => c.id,
        "cohort_key" => c.key,
        "at" => at,
        "recurrence" => t["recurrence"]
      })
    else
      {:error, field, msg} -> err(st, nil, field, msg)
    end
  end

  defp trigger(st, _),
    do:
      err(
        st,
        nil,
        "trigger",
        "needs type event (with event), cohort_entered, cohort_exited or broadcast (with cohort), or api"
      )

  # the `broadcast` block (22 §3, #417): on broadcast journeys only; a broadcast needs a cohort or a block audience
  defp broadcast(st, %{"type" => "broadcast"} = trigger, nil) do
    # a cohort that does not resolve is reported by the trigger check already
    if get_in(st.compiled, ["trigger", "cohort"]) || trigger["cohort"],
      do: st,
      else:
        err(
          st,
          nil,
          "trigger.cohort",
          "a broadcast needs a cohort or a broadcast block with an audience"
        )
  end

  defp broadcast(st, %{"type" => "broadcast"}, b) do
    case Block.check(st.env, b) do
      {:ok, compiled} ->
        put(st, "broadcast", compiled)

      {:error, errors} ->
        Enum.reduce(errors, st, fn {field, msg}, st -> err(st, nil, field, msg) end)
    end
  end

  defp broadcast(st, _trigger, nil), do: st

  defp broadcast(st, _trigger, _b),
    do:
      err(
        st,
        nil,
        "broadcast",
        "only a broadcast journey (trigger type broadcast) has a broadcast block"
      )

  defp broadcast_cohort(_st, nil), do: {:ok, %{id: nil, key: nil}}

  defp broadcast_cohort(st, ref) do
    case cohort(st.env.project_id, ref) do
      {:ok, c} -> {:ok, c}
      :error -> {:error, "trigger.cohort", "cohort not found"}
    end
  end

  defp broadcast_at(nil), do: {:ok, nil}

  defp broadcast_at(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, t, _} -> {:ok, DateTime.to_iso8601(t)}
      _ -> {:error, "trigger.at", "must be an ISO 8601 time"}
    end
  end

  defp broadcast_at(_), do: {:error, "trigger.at", "must be an ISO 8601 time"}

  defp broadcast_rule(nil), do: :ok

  defp broadcast_rule(r) do
    case Recurrence.parse(r) do
      {:ok, _} -> :ok
      {:error, m} -> {:error, "trigger.recurrence", m}
    end
  end

  defp cohort(project_id, ref) when is_binary(ref) do
    case Enum.find(Ket.Cohorts.list(project_id), &(&1.id == ref or &1.key == ref)) do
      nil -> :error
      c -> {:ok, c}
    end
  end

  defp cohort(_, _), do: :error

  defp entry(st, nil), do: put(st, "entry", default_entry())

  defp entry(st, e) when is_map(e) do
    st
    |> check_reentry(e["reentry"])
    |> check_concurrency(e["max_concurrent_per_user"])
    |> check_kex(nil, "entry.audience", e["audience"])
    |> check_consent(e["consent_purpose"])
    |> put(
      "entry",
      Map.merge(
        default_entry(),
        Map.take(e, ~w(reentry max_concurrent_per_user audience consent_purpose))
      )
    )
  end

  defp entry(st, _), do: err(st, nil, "entry", "must be an object")

  defp default_entry, do: %{"reentry" => "never", "max_concurrent_per_user" => 1}

  defp check_reentry(st, r) when r in [nil, "never", "after_exit"], do: st

  defp check_reentry(st, %{"cooldown_ms" => ms})
       when is_integer(ms) and ms > 0 and ms <= @max_wait_ms,
       do: st

  defp check_reentry(st, _),
    do: err(st, nil, "entry.reentry", "never, after_exit or {cooldown_ms} (up to 365 days)")

  defp check_concurrency(st, n) when n == nil or (is_integer(n) and n in 1..10), do: st
  defp check_concurrency(st, _), do: err(st, nil, "entry.max_concurrent_per_user", "1..10")

  defp check_consent(st, p) when p in [nil, "marketing"], do: st
  defp check_consent(st, _), do: err(st, nil, "entry.consent_purpose", "marketing or null")

  defp exit_on(st, nil), do: put(st, "exit_on", [])

  defp exit_on(st, list) when is_list(list) do
    names = for %{"event" => e} <- list, is_binary(e) and e != "", do: e

    if length(names) == length(list) and length(list) <= 20,
      do: put(st, "exit_on", Enum.uniq(names)),
      else: err(st, nil, "exit_on", "a list of up to 20 {event}")
  end

  defp exit_on(st, _), do: err(st, nil, "exit_on", "a list of {event}")

  defp goal(st, nil), do: put(st, "goal", nil)

  defp goal(st, %{"event" => e} = g) when is_binary(e) and e != "" do
    within = g["within_ms"]

    if within == nil or (is_integer(within) and within > 0 and within <= @max_wait_ms),
      do: put(st, "goal", %{"event" => e, "within_ms" => within, "exit" => g["exit"] == true}),
      else: err(st, nil, "goal.within_ms", "1 ms to 365 days")
  end

  defp goal(st, _), do: err(st, nil, "goal", "needs event")

  defp on_error(st, v) when v in [nil, "fail", "exit"], do: put(st, "on_error", v || "fail")
  defp on_error(st, _), do: err(st, nil, "on_error", "fail or exit")

  defp start(st, s, nodes) when is_binary(s) do
    if Map.has_key?(nodes, s),
      do: put(st, "start", s),
      else: err(st, nil, "start", "node #{s} does not exist")
  end

  defp start(st, _, _), do: err(st, nil, "start", "names the first node")

  # --- nodes --------------------------------------------------------------------------------------------------------

  defp nodes(st, nodes) when map_size(nodes) == 0, do: err(st, nil, "nodes", "at least one node")

  defp nodes(st, nodes) when map_size(nodes) > @max_nodes,
    do: err(st, nil, "nodes", "at most #{@max_nodes} nodes")

  defp nodes(st, nodes) do
    {st, compiled} =
      Enum.reduce(nodes, {st, %{}}, fn {id, n}, {st, acc} ->
        case node(st, id, n, nodes) do
          {st, nil} -> {st, acc}
          {st, c} -> {st, Map.put(acc, id, c)}
        end
      end)

    put(st, "nodes", compiled)
  end

  defp node(st, id, n, nodes) do
    cond do
      not Regex.match?(@node_id, id) ->
        {err(st, id, "id", "letters, digits, _ and -, up to 64"), nil}

      not is_map(n) or n["type"] not in @types ->
        {err(st, id, "type", "one of #{Enum.join(@types, ", ")}"), nil}

      true ->
        st = targets(st, id, n, nodes)
        typed(st, id, n["type"], n)
    end
  end

  # every outgoing edge of a node: {field, target}
  @doc false
  def edges(%{"type" => "branch"} = n) do
    cases =
      for {c, i} <- Enum.with_index(List.wrap(n["cases"])),
          is_map(c),
          do: {"cases.#{i}", c["next"]}

    cases ++ [{"else", n["else"]}]
  end

  def edges(%{"type" => "split"} = n),
    do:
      for(
        {a, i} <- Enum.with_index(List.wrap(n["arms"])),
        is_map(a),
        do: {"arms.#{i}", a["next"]}
      )

  def edges(%{"type" => "wait_until"} = n),
    do: [{"next", n["next"]}, {"timeout_next", n["timeout_next"]}]

  def edges(%{"type" => "custom"} = n),
    do: for({p, t} <- n["ports"] || %{}, do: {"ports.#{p}", t})

  def edges(%{"type" => "exit"}), do: []
  def edges(n) when is_map(n), do: [{"next", n["next"]}]

  defp targets(st, id, n, nodes) do
    Enum.reduce(edges(n), st, fn
      {_f, nil}, st ->
        st

      {f, t}, st when is_binary(t) ->
        if Map.has_key?(nodes, t), do: st, else: err(st, id, f, "node #{t} does not exist")

      {f, _}, st ->
        err(st, id, f, "a node id or null")
    end)
  end

  defp typed(st, id, "wait", n) do
    cond do
      is_integer(n["duration_ms"]) and n["duration_ms"] in 1_000..@max_wait_ms ->
        {st, Map.take(n, ~w(type duration_ms next))}

      is_binary(n["until_local_time"]) and Regex.match?(@local_time, n["until_local_time"]) ->
        {st, Map.take(n, ~w(type until_local_time next))}

      true ->
        {err(st, id, "duration_ms", "duration_ms (1 s to 365 days) or until_local_time HH:MM"),
         nil}
    end
  end

  defp typed(st, id, "wait_until", n) do
    cond do
      not (is_binary(n["event"]) and n["event"] != "") ->
        {err(st, id, "event", "the event to wait for"), nil}

      not (is_integer(n["timeout_ms"]) and n["timeout_ms"] in 1_000..@max_wait_ms) ->
        {err(st, id, "timeout_ms", "1 s to 365 days"), nil}

      true ->
        {st, Map.take(n, ~w(type event timeout_ms next timeout_next))}
    end
  end

  defp typed(st, id, "branch", n) do
    cases = n["cases"]

    if is_list(cases) and cases != [] and length(cases) <= 20 and Enum.all?(cases, &is_map/1) do
      st =
        cases
        |> Enum.with_index()
        |> Enum.reduce(st, fn {c, i}, st -> check_kex(st, id, "cases.#{i}.if", c["if"], true) end)

      {add_refs(st, id, "cases", cases), Map.take(n, ~w(type cases else))}
    else
      {err(st, id, "cases", "1..20 cases of {if, next}"), nil}
    end
  end

  defp typed(st, id, "split", n) do
    arms = n["arms"]

    cond do
      not (is_list(arms) and length(arms) in 2..10 and Enum.all?(arms, &arm?/1)) ->
        {err(st, id, "arms", "2..10 arms of {key, weight, next}"), nil}

      length(Enum.uniq_by(arms, & &1["key"])) != length(arms) ->
        {err(st, id, "arms", "arm keys must be unique"), nil}

      Enum.sum(Enum.map(arms, & &1["weight"])) != @split_total ->
        {err(st, id, "arms", "weights must add up to #{@split_total}"), nil}

      true ->
        {st, Map.take(n, ~w(type arms))}
    end
  end

  defp typed(st, id, "send", n), do: send_node(st, id, n)

  # sends the `broadcast` block's content (22 §3): the block is checked at the journey level
  defp typed(st, id, "send_broadcast", n) do
    if is_map(st.compiled["broadcast"]) or Enum.any?(st.errors, &(&1["field"] =~ "broadcast")),
      do: {st, Map.take(n, ~w(type next))},
      else: {err(st, id, "type", "send_broadcast needs the journey's broadcast block"), nil}
  end

  defp typed(st, id, "in_app", n) do
    cond do
      not (is_binary(n["message"]) or match?("srv_" <> _, n["survey"])) ->
        {err(st, id, "message", "an in-app message key, or survey (srv_ id)"), nil}

      not (n["ttl_ms"] == nil or (is_integer(n["ttl_ms"]) and n["ttl_ms"] in 1_000..@max_wait_ms)) ->
        {err(st, id, "ttl_ms", "1 s to 365 days"), nil}

      true ->
        {st, Map.take(n, ~w(type message survey ttl_ms next))}
    end
  end

  defp typed(st, id, "action", n), do: action(st, id, n["action"], n)

  defp typed(st, id, "grant_offer", n) do
    cond do
      not (is_binary(n["offer"]) and n["offer"] != "") ->
        {err(st, id, "offer", "the offer key"), nil}

      not (n["ttl_ms"] == nil or (is_integer(n["ttl_ms"]) and n["ttl_ms"] in 1_000..@max_wait_ms)) ->
        {err(st, id, "ttl_ms", "1 s to 365 days"), nil}

      true ->
        {st, Map.take(n, ~w(type offer value ttl_ms next))}
    end
  end

  defp typed(st, id, "custom", n) do
    {errors, compiled} = CustomNodes.check(st.custom, id, n, nil)
    st = Enum.reduce(errors, st, fn {f, m}, st -> err(st, id, f, m) end)
    {add_refs(st, id, "settings", n["settings"]), compiled}
  end

  defp typed(st, _id, "exit", n), do: {st, Map.take(n, ~w(type))}

  defp arm?(%{"key" => k, "weight" => w})
       when is_binary(k) and k != "" and is_integer(w) and w >= 0, do: true

  defp arm?(_), do: false

  defp send_node(st, id, n) do
    with {:channel, ch} when is_binary(ch) <- {:channel, n["channel"]},
         true <- ch in Providers.channels() and ch != "in_app",
         {:ok, t, v} <- template(st.env, n["template"]),
         :ok <- same_channel(t, ch),
         :ok <- topic(st.env, n["topic"]),
         :ok <- connection(st.env, n["connection"], ch) do
      pinned = if t.source == "stored", do: v.version

      {add_refs(st, id, "template", v.content),
       n
       |> Map.take(~w(type channel topic connection locale next))
       |> Map.merge(%{
         "template_id" => t.id,
         "template_key" => t.key,
         "template_version" => pinned
       })}
    else
      {:channel, _} ->
        {err(st, id, "channel", "the channel to send on"), nil}

      false ->
        {err(
           st,
           id,
           "channel",
           "email, webhook, slack or discord (in_app nodes place in-app messages)"
         ), nil}

      {:error, field, msg} ->
        {err(st, id, field, msg), nil}
    end
  end

  defp template(env, ref) when is_binary(ref) do
    case Templates.for_send(env, ref) do
      {:ok, t, v} -> {:ok, t, v}
      {:error, e} -> {:error, "template", e.message}
    end
  end

  defp template(_env, _), do: {:error, "template", "a template id or key"}

  defp same_channel(t, ch) do
    if t.channel == ch,
      do: :ok,
      else: {:error, "template", "template #{t.key} is a #{t.channel} template"}
  end

  defp topic(_env, nil), do: :ok

  defp topic(env, key) do
    case Subscriptions.get_topic(env.project_id, key) do
      {:ok, _} -> :ok
      _ -> {:error, "topic", "topic #{inspect(key)} not found"}
    end
  end

  defp connection(_env, nil, _ch), do: :ok

  defp connection(env, id, ch) do
    case Connections.get(%{env_id: env.id}, id) do
      {:ok, %{channel: ^ch}} -> :ok
      _ -> {:error, "connection", "no #{ch} connection #{inspect(id)} in this environment"}
    end
  end

  defp action(st, id, "kv.set", n) do
    if kv_key?(n["key"]) and Map.has_key?(n, "value"),
      do: {st, Map.take(n, ~w(type action key value ttl_ms next))},
      else: {err(st, id, "key", "kv.set needs key (not $-reserved) and value"), nil}
  end

  defp action(st, id, "kv.delete", n) do
    if kv_key?(n["key"]),
      do: {st, Map.take(n, ~w(type action key next))},
      else: {err(st, id, "key", "kv.delete needs key (not $-reserved)"), nil}
  end

  defp action(st, id, "flag.override", n) do
    with {:ok, f} <- FlagStore.get(st.env.id, n["flag"] || ""),
         true <- n["variant"] in Enum.map(f.variants, & &1["key"]) do
      {st, Map.take(n, ~w(type action flag variant ttl_ms next))}
    else
      false -> {err(st, id, "variant", "not a variant of #{n["flag"]}"), nil}
      _ -> {err(st, id, "flag", "flag #{inspect(n["flag"])} not found"), nil}
    end
  end

  defp action(st, id, "event.track", n) do
    if is_binary(n["event"]) and n["event"] != "" and not String.starts_with?(n["event"], "$") and
         (n["properties"] == nil or is_map(n["properties"])),
       do: {st, Map.take(n, ~w(type action event properties next))},
       else:
         {err(st, id, "event", "event.track needs event (not $-prefixed) and object properties"),
          nil}
  end

  defp action(st, id, "webhook", n) do
    data = n["data"]

    case connection(st.env, n["connection"], "webhook") do
      :ok when data == nil or is_map(data) ->
        {st, Map.take(n, ~w(type action connection data next))}

      :ok ->
        {err(st, id, "data", "an object"), nil}

      {:error, f, m} ->
        {err(st, id, f, m), nil}
    end
  end

  defp action(st, id, _, _),
    do: {err(st, id, "action", "one of #{Enum.join(@actions, ", ")}"), nil}

  defp kv_key?(k),
    do: is_binary(k) and k != "" and byte_size(k) <= 256 and not String.starts_with?(k, "$")

  # `nodes.<id>.output.<field>` reads: {reader, field, target, read field}
  defp add_refs(st, id, field, src),
    do: %{st | refs: st.refs ++ for({t, f} <- CustomNodes.refs(src), do: {id, field, t, f})}

  defp node_refs(st, nodes) do
    compiled = st.compiled["nodes"] || %{}

    st =
      Enum.reduce(st.refs, st, fn {id, field, t, f}, st ->
        case ref_problem(st, nodes[t], f) do
          nil -> st
          msg -> err(st, id, field, "nodes.#{t}.output.#{f}: #{msg}")
        end
      end)

    used = Enum.group_by(st.refs, &elem(&1, 2), &elem(&1, 3))

    put(
      st,
      "nodes",
      Map.new(compiled, fn
        {id, %{"type" => "custom"} = c} ->
          {id, Map.put(c, "used_fields", used |> Map.get(id, []) |> Enum.uniq() |> Enum.sort())}

        other ->
          other
      end)
    )
  end

  defp ref_problem(_st, nil, _f), do: "no such node"

  defp ref_problem(st, %{"type" => "custom", "node" => slug}, f) do
    case get_in(st.custom, [slug, :def, "output", "properties"]) do
      %{} = props when not is_map_key(props, f) -> "not a field of the #{slug} node's output"
      _ -> nil
    end
  end

  defp ref_problem(_st, _n, _f), do: "not a custom node"

  # --- graph shape --------------------------------------------------------------------------------------------------

  # a cycle must pass through a wait of at least 1 h: drop those nodes' out-edges, then nothing may loop
  defp cycles(st, nodes) do
    adj =
      for {id, n} <- nodes, is_map(n), into: %{} do
        if loop_wait?(n), do: {id, []}, else: {id, for({_, t} <- edges(n), is_binary(t), do: t)}
      end

    case find_cycle(adj) do
      nil -> st
      id -> err(st, id, "next", "a loop must pass through a wait of at least 1 h")
    end
  end

  defp loop_wait?(%{"type" => "wait", "duration_ms" => ms}) when is_integer(ms),
    do: ms >= @loop_wait_ms

  defp loop_wait?(_), do: false

  defp find_cycle(adj) do
    {_, found} =
      Enum.reduce(Map.keys(adj), {%{}, nil}, fn
        _id, {seen, found} when found != nil -> {seen, found}
        id, {seen, nil} -> dfs(id, adj, seen)
      end)

    found
  end

  # seen: id => :open | :done
  defp dfs(id, adj, seen) do
    case seen[id] do
      :done ->
        {seen, nil}

      :open ->
        {seen, id}

      nil ->
        {seen, found} =
          Enum.reduce(Map.get(adj, id, []), {Map.put(seen, id, :open), nil}, fn
            _t, {s, f} when f != nil -> {s, f}
            t, {s, nil} -> dfs(t, adj, s)
          end)

        {Map.put(seen, id, :done), found}
    end
  end

  defp reachable(st, start, nodes) when is_binary(start) do
    seen = walk([start], nodes, MapSet.new())

    nodes
    |> Map.keys()
    |> Enum.reject(&MapSet.member?(seen, &1))
    |> Enum.sort()
    |> Enum.reduce(st, &warn(&2, &1, "node", "unreachable from start"))
  end

  defp reachable(st, _, _), do: st

  defp walk([], _nodes, seen), do: seen

  defp walk([id | rest], nodes, seen) do
    if MapSet.member?(seen, id) or not is_map(nodes[id]) do
      walk(rest, nodes, seen)
    else
      next = for {_, t} <- edges(nodes[id]), is_binary(t), do: t
      walk(next ++ rest, nodes, MapSet.put(seen, id))
    end
  end

  defp events(c) do
    nodes = Map.values(c["nodes"] || %{})

    %{
      "start" => start_events(c["trigger"]),
      "wait" => Enum.uniq(for(%{"type" => "wait_until", "event" => e} <- nodes, do: e)),
      "exit" => c["exit_on"] || [],
      "goal" => if(c["goal"], do: [c["goal"]["event"]], else: [])
    }
  end

  defp start_events(%{"type" => "event", "event" => e}), do: [e]
  defp start_events(%{"type" => "cohort_entered"}), do: ["$cohort_entered"]
  defp start_events(%{"type" => "cohort_exited"}), do: ["$cohort_exited"]
  defp start_events(_), do: []

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp check_kex(st, node, field, src, required? \\ false)
  defp check_kex(st, _node, _field, nil, false), do: st

  defp check_kex(st, node, field, src, _required?) do
    case kex(src) do
      {:ok, _} -> st
      {:error, m} -> err(st, node, field, m)
    end
  end

  defp put(st, k, v), do: %{st | compiled: Map.put(st.compiled, k, v)}

  defp err(st, node, field, msg),
    do: %{st | errors: [%{"node" => node, "field" => field, "message" => msg} | st.errors]}

  defp warn(st, node, field, msg),
    do: %{st | warnings: [%{"node" => node, "field" => field, "message" => msg} | st.warnings]}
end
