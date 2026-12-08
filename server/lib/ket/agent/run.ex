defmodule Ket.Agent.Run do
  @moduledoc """
  One active agent run (07 §5.1, §5.3, §5.4): a GenServer registered globally as `{Ket.Agent.Run, agr_id}` (so a
  command reaching any node finds it), started under `Ket.Agent.RunSupervisor` on the node that creates or
  rehydrates it.

  The loop: check the limits (turns, tool calls, budget, active wall time, repeated calls) → one model call through
  `Ket.AI.AgentCall` (in a task, so `cancel` aborts it) on the run's mode alias (`ket.agent.smart` / `fast`) →
  persist the turn (usage, completed text, tool calls) → run the tool calls (`Ket.Agent.Tools`, by run mode) →
  persist their results → next step, until a turn has no tool calls (`completed`), a call waits for the member
  (`awaiting_approval`, `awaiting_input`) or a limit stops it (`stopped_limit`). Errors from tools go back to the
  model; a model call that fails on every target ends the run `failed` (a new message retries).

  Every batch of events is persisted (`Ket.Agent.Store.persist/3`) and then broadcast on PubSub topic
  `agent:<agr_id>` as `{:agent_events, agr_id, [event]}`. A waiting or finished run hibernates and exits after 15
  minutes idle; the next command rehydrates it from the DB.
  """
  use GenServer, restart: :temporary

  require Logger

  alias Ket.Agent.{AgentRun, Store, Tools, Workspace}
  alias Ket.AI.{AgentCall, AgentModels}
  alias Ket.Error

  @idle_ms 15 * 60_000
  @max_tokens 16_000
  @system_file Path.expand("../../../priv/agent/system.md", __DIR__)
  @external_resource @system_file
  @system File.read!(@system_file)

  @doc "The run's registered name."
  def name(run_id), do: {:global, {__MODULE__, run_id}}

  @doc false
  def start_link({run, opts}),
    do: GenServer.start_link(__MODULE__, {run, opts}, name: name(run.id))

  @doc false
  def limits,
    do: %{turns: 40, tool_calls: 200, active_ms: 30 * 60_000, repeats: 3}

  # -- server -------------------------------------------------------------------------------------------------------

  @impl true
  def init({run, opts}) do
    {messages, results} = Store.history(run.id)
    actor = Keyword.fetch!(opts, :actor)
    {tools, index} = Tools.definitions(run.mode, actor, ui_kit: ui_kit_run?(run.id))
    env = Ket.Tenancy.get_environment(run.env_id)

    state = %{
      run: run,
      actor: actor,
      env: env,
      tools: tools,
      index: index,
      messages: messages,
      results: results,
      evidence: Store.evidence(run.id),
      task: nil,
      repeats: %{},
      segment_ms: now_ms()
    }

    if run.status == :running, do: send(self(), :step)
    {:ok, state, @idle_ms}
  end

  @impl true
  def handle_call({:message, _payload}, _from, %{run: %{status: :running}} = state),
    do: {:reply, {:error, busy()}, state, @idle_ms}

  def handle_call({:message, payload}, _from, state) do
    {answers, msgs} = resolve_pending(state.run.pending, payload)
    # an answer to agent_ask is that call's result, not a new user turn (07 §5.3)
    asked = match?(%{"ask" => %{}}, state.run.pending)

    {user, user_msgs} =
      if asked,
        do:
          {{"msg.user", Map.put(payload, "answer_to", state.run.pending["ask"]["question_id"])},
           []},
        else: {{"msg.user", payload}, [Store.user_message(payload)]}

    state =
      state
      |> append(msgs ++ user_msgs)
      |> persist(answers ++ [user, {"run.status", %{"status" => "running"}}], %{
        status: :running,
        pending: nil,
        error: nil,
        completed_at: nil
      })

    send(self(), :step)
    {:reply, {:ok, state.run}, %{state | segment_ms: now_ms(), repeats: %{}}, @idle_ms}
  end

  def handle_call(:cancel, _from, state) do
    if state.task, do: Task.shutdown(state.task, :brutal_kill)
    state = %{state | task: nil}

    if AgentRun.final?(state.run.status) do
      {:reply, {:ok, state.run}, state, @idle_ms}
    else
      {answers, msgs} = resolve_pending(state.run.pending, :cancelled)
      state = state |> append(msgs) |> finish(:cancelled, nil, answers)
      {:reply, {:ok, state.run}, state, @idle_ms}
    end
  end

  def handle_call(:get, _from, state), do: {:reply, {:ok, state.run}, state, @idle_ms}

  def handle_call({:decide, _id, _decision, _opts}, _from, %{run: %{status: s}} = state)
      when s not in [:awaiting_approval, :awaiting_input],
      do:
        {:reply, {:error, Error.new(:conflict, "the run is not waiting for a decision")}, state,
         @idle_ms}

  def handle_call({:decide, id, decision, opts}, _from, state) do
    case decide(state, id, decision, opts) do
      {:ok, state} -> {:reply, {:ok, state.run}, state, @idle_ms}
      {:error, _} = e -> {:reply, e, state, @idle_ms}
    end
  end

  def handle_call({:undo, _id, _member, _confirm}, _from, %{run: %{status: :running}} = state),
    do: {:reply, {:error, busy()}, state, @idle_ms}

  def handle_call({:undo, id, member, confirm}, _from, state) do
    with {:ok, p} <- Tools.proposal(id),
         true <-
           p.run_id == state.run.id ||
             {:error, Error.new(:not_found, "no such change in this run")},
         # a destructive or irreversible inverse is confirmed like an irreversible card
         :ok <-
           typed(
             %{"policy" => Atom.to_string(Tools.undo_policy(p))},
             :approve,
             confirm,
             state.env
           ),
         {:ok, r} <- Tools.undo(ctx(state, p.call_id), p, member) do
      status = if r["ok"], do: "undone", else: "undo_failed"

      state =
        persist(
          state,
          [
            {"proposal.resolved",
             %{
               "proposal_id" => id,
               "call_id" => p.call_id,
               "status" => status,
               "undo_proposal_id" => r["undo_proposal_id"],
               "summary" => r["summary"],
               "ok" => r["ok"],
               "undo_available" => false,
               "ms" => r["ms"]
             }}
          ],
          %{}
        )

      {:reply, {:ok, state.run}, state, @idle_ms}
    else
      {:error, _} = e -> {:reply, e, state, @idle_ms}
    end
  end

  @impl true
  def handle_info(:step, %{run: %{status: :running}, task: nil} = state) do
    case limit_reached(state) do
      nil -> {:noreply, start_turn(state), @idle_ms}
      reason -> {:noreply, finish(state, :stopped_limit, reason, []), @idle_ms}
    end
  end

  def handle_info(:step, state), do: {:noreply, state, @idle_ms}

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, turn(result, %{state | task: nil}), @idle_ms}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = state) do
    Logger.warning("agent run #{state.run.id}: model call crashed: #{crash_kind(reason)}")
    e = Error.new(:internal, "the model call failed")
    {:noreply, fail(%{state | task: nil}, e), @idle_ms}
  end

  def handle_info(:timeout, %{task: nil} = state), do: {:stop, :normal, state}

  def handle_info(_msg, state), do: {:noreply, state, @idle_ms}

  # the exit reason's stack frames can carry the decrypted provider key: log only the exception's kind
  defp crash_kind({%{__exception__: true} = e, _stack}), do: inspect(e.__struct__)
  defp crash_kind({kind, _stack}) when is_atom(kind), do: inspect(kind)
  defp crash_kind(reason) when is_atom(reason), do: inspect(reason)
  defp crash_kind(_reason), do: "exit"

  # -- the loop -----------------------------------------------------------------------------------------------------

  defp limit_reached(%{run: run} = state) do
    l = limits()

    cond do
      run.turns >= l.turns ->
        "turn limit (#{l.turns}) reached"

      run.tool_calls >= l.tool_calls ->
        "tool call limit (#{l.tool_calls}) reached"

      run.cost_micros >= run.budget_micros ->
        "budget of #{run.budget_micros} µUSD reached"

      now_ms() - state.segment_ms > l.active_ms ->
        "time limit reached"

      Enum.any?(state.repeats, fn {_, n} -> n >= l.repeats end) ->
        "the same tool call repeated #{l.repeats} times"

      true ->
        nil
    end
  end

  defp start_turn(state) do
    run = state.run
    mode = Atom.to_string(run.model_mode)
    effort = if run.plan_first, do: "high", else: AgentModels.effort(mode)

    body =
      Map.reject(
        %{
          "messages" => [
            %{"role" => "system", "content" => system(state)} | recent_images(state.messages)
          ],
          "tools" => state.tools,
          "max_tokens" => @max_tokens,
          "reasoning_effort" => effort
        },
        &match?({_, nil}, &1)
      )

    meta = %{purpose: mode, agr_id: run.id, mem_id: run.member_id}

    task =
      Task.Supervisor.async_nolink(Ket.Agent.Tasks, fn ->
        AgentCall.chat(run.env_id, run.model_alias, body, meta)
      end)

    %{state | task: task}
  end

  # stable for the whole run (the provider's prompt cache keeps it, 07 §5.6)
  defp system(%{run: run, env: env}) do
    @system <>
      "\n\nThis run: mode #{run.mode}#{if run.plan_first, do: " (plan first)", else: ""}, model #{run.model_mode}. " <>
      "Environment #{env && env.slug} (#{env && env.kind}, env_id #{run.env_id}), project_id #{run.project_id}, " <>
      "org_id #{run.org_id}."
  end

  defp turn({:error, %Error{} = e}, state), do: fail(state, e)

  defp turn({:ok, res}, state) do
    run = state.run
    n = run.turns + 1
    msg = res.message
    text = text(msg["content"])
    calls = for %{"function" => %{"name" => _}} = c <- List.wrap(msg["tool_calls"]), do: c
    counters = counters(run, res)

    texts =
      if text == "",
        do: [],
        else: [{"text.done", %{"block_id" => "b#{n}", "text" => text, "turn" => n}}]

    parsed = Enum.map(calls, &parse_call/1)

    starts =
      for {id, name, args} <- parsed,
          do:
            {"tool.start",
             %{
               "call_id" => id,
               "tool" => name,
               "input" => args,
               "turn" => n,
               "risk" => risk(state, name)
             }}

    state =
      state
      |> append([assistant(text, parsed)])
      |> persist([usage(run, res, counters) | texts] ++ starts, counters)

    if parsed == [],
      do: finish(state, :completed, nil, []),
      else: run_calls(state, parsed, n)
  end

  defp counters(run, res) do
    u = res.usage || %{}

    %{
      turns: run.turns + 1,
      input_tokens: run.input_tokens + (u[:input] || 0),
      output_tokens: run.output_tokens + (u[:output] || 0),
      cache_read_tokens: run.cache_read_tokens + (u[:cache_read] || 0),
      cost_micros: run.cost_micros + res.cost_micros
    }
  end

  defp usage(run, res, counters) do
    u = res.usage || %{}

    {"usage",
     %{
       "input_tokens" => u[:input] || 0,
       "output_tokens" => u[:output] || 0,
       "cache_read_tokens" => u[:cache_read] || 0,
       "cost_micros" => res.cost_micros,
       "total_cost_micros" => counters.cost_micros,
       "budget_micros" => run.budget_micros,
       "upstream_model" => res.upstream_model
     }}
  end

  defp assistant(text, parsed) do
    m = %{"role" => "assistant", "content" => if(text == "", do: nil, else: text)}
    if parsed == [], do: m, else: Map.put(m, "tool_calls", Enum.map(parsed, &wire/1))
  end

  defp run_calls(state, parsed, n) do
    {state, events, pending, ask} =
      Enum.reduce(parsed, {state, [], [], nil}, &one_call(&1, &2, n))

    tool_calls = state.run.tool_calls + length(parsed)

    cond do
      ask != nil ->
        waiting(
          state,
          events,
          :awaiting_input,
          %{"turn" => n, "calls" => pending, "ask" => ask},
          tool_calls
        )

      pending != [] ->
        waiting(
          state,
          events,
          :awaiting_approval,
          %{"turn" => n, "calls" => pending, "ask" => nil},
          tool_calls
        )

      true ->
        state = persist(state, events, %{tool_calls: tool_calls})
        send(self(), :step)
        state
    end
  end

  # what `Ket.Agent.Tools` needs for one call (`call_id` binds its card to the call)
  defp ctx(st, call_id),
    do: %{
      run: st.run,
      actor: %{st.actor | request_id: "#{st.run.id}:#{st.run.last_seq}"},
      index: st.index,
      production: st.env == nil or Ket.Tenancy.env_behaviour?(st.env, "confirm_changes"),
      results: st.results,
      evidence: st.evidence,
      next_ref: map_size(st.results) + 1,
      call_id: call_id
    }

  defp one_call({id, name, args}, {st, evs, pend, ask}, n) do
    ctx = ctx(st, id)

    st = %{st | repeats: Map.update(st.repeats, :erlang.phash2({name, args}), 1, &(&1 + 1))}

    case Tools.execute(ctx, name, args) do
      {:done, r} ->
        {st, ev, msg} = result(st, id, n, r)
        {append(st, [msg]), evs ++ ev, pend, ask}

      {:plan, items} ->
        {st, ev, msg} =
          result(st, id, n, %{
            "ok" => true,
            "content" => "plan updated",
            "summary" => "plan updated",
            "ms" => 0
          })

        {append(st, [msg]), evs ++ [{"plan.updated", %{"items" => items}} | ev], pend, ask}

      {:pending, p} ->
        p = Map.merge(p, %{"call_id" => id, "tool" => name, "status" => "pending"})
        {st, evs ++ [{"proposal.created", %{"proposal" => p, "turn" => n}}], pend ++ [p], ask}

      {:ask, q} ->
        q = Map.merge(q, %{"call_id" => id, "question_id" => id})
        {st, evs ++ [{"ask", q}], pend, ask || q}

      {:workspace, change} ->
        p = workspace_card(id, name, change)
        {st, evs ++ [{"proposal.created", %{"proposal" => p, "turn" => n}}], pend ++ [p], ask}

      {:client, %{"tool" => tool, "input" => input}} ->
        p = client_card(id, tool, input)
        {st, evs ++ [{"proposal.created", %{"proposal" => p, "turn" => n}}], pend ++ [p], ask}
    end
  end

  # 19 §12: a run started from the UI Kit editor (its first message carries a ui_kit workspace) gets the editor's
  # dashboard-side tools; the tool list stays fixed for the run (prompt caching)
  defp ui_kit_run?(run_id) do
    case Store.events(run_id, 0, 1) do
      [%{type: "msg.user", payload: %{"workspace" => %{"kind" => "ui_kit"}}} | _] -> true
      _ -> false
    end
  end

  # 19 §12: a dashboard-side tool call (ui_preview_snapshot, ui_a11y_check): a card the open editor answers with
  # the tool's output (agent.proposals_decide approve + output); like a workspace card it has no action_proposals row
  defp client_card(id, tool, input),
    do: %{
      "proposal_id" => "wsc_" <> Base.encode16(:crypto.strong_rand_bytes(10), case: :lower),
      "kind" => "client",
      "op" => tool,
      "input" => input,
      "risk" => "read",
      "policy" => "card",
      "dry_run" => nil,
      "undo" => "none",
      "call_id" => id,
      "tool" => tool,
      "status" => "pending"
    }

  # 15 §8.2: a workspace_propose card; no action_proposals row (nothing runs on the server when it is accepted), so
  # its id is the run's own and only this run decides it
  defp workspace_card(id, name, change),
    do: %{
      "proposal_id" => "wsp_" <> Base.encode16(:crypto.strong_rand_bytes(10), case: :lower),
      "kind" => "workspace",
      "op" => "workspace.propose",
      "input" => change,
      "risk" => "read",
      "policy" => "card",
      "dry_run" => nil,
      "undo" => "none",
      "call_id" => id,
      "tool" => name,
      "status" => "pending"
    }

  defp waiting(state, events, status, pending, tool_calls) do
    persist(state, events ++ [{"run.status", %{"status" => Atom.to_string(status)}}], %{
      status: status,
      pending: pending,
      tool_calls: tool_calls
    })
  end

  defp result(state, id, n, r) do
    {ref, stored} = {r["result_ref"], r["stored"]}
    results = if ref, do: Map.put(state.results, ref, stored), else: state.results
    evidence = Enum.into(r["evidence"] || [], state.evidence)

    payload =
      r
      |> Map.take(~w(ok content summary ms result_ref stored code evidence blocks image))
      |> Map.merge(%{"call_id" => id, "turn" => n})

    # 07 §5.11: a renderer's result and ui_render draw blocks under the tool card
    blocks =
      for b <- r["blocks"] || [],
          do: {"ui.block", %{"block" => b, "call_id" => id, "turn" => n}}

    {%{state | results: results, evidence: evidence}, [{"tool.result", payload} | blocks],
     %{
       "role" => "tool",
       "tool_call_id" => id,
       "content" => Store.tool_content(r["content"], r["image"])
     }}
  end

  # the answers to a waiting run's pending calls: `payload` (a member message) or `:cancelled`
  defp resolve_pending(nil, _payload), do: {[], []}

  defp resolve_pending(%{"turn" => n} = p, payload) do
    calls = not_applied(p["calls"] || [], payload)

    for {id, r} <- calls ++ answer(p["ask"], payload), reduce: {[], []} do
      {evs, msgs} ->
        payload = Map.merge(r, %{"call_id" => id, "turn" => n, "ms" => 0})

        {evs ++ [{"tool.result", payload}],
         msgs ++ [%{"role" => "tool", "tool_call_id" => id, "content" => r["content"]}]}
    end
  end

  # the undecided cards: withdrawn, and answered not applied
  defp not_applied(calls, payload) do
    open = for c <- calls, c["status"] in [nil, "pending"], do: c
    cancelled = payload == :cancelled

    open
    |> Enum.reject(&(&1["kind"] in ["workspace", "client"]))
    |> Enum.map(& &1["proposal_id"])
    |> Enum.filter(&is_binary/1)
    |> Tools.withdraw(if cancelled, do: "run cancelled", else: "answered by a message")

    content =
      if cancelled,
        do: "not applied: the member cancelled the run",
        else: "not applied: the member replied instead of approving this change"

    for c <- open,
        do:
          {c["call_id"],
           %{
             "ok" => false,
             "content" => content,
             "summary" => "not approved",
             "code" => "not_approved"
           }}
  end

  defp answer(ask, payload) do
    case ask do
      %{"call_id" => id} when payload == :cancelled ->
        [
          {id,
           %{
             "ok" => false,
             "content" => "the member cancelled the run",
             "summary" => "cancelled"
           }}
        ]

      %{"call_id" => id} ->
        [
          {id,
           %{
             "ok" => true,
             "content" => "the member answered: " <> (payload["text"] || ""),
             "summary" => "answered"
           }}
        ]

      _ ->
        []
    end
  end

  # -- approvals (07 §5.7, #111) ------------------------------------------------------------------------------------

  # the member's decision on one pending card; once no card (and no question) is left the run goes on
  defp decide(state, id, decision, opts) do
    pending = state.run.pending || %{}
    calls = pending["calls"] || []
    open = Enum.find(calls, &(&1["proposal_id"] == id and &1["status"] == "pending"))

    with %{} = call <-
           open || {:error, Error.new(:not_found, "no pending change #{inspect(id)} here")},
         :ok <- typed(call, decision, opts[:confirm], state.env),
         {:ok, _} <- record(call, opts.member, state.run.org_id, decision, opts[:note]) do
      {r, undo, status} = outcome(state, call, decision, opts)
      {state, ev, msg} = result(state, call["call_id"], pending["turn"], r)
      calls = Enum.map(calls, &mark(&1, id, status))

      resolved =
        {"proposal.resolved",
         %{
           "proposal_id" => id,
           "call_id" => call["call_id"],
           "status" => status,
           "summary" => r["summary"],
           "ok" => r["ok"],
           "undo_available" => undo != nil,
           "undo_op" => undo && undo["op"],
           "undo_input" => undo && undo["input"],
           "undo_risk" => undo && Tools.undo_risk(undo["op"]),
           "ms" => r["ms"]
         }}

      {:ok, after_decision(append(state, [msg]), ev ++ [resolved], pending, calls)}
    end
  end

  defp record(%{"kind" => k}, _member, _org_id, _decision, _note)
       when k in ["workspace", "client"],
       do: {:ok, nil}

  defp record(call, member, org_id, decision, note),
    do: Tools.decide(member, org_id, call["proposal_id"], decision, note)

  # an accepted workspace change is the dashboard's to apply: the run only learns the answer
  defp outcome(_state, %{"kind" => "workspace", "input" => input}, :approve, _opts) do
    where = if Map.has_key?(input, "state"), do: "builder", else: "editor"

    {%{
       "ok" => true,
       "content" => "accepted: the member put it into the #{where} (nothing was saved or run)",
       "summary" => "accepted",
       "ms" => 0
     }, nil, "applied"}
  end

  # the editor ran a dashboard-side tool: its output is the call's result (a screenshot goes to the model as an image)
  defp outcome(_state, %{"kind" => "client"} = call, :approve, opts) do
    out = opts[:output] || %{}
    text = out |> Map.get(:text, out["text"]) |> to_string() |> String.slice(0, 32_000)
    text = if text == "", do: "done (no output)", else: text
    image = Workspace.image(Map.get(out, :image, out["image"]))
    # models do not see tool-call ids, yet workspace_propose.screenshots names snapshots by them
    text = if image, do: "screenshot #{call["call_id"]}: " <> text, else: text

    r = %{"ok" => true, "content" => text, "summary" => "done", "ms" => 0}
    {if(image, do: Map.put(r, "image", image), else: r), nil, "applied"}
  end

  defp outcome(_state, %{"kind" => "client"}, :reject, opts) do
    note = opts[:note]
    reason = if note in [nil, ""], do: "", else: ": " <> String.slice(note, 0, 500)

    {%{
       "ok" => false,
       "content" => "the editor could not run this tool" <> reason,
       "summary" => "not run",
       "code" => "client_unavailable",
       "ms" => 0
     }, nil, "rejected"}
  end

  defp outcome(state, call, :approve, _opts) do
    {r, undo} = Tools.apply_call(ctx(state, call["call_id"]), call)
    {r, undo, if(r["ok"], do: "applied", else: "failed")}
  end

  defp outcome(_state, _call, :reject, opts), do: {rejected(opts[:note]), nil, "rejected"}

  defp mark(%{"proposal_id" => id} = call, id, status), do: Map.put(call, "status", status)
  defp mark(call, _id, _status), do: call

  defp after_decision(state, events, pending, calls) do
    if pending["ask"] != nil or Enum.any?(calls, &(&1["status"] == "pending")) do
      persist(state, events, %{pending: Map.put(pending, "calls", calls)})
    else
      state =
        persist(state, events ++ [{"run.status", %{"status" => "running"}}], %{
          status: :running,
          pending: nil,
          error: nil,
          completed_at: nil
        })

      send(self(), :step)
      %{state | segment_ms: now_ms(), repeats: %{}}
    end
  end

  # an irreversible change is approved by typing the environment's slug (07 §5.7 I-risk cards)
  defp typed(%{"policy" => "card_typed"}, :approve, confirm, env) do
    if env != nil and confirm == env.slug,
      do: :ok,
      else:
        {:error,
         Error.new(:invalid_input, "type the environment slug to approve this change", %{
           expected: env && env.slug
         })}
  end

  defp typed(_call, _decision, _confirm, _env), do: :ok

  defp rejected(note) do
    reason = if note in [nil, ""], do: "", else: ": " <> String.slice(note, 0, 500)

    %{
      "ok" => false,
      "content" => "not applied: rejected by the member" <> reason,
      "summary" => "rejected",
      "code" => "rejected",
      "ms" => 0
    }
  end

  defp fail(state, %Error{} = e) do
    retryable =
      e.code in [:rate_limited, :upstream_error, :upstream_timeout, :no_healthy_target, :internal]

    error = Map.merge(%{"code" => to_string(e.code), "message" => e.message}, upstream(e.details))
    ev = {"error", Map.put(error, "retryable", retryable)}
    finish(state, :failed, error, [ev])
  end

  # the provider's own error (`Ket.AI.Adapter.upstream_failure/4`, secrets scrubbed) for the panel
  defp upstream(%{upstream_status: s} = d) do
    u =
      for {k, out} <- [
            upstream_code: "code",
            upstream_param: "param",
            upstream_type: "type",
            provider: "provider"
          ],
          is_binary(d[k]),
          into: %{"status" => s},
          do: {out, d[k]}

    %{"upstream" => u}
  end

  defp upstream(_details), do: %{}

  defp finish(state, status, reason, events) do
    payload =
      case reason do
        nil -> %{"status" => Atom.to_string(status)}
        %{"message" => m} -> %{"status" => Atom.to_string(status), "reason" => m}
        r -> %{"status" => Atom.to_string(status), "reason" => r}
      end

    error =
      case reason do
        %{} = e -> e
        nil -> nil
        r -> %{"code" => Atom.to_string(status), "message" => r}
      end

    persist(state, events ++ [{"run.status", payload}], %{
      status: status,
      pending: nil,
      error: error,
      completed_at: DateTime.utc_now()
    })
  end

  defp persist(state, events, changes) do
    {run, stored} = Store.persist(state.run, events, changes)

    if stored != [],
      do:
        Phoenix.PubSub.broadcast(
          Ket.PubSub,
          Ket.Agent.topic(run.id),
          {:agent_events, run.id, stored}
        )

    %{state | run: run}
  end

  @keep_images 4

  @doc false
  # 19 §12: only the latest few tool screenshots travel with each request (size limits, cost); older ones become text
  def recent_images(messages) do
    {msgs, _} =
      messages
      |> Enum.reverse()
      |> Enum.map_reduce(0, fn
        %{"role" => "tool", "content" => [_ | _] = parts} = m, n ->
          {parts, n} = Enum.map_reduce(parts, n, &drop_image/2)
          {%{m | "content" => parts}, n}

        m, n ->
          {m, n}
      end)

    Enum.reverse(msgs)
  end

  defp drop_image(%{"type" => "image_url"}, n) when n >= @keep_images,
    do: {%{"type" => "text", "text" => "[screenshot omitted]"}, n}

  defp drop_image(%{"type" => "image_url"} = part, n), do: {part, n + 1}
  defp drop_image(part, n), do: {part, n}

  defp append(state, msgs), do: %{state | messages: state.messages ++ msgs}

  # -- model message helpers ----------------------------------------------------------------------------------------

  defp text(c) when is_binary(c), do: c

  defp text(parts) when is_list(parts),
    do: Enum.map_join(parts, "", &((is_map(&1) && &1["text"]) || ""))

  defp text(_), do: ""

  defp parse_call(%{"function" => f} = c) do
    id = c["id"] || "call_" <> Integer.to_string(System.unique_integer([:positive]))

    {id, f["name"], args(f["arguments"])}
  end

  defp args(a) when is_map(a), do: a

  # a call whose arguments are not a JSON object reaches the tool as such and fails its input check
  defp args(a) when is_binary(a) do
    case Jason.decode(a) do
      {:ok, %{} = m} -> m
      _ -> %{"$invalid" => String.slice(a, 0, 500)}
    end
  end

  defp args(_a), do: %{}

  defp wire({id, name, args}),
    do: %{
      "id" => id,
      "type" => "function",
      "function" => %{"name" => name, "arguments" => Jason.encode!(args)}
    }

  defp risk(state, name) do
    case state.index[name] do
      %{risk: r} -> Atom.to_string(r)
      _ -> "read"
    end
  end

  defp busy, do: Error.new(:conflict, "the run is working: wait for it or cancel it")
  defp now_ms, do: System.monotonic_time(:millisecond)
end
