defmodule Ket.Agent do
  @moduledoc """
  The dashboard agent (07 §5): runs that call models through Ket's own AI proxy and act through the Op registry.

  #110 builds the run loop: `Ket.Agent.Run` (one GenServer per active run, global name, under
  `Ket.Agent.RunSupervisor`), `Ket.Agent.Store` (`agent_runs`, `agent_events`), `Ket.Agent.Tools` (Ops as tools,
  the run-mode permission model, agent-local tools) and the model modes of `Ket.AI.AgentModels` (Fast / Smart,
  OD-66) called through `Ket.AI.AgentCall` (every model call an `ai_requests` row with `origin='ket_agent'`). The
  #113 adds the natural language → insight fast path (`Ket.Agent.NLQ`, Op `insights.ask`, 07 §5.10) and "explain
  this chart" (`Ket.Agent.Explain`, Op `insights.summarize`, 07 §8.4); both share the `cache/0` Cachex.

  Ops are `agent.runs_create`, `agent.messages_send`, `agent.runs_cancel`, `agent.runs_get`, `agent.runs_list`,
  `agent.runs_update`, `agent.events_list`, `agent.proposals_decide`, `agent.proposals_undo`, `agent.settings_get`
  and `agent.settings_update` (`Ket.Ops.Agent.*`).

  Permission model (07 §5.1, §5.7, OD-73): a run acts as `%Ket.Actor{kind: :agent, id: agr_id, on_behalf_of:
  mem_id}` with the commanding token's scopes, so every tool call is the member's live permissions ∩ those scopes,
  audited as the agent on behalf of the member. Starting a run needs `agent:read`; a mode other than `ask` needs
  `agent:write` too (a viewer gets ask only); `auto` is refused in production environments. A token with R-19
  resource grants cannot start or command runs (its grants would not bind the agent's calls). Two working runs per
  member (07 §5.15).

  Approval cards (#111, 07 §5.7): a change the run mode holds (every write in propose, confirm-marked or
  gate-guarded ones in auto) is an `action_proposals` row (`source: agent`, `run_id`, `call_id`, the Op's dry run
  when it has one); the run waits `awaiting_approval` with the calls in `pending`. `agent.proposals_decide` (the
  run's member in a dashboard session) approves one (applied as the agent with the proposal, its inverse call
  stored for undo; an irreversible one needs the env slug typed) or rejects it with a note; once no card of the turn
  is left the run continues. `agent.proposals_undo` runs the inverse as a new card (`undo_of`) and marks the
  original `undone`. A member message instead of a decision withdraws the open cards ("not applied"). Runs from a
  secret key (`kind='api'`) are not offered yet (the agent actor needs a member).

  Proactive (07 §8.2, §8.3, #115): `Ket.Agent.Anomalies` (hourly scan, `Ket.Agent.Jobs.AnomalyScan`),
  `Ket.Agent.Findings` (the findings inbox, OD-69 notification gate) and `Ket.Agent.Digests` (weekly digest,
  `Ket.Agent.Jobs.Digest`), Ops `findings.*` and `digests.*`.
  """
  use Boundary,
    deps: [
      Ket.AI,
      Ket.Analytics,
      Ket.Actor,
      Ket.Audit,
      Ket.Authz,
      Ket.Crashes,
      Ket.Error,
      Ket.Events,
      Ket.Experiments,
      Ket.Feedback,
      Ket.Groups,
      Ket.ID,
      Ket.Legal,
      Ket.Query,
      Ket.Repo,
      Ket.Scripts,
      Ket.Tenancy,
      Ket.Trace,
      Ket.Types.JSON
    ],
    exports: [AgentEvent, AgentRun, Anomalies, Digest, Digests, Finding, Findings, Store]

  import Cachex.Spec, only: [hook: 1]

  alias Ket.{Actor, Authz, Error}
  alias Ket.Agent.{AgentRun, Run, Store, Workspace}
  alias Ket.Agent.Jobs.{AnomalyScan, Digest}
  alias Ket.AI.{AgentModels, Aliases, Snapshot}

  @cache :ket_agent_cache

  @default_budget 2_000_000
  @max_budget 20_000_000
  @max_active 2

  @doc "The supervision children (every node: a run lives where it was created, 07 §5.1)."
  def child_specs,
    do: [
      {Task.Supervisor, name: Ket.Agent.Tasks},
      Supervisor.child_spec(
        {Cachex,
         [@cache, [hooks: [hook(module: Cachex.Limit.Scheduled, args: {10_000, [], []})]]]},
        id: @cache
      ),
      {DynamicSupervisor, name: Ket.Agent.RunSupervisor, strategy: :one_for_one}
    ]

  @doc "The agent's Cachex (schema digests, chart explanations)."
  def cache, do: @cache

  @doc "Natural language → insight (07 §5.10): `Ket.Agent.NLQ.ask/4`."
  defdelegate ask(actor, target, attrs, opts \\ []), to: Ket.Agent.NLQ

  @doc "The SQL editor's and query builder's inline help (15 §8.1): `Ket.Agent.SQLAssist.assist/4`."
  defdelegate sql_assist(actor, target, attrs, opts \\ []), to: Ket.Agent.SQLAssist, as: :assist

  @doc "The legal helper (22 §17): `Ket.Agent.LegalAssist.assist/5`."
  defdelegate legal_assist(actor, target, env, attrs, opts),
    to: Ket.Agent.LegalAssist,
    as: :assist

  @doc "Explain this chart (07 §8.4): `Ket.Agent.Explain.explain/4`."
  defdelegate explain(actor, target, attrs, opts \\ []), to: Ket.Agent.Explain

  @doc "Oban queues and crontab (`Ket.Jobs`): background agent work, the anomaly scan and the digest sweep."
  def jobs,
    do: [
      queues: [agent: 2],
      crontab: [AnomalyScan.cron(), Digest.cron()]
    ]

  @doc "The PubSub topic of a run's events (07 §5.12)."
  def topic(run_id), do: "agent:" <> run_id

  @doc "The budget limits per run (µUSD): `{default, cap}`."
  def budget, do: {@default_budget, @max_budget}

  # -- commands -------------------------------------------------------------------------------------------------------

  @doc """
  Starts a run in `target`'s environment (07 §5.3). `attrs`: `message` (required), `page_context`, `workspace`
  (the scratch or script open in the dashboard, 08 §13), `mode`
  (`:propose` default), `model_mode` (`:smart` default), `plan_first`, `budget_micros` (≤ $20), `title`.
  """
  @spec start_run(Actor.t(), map(), map()) :: {:ok, AgentRun.t()} | {:error, Error.t()}
  def start_run(actor, target, attrs) do
    mode = attrs[:mode] || :propose
    model_mode = attrs[:model_mode] || :smart

    with {:ok, member_id} <- member(actor),
         :ok <- workspace_ok(attrs),
         :ok <- mode_allowed(actor, target, mode),
         :ok <- admit(member_id),
         {:ok, run} <-
           Store.insert_run(%{
             org_id: target.org_id,
             project_id: target.project_id,
             env_id: target.env_id,
             member_id: member_id,
             kind: :chat,
             status: :running,
             mode: mode,
             plan_first: attrs[:plan_first] == true,
             model_mode: model_mode,
             model_alias: AgentModels.alias_of(Atom.to_string(model_mode)),
             title: attrs[:title] || String.slice(attrs.message, 0, 80),
             node: Atom.to_string(node()),
             budget_micros: min(attrs[:budget_micros] || @default_budget, @max_budget),
             request_id: Ket.Trace.request_id()
           }) do
      # 13 §15.5 `agent_run`: the span that started it links to the run
      Ket.Trace.link("agent_run", run.id)

      {run, _} =
        Store.persist(
          run,
          [{"msg.user", message(attrs)}, {"run.status", %{"status" => "running"}}],
          %{}
        )

      with {:ok, _pid} <- start(run, actor), do: {:ok, run}
    end
  end

  @doc "Sends a member message to a run: a new turn, or the answer to its question / pending calls (07 §5.3)."
  @spec send_message(Actor.t(), map(), String.t(), map()) ::
          {:ok, AgentRun.t()} | {:error, Error.t()}
  def send_message(actor, target, run_id, attrs) do
    with :ok <- workspace_ok(attrs),
         {:ok, run} <- owned(actor, target, run_id, :own),
         {:ok, pid} <- ensure(run, actor) do
      GenServer.call(pid, {:message, message(attrs)}, 30_000)
    end
  end

  @doc "Cancels a run: aborts the model call in flight; pending calls are answered not applied (07 §5.4)."
  @spec cancel(Actor.t(), map(), String.t()) :: {:ok, AgentRun.t()} | {:error, Error.t()}
  def cancel(actor, target, run_id) do
    with {:ok, run} <- owned(actor, target, run_id, :admin), do: cancel_run(run, actor)
  end

  @doc """
  The run's member decides pending card `proposal_id` (07 §5.7, #111): `:approve` applies the change as the agent
  (an irreversible one needs `confirm` = the environment slug), `:reject` answers it with `note`. When no card is
  left the run continues with the results. Only a member in a dashboard session decides.
  """
  @spec decide(Actor.t(), map(), String.t(), String.t(), :approve | :reject, map()) ::
          {:ok, AgentRun.t()} | {:error, Error.t()}
  def decide(actor, target, run_id, proposal_id, decision, opts \\ %{}) do
    with {:ok, run} <- owned(actor, target, run_id, :own),
         {:ok, pid} <- ensure(run, actor) do
      GenServer.call(
        pid,
        {:decide, proposal_id, decision, Map.put(opts, :member, actor)},
        60_000
      )
    end
  end

  @doc """
  Undoes applied card `proposal_id` of the run (its inverse call, 07 §5.7); not while the run is working. A destructive
  or irreversible inverse needs `confirm` = the environment slug.
  """
  @spec undo(Actor.t(), map(), String.t(), String.t(), String.t() | nil) ::
          {:ok, AgentRun.t()} | {:error, Error.t()}
  def undo(actor, target, run_id, proposal_id, confirm \\ nil) do
    with {:ok, run} <- owned(actor, target, run_id, :own),
         {:ok, pid} <- ensure(run, actor) do
      GenServer.call(pid, {:undo, proposal_id, actor, confirm}, 60_000)
    end
  end

  @doc "Renames or shares the run (`title`, `shared`; 07 §5.13 run header). Only its member."
  @spec update(Actor.t(), map(), String.t(), map()) :: {:ok, AgentRun.t()} | {:error, Error.t()}
  def update(actor, target, run_id, attrs) do
    with {:ok, run} <- owned(actor, target, run_id, :own),
         do: Store.update_meta(run, Map.take(attrs, [:title, :shared]))
  end

  defp cancel_run(run, actor) do
    if AgentRun.final?(run.status) do
      {:ok, run}
    else
      with {:ok, pid} <- ensure(run, actor), do: GenServer.call(pid, :cancel, 30_000)
    end
  end

  # -- reads ----------------------------------------------------------------------------------------------------------

  @doc "A run the actor may see: its own, a shared one, or any with `agent:admin`."
  @spec get(Actor.t(), map(), String.t()) :: {:ok, AgentRun.t()} | {:error, Error.t()}
  def get(actor, target, run_id) do
    with {:ok, run} <- visible(actor, target, run_id), do: {:ok, check_alive(run)}
  end

  @doc "The env's runs the actor sees (own and shared; all with `agent:admin`), newest first."
  @spec list(Actor.t(), map(), keyword()) ::
          {:ok, {[AgentRun.t()], String.t() | nil}} | {:error, Error.t()}
  def list(actor, target, opts) do
    with {:ok, member_id} <- member(actor) do
      Store.list(
        target.env_id,
        member_id,
        Keyword.put(opts, :all, Authz.can?(actor, "agent:admin", target))
      )
    end
  end

  @doc "A run's events after `after_seq` (07 §5.12 replay)."
  @spec events(Actor.t(), map(), String.t(), non_neg_integer(), pos_integer()) ::
          {:ok, {AgentRun.t(), [map()]}} | {:error, Error.t()}
  def events(actor, target, run_id, after_seq, limit) do
    with {:ok, run} <- visible(actor, target, run_id),
         do: {:ok, {run, Store.events(run.id, after_seq, limit)}}
  end

  @doc "A stored result of a run (07 §5.11 `GET …/results/:ref`): the values a UiBlock's `resultRef` draws."
  @spec result(Actor.t(), map(), String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def result(actor, target, run_id, ref) do
    with {:ok, run} <- visible(actor, target, run_id) do
      case Map.fetch(Store.results(run.id), ref) do
        {:ok, text} ->
          {:ok, %{run_id: run.id, ref: ref, result: Jason.decode!(text), size: byte_size(text)}}

        :error ->
          {:error, Error.new(:not_found, "no stored result #{inspect(ref)} in this run")}
      end
    end
  end

  # -- settings (Settings → Agent, 07 §5.2) ---------------------------------------------------------------------------

  @doc """
  The env's agent models: `%{"smart" | "fast" | "small" => %{alias, source, provider_id, provider_slug,
  upstream_model, effort, available, error}}`; `source` is `alias` (mapped here) or `default` (OD-66 default).
  """
  @spec settings(String.t()) :: map()
  def settings(env_id) do
    snap = Snapshot.get(env_id)

    for mode <- ["smart", "fast", "small"], into: %{} do
      a = AgentModels.alias_of(mode)
      mapped = match?(%{mapping: %{}}, get_in(snap, [:aliases, a]))

      base = %{
        alias: a,
        source: if(mapped, do: "alias", else: "default"),
        effort: AgentModels.effort(mode)
      }

      view =
        case Snapshot.resolve(snap, a, :sk) do
          {:ok, [t | _]} ->
            Map.merge(base, %{
              provider_id: t.provider.id,
              provider_slug: t.provider.slug,
              upstream_model: t.upstream_model,
              available: true,
              error: nil
            })

          {:error, e} ->
            Map.merge(base, %{
              provider_id: nil,
              provider_slug: nil,
              upstream_model: nil,
              available: false,
              error: e.message
            })
        end

      {mode, view}
    end
  end

  @doc """
  Points the modes in `attrs` (`"smart" | "fast" | "small" => %{provider_id, upstream_model} | nil`) at a model
  in `env_id`: the alias's env mapping (`Ket.AI.Aliases.set_targets/3`); nil goes back to the default.
  """
  @spec update_settings(String.t(), map()) :: :ok | {:error, term()}
  def update_settings(env_id, attrs) do
    Enum.reduce_while(attrs, :ok, fn {mode, value}, :ok ->
      targets =
        case value do
          nil ->
            []

          %{} = v ->
            [%{"provider_id" => v["provider_id"], "upstream_model" => v["upstream_model"]}]
        end

      case Aliases.set_targets(env_id, AgentModels.alias_of(mode), %{"targets" => targets}) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  # -- helpers --------------------------------------------------------------------------------------------------------

  defp message(attrs) do
    base = %{"text" => attrs[:message] || ""}

    base =
      case page_context(attrs[:page_context]) do
        ctx when map_size(ctx) > 0 -> Map.put(base, "page_context", ctx)
        _ -> base
      end

    case attrs[:workspace] do
      %{} = ws -> Map.put(base, "workspace", ws |> Jason.encode!() |> Jason.decode!())
      _ -> base
    end
  end

  @workspace_max 262_144

  # the scratch or script the member works on (08 §13 agent helpers), sent with the message as text the model reads
  defp workspace_ok(%{workspace: %{} = ws}) do
    {image, rest} = Map.pop(ws, :site_image)

    cond do
      byte_size(Jason.encode!(rest)) > @workspace_max ->
        {:error,
         Error.new(:invalid_input, "workspace is over #{div(@workspace_max, 1024)} KiB", %{
           field: "workspace"
         })}

      # 19 §12: the customer's site screenshot is counted on its own (up to 2 MB)
      image != nil and Workspace.image(image) == nil ->
        {:error,
         Error.new(
           :invalid_input,
           "workspace.site_image must be a PNG, JPEG or WebP data URL of at most 2 MB",
           %{field: "workspace.site_image"}
         )}

      true ->
        :ok
    end
  end

  defp workspace_ok(_attrs), do: :ok

  @context_keys ~w(route entity_type entity_id time_range selection)
  @context_max 4_000

  # the page context goes to the model: only its known keys, and none when it is oversized (07 §5.6)
  defp page_context(%{} = ctx) do
    ctx = for {k, v} <- ctx, (k = to_string(k)) in @context_keys, into: %{}, do: {k, v}
    if byte_size(Jason.encode!(ctx)) > @context_max, do: %{}, else: ctx
  end

  defp page_context(_ctx), do: %{}

  # the member behind the token; R-19 grants cannot be carried by the agent actor, so such tokens are refused
  defp member(%Actor{grants: g}) when g != :all,
    do: {:error, Error.new(:forbidden, "a token with resource grants cannot run the agent")}

  defp member(%Actor{kind: :member, id: id}) when is_binary(id), do: {:ok, id}
  defp member(%Actor{kind: :mcp, on_behalf_of: id}) when is_binary(id), do: {:ok, id}

  defp member(_actor),
    do:
      {:error,
       Error.new(:forbidden, "agent runs need a member: a dashboard session, PAT or MCP token")}

  defp mode_allowed(_actor, _target, :ask), do: :ok

  defp mode_allowed(actor, target, mode) do
    cond do
      not Authz.can?(actor, "agent:write", target) ->
        {:error,
         Error.new(:forbidden, "mode #{mode} needs agent:write; use mode ask", %{
           permission: "agent:write"
         })}

      mode == :auto and not Ket.Tenancy.env_behaviour?(target.env, "agent_auto_mode") ->
        {:error, Error.new(:invalid_input, "auto mode is turned off in this environment")}

      true ->
        :ok
    end
  end

  defp admit(member_id) do
    if Store.active(member_id) >= @max_active,
      do:
        {:error,
         Error.new(
           :rate_limited,
           "#{@max_active} agent runs are already working; wait or cancel one"
         )},
      else: :ok
  end

  defp visible(actor, target, run_id) do
    with {:ok, member_id} <- member(actor),
         %AgentRun{env_id: env_id} = run when env_id == target.env_id <- Store.get(run_id),
         true <-
           run.member_id == member_id or run.shared or Authz.can?(actor, "agent:admin", target) do
      {:ok, run}
    else
      {:error, _} = e -> e
      _ -> {:error, Error.new(:not_found, "no agent run #{inspect(run_id)} here")}
    end
  end

  # commands: the run's own member, or an agent admin (cancel only: a message acts with the owner's permissions)
  defp owned(actor, target, run_id, who) do
    with {:ok, run} <- visible(actor, target, run_id),
         {:ok, member_id} <- member(actor) do
      if run.member_id == member_id or
           (who == :admin and Authz.can?(actor, "agent:admin", target)),
         do: {:ok, run},
         else: {:error, Error.new(:forbidden, "only the run's member can command it")}
    end
  end

  # the agent actor (07 §5.1): the member's live permissions ∩ the commanding token's scopes
  defp agent_actor(run, %Actor{} = commander),
    do: %Actor{
      kind: :agent,
      id: run.id,
      org_id: run.org_id,
      on_behalf_of: run.member_id,
      scopes: commander.scopes,
      env_ids: commander.env_ids
    }

  defp start(run, commander) do
    case DynamicSupervisor.start_child(
           Ket.Agent.RunSupervisor,
           {Run, {run, actor: agent_actor(run, commander)}}
         ) do
      {:ok, pid} ->
        {:ok, pid}

      {:error, {:already_started, pid}} ->
        {:ok, pid}

      {:error, reason} ->
        {:error,
         Error.new(:unavailable, "the agent run could not start: #{inspect(reason, limit: 3)}")}
    end
  end

  # a waiting or finished run whose process exited is rehydrated; a `running` one died mid-step (07 §5.1)
  defp ensure(run, commander) do
    case :global.whereis_name({Run, run.id}) do
      pid when is_pid(pid) -> {:ok, pid}
      :undefined -> run |> check_alive() |> start(commander)
    end
  end

  defp check_alive(%AgentRun{status: :running} = run) do
    if :global.whereis_name({Run, run.id}) == :undefined do
      {run, _} =
        Store.persist(
          run,
          [{"run.status", %{"status" => "interrupted", "reason" => "the run's node stopped"}}],
          %{
            status: :interrupted,
            completed_at: DateTime.utc_now()
          }
        )

      run
    else
      run
    end
  end

  defp check_alive(run), do: run
end
