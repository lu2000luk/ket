defmodule Ket.Policies do
  @moduledoc """
  Behavior policies (05 §8.6, R-16): per-user personalization of candidate flags by behavior vectors. A policy
  (`pol_`, env level, `Ket.Policies.Policy`) holds a checked definition (`Ket.Policies.Definition`: the space,
  candidate flags and variants, weighted targets, explore/holdout shares, `delta_source`, …); each fit
  (`fit/3`, `Ket.Policies.Fit`) writes a `Ket.Policies.Model` (`plm_`) with the per-dimension delta vector of
  every candidate variant against its flag's control.

  Lifecycle: `draft` on create; `start/3` makes it `learning` (`active` when the current model is ready); `learning`
  and `active` follow the latest usable fit (`active` once a variant is exploitable); `pause/3` and `halt/3` stop
  personalization (every user gets the rule's fallback; `halt_reason` records why), `resume/3` returns to
  `learning`/`active`. A fit whose explore arm fails the SRM check is stored but not used (the policy keeps its
  `current_model`). Each fit also computes the targets (`Ket.Policies.Targets`) and the scorers
  (`Ket.Policies.Score`, 05 §8.6.2).

  Serving (05 §8.6.4): a `policy` rule on a candidate flag (`flags.update`; `Ket.Flags.Store` validates it) is
  evaluated at step 7p from the policy's serving state in the flag payload; every change of that state (status,
  shares, exclude, the assignment model) calls `Ket.Flags.Store.refresh/1`. Assignments (`assign/3`,
  `Ket.Policies.Assign`; `Ket.Policies.Jobs.Assign` after each fit of an active policy and hourly for newly
  scored users) write `policy_assignments` and, for changed users only, `$policy.<key>` in the User Store.
  `assignment/3`, `explain/3` and `preview/3` read them back.

  Evaluation and guardrails (05 §8.6.5): `start/3` and `resume/3` (re)start the policy's experiment
  (`Ket.Experiments.run_policy_experiment/2`: arms holdout / explore / policy on the primary flag, `$policy_distance`
  plus the owner's metrics); a share change restarts it. `check/3` (hourly from `Ket.Policies.Jobs.Guard`, and
  `policies.check`) analyzes it and halts the policy on harm: SRM, a breached guardrail of the policy arm, or the
  policy arm worse than the comparison arm (holdout, else explore) on the primary metric (one-sided, sequential).
  Every halt fires the webhook `policy.halted`. `results/2` reads the latest analysis.

  Hooks (03 §6.2): a fit resolves `script` targets through `policies.target:<key>`; an assignment run hands each
  batch of up to 1000 changed users to `policies.decide:<key>` before their User Store write (overrides are
  validated against the candidates and caps). The runner is `config :ket, Ket.Policies, hooks: mod` (default
  `Ket.Scripts.Dispatch`: `handlers/2`, `run_job/4`).

  Fits: on demand (`policies.fit`, queued or waited) and daily (`Ket.Policies.Jobs.Fit`, 03:53 UTC) for
  `learning` and `active` policies with `refit: "daily"`. Deltas above 1 MB are stored in `Ket.Storage` (the row
  holds the reference); a model above 20 MB fails the fit (B7).

  ClickHouse: `opts` `:conn`, `:database`, `:canon_fn`, else `config :ket, Ket.Policies, ch:, database:,
  canon_fn:` (tests), else `:batch` and the `KET_CH_URL` database.
  """
  use Boundary,
    deps: [
      Ket.Analytics,
      Ket.Audit,
      Ket.Behavior,
      Ket.Actor,
      Ket.Error,
      Ket.Experiments,
      Ket.Flags,
      Ket.ID,
      Ket.Query,
      Ket.Repo,
      Ket.Scripts,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.UserKV,
      Ket.Webhooks
    ],
    exports: [Assign, Definition, Deltas, Fit, Model, Policy, Score, Scorers, SQL, Targets]

  import Ecto.Query, only: [from: 2, lock: 2]

  require Logger

  alias Ket.{Actor, Behavior, Error, Experiments, Repo, Tenancy, UserKV}
  alias Ket.Flags.{Hash, Snapshot}
  alias Ket.Flags.Store, as: Flags
  alias Ket.Policies.{Assign, Definition, Fit, Model, Policy, Score, Targets}
  alias Ket.Policies.Jobs.Assign, as: AssignJob
  alias Ket.Policies.Jobs.Fit, as: Job
  alias Ket.Policies.Jobs.Guard, as: GuardJob
  alias Ket.Query.Ctx

  @inline_max 1_000_000
  @model_max 20_000_000
  @patch_fields [:explore_bp, :holdout_bp, :delta_source, :min_margin_z, :caps]
  @system %Actor{kind: :system, id: "system"}
  @badge "possibly biased (observational)"

  @doc """
  This context's `Ket.Jobs` contribution: the daily fit cron, the hourly assignment cron and the hourly guardrail
  checks (queue `rollups`, from `Ket.Behavior`).
  """
  def jobs, do: [crontab: Job.cron() ++ AssignJob.cron() ++ GuardJob.cron()]

  @doc "The badge of a model fitted with observational data (05 §8.6.3)."
  @spec badge(boolean()) :: String.t() | nil
  def badge(biased), do: if(biased, do: @badge)

  # ---- policies ----

  @doc "Creates a draft policy: `key`, `name`, `definition` (space and flags resolved against the env)."
  @spec create(String.t(), map) :: {:ok, Policy.t()} | {:error, Error.t()}
  def create(env_id, attrs) do
    with {:ok, env} <- env(env_id),
         {:ok, d} <- Definition.check(attrs[:definition]),
         {:ok, d} <- resolve(env, d) do
      %Policy{
        project_id: env.project_id,
        env_id: env.id,
        status: :draft,
        salt: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      }
      |> Policy.changeset(%{key: attrs[:key], name: attrs[:name], definition: d})
      |> Repo.insert()
      |> result()
    end
  end

  @doc """
  Updates a policy. `attrs`: `name`, `definition` (replaces it), and patches over the current definition:
  `preset` (its shares and `min_margin_z`), `explore_bp`, `holdout_bp`, `delta_source`, `min_margin_z`, `caps`,
  `target_weights` (`%{target key => weight}`). The key and salt are fixed.
  """
  @spec update(String.t(), String.t(), map) :: {:ok, Policy.t()} | {:error, Error.t()}
  def update(env_id, ref, attrs) do
    # the patch merges into the row read under its lock: concurrent updates of one policy serialize
    Repo.transact_write(fn ->
      with {:ok, env} <- env(env_id),
           {:ok, p} <- get(env.id, ref, lock: true),
           {:ok, merged} <- patch(attrs[:definition] || p.definition, attrs),
           {:ok, d} <- Definition.check(merged),
           {:ok, d} <- resolve(env, d),
           {:ok, p2} <- save(p, Policy.changeset(p, update_changes(d, attrs)), d != p.definition),
           :ok <- rearm(p, p2),
           do: {:ok, p2}
    end)
  end

  defp update_changes(d, %{name: name}) when not is_nil(name), do: %{definition: d, name: name}
  defp update_changes(d, _attrs), do: %{definition: d}

  # new shares move users between arms: the running experiment restarts with the new arms (05 §8.6.5)
  defp rearm(old, new) do
    shares =
      &{&1.definition["holdout_bp"], &1.definition["explore_bp"],
       hd(&1.definition["candidates"])["flag"]}

    if new.status in [:learning, :active] and new.experiment_id != nil and
         shares.(old) != shares.(new) do
      with {:ok, _} <- run_experiment(new, %{}), do: :ok
    else
      :ok
    end
  end

  defp patch(d, attrs) do
    d = Map.new(d, fn {k, v} -> {to_string(k), v} end)

    d =
      case attrs[:preset] do
        nil -> d
        name -> Map.merge(d, Definition.presets()[name] || %{"preset" => name})
      end

    d =
      Enum.reduce(@patch_fields, d, fn f, d ->
        case Map.fetch(attrs, f) do
          {:ok, v} when not is_nil(v) -> Map.put(d, to_string(f), v)
          _ -> d
        end
      end)

    reweigh(d, attrs[:target_weights])
  end

  defp reweigh(d, nil), do: {:ok, d}

  defp reweigh(d, weights) when is_map(weights) do
    weights = Map.new(weights, fn {k, v} -> {to_string(k), v} end)
    targets = d["targets"] || []
    keys = Enum.map(targets, &(&1["key"] || &1[:key]))

    case Map.keys(weights) -- keys do
      [] ->
        {:ok, Map.put(d, "targets", Enum.map(targets, &reweigh_one(&1, weights)))}

      [k | _] ->
        {:error,
         Error.new(:invalid_input, "the policy has no target #{inspect(k)}", %{
           path: "target_weights"
         })}
    end
  end

  defp reweigh_one(t, weights) do
    t = Map.new(t, fn {k, v} -> {to_string(k), v} end)
    Map.put(t, "weight", Map.get(weights, t["key"], t["weight"]))
  end

  # the space by id or key (stored as its bsp_ id); each candidate flag exists in the env, is not a branch flag
  # and has the listed variants; the control defaults to the flag's off variant when listed, else the first
  defp resolve(env, d) do
    with {:ok, space} <- space(env.project_id, d["space"]),
         {:ok, cands} <- candidates(env.id, d["candidates"]) do
      {:ok, %{d | "space" => space.id, "candidates" => cands}}
    end
  end

  defp space(project_id, ref) do
    case Behavior.get(project_id, ref) do
      {:ok, s} ->
        {:ok, s}

      _ ->
        {:error,
         Error.new(:invalid_input, "behavior space #{inspect(ref)} not found", %{path: "space"})}
    end
  end

  defp candidates(env_id, cands) do
    cands
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {c, i}, {:ok, acc} ->
      case candidate(env_id, c, "candidates/#{i}") do
        {:ok, c} -> {:cont, {:ok, acc ++ [c]}}
        error -> {:halt, error}
      end
    end)
  end

  defp candidate(env_id, c, path) do
    case Flags.get(env_id, c["flag"]) do
      {:ok, f} ->
        keys = Enum.map(f.variants || [], & &1["key"])

        cond do
          f.value_type == :branch ->
            bad("branch flags cannot be policy candidates", path <> "/flag")

          (missing = c["variants"] -- keys) != [] ->
            bad("flag #{f.key} has no variant #{inspect(hd(missing))}", path <> "/variants")

          true ->
            {:ok, Map.put(c, "control", c["control"] || default_control(f, c["variants"]))}
        end

      _ ->
        bad("flag #{inspect(c["flag"])} not found in this environment", path <> "/flag")
    end
  end

  defp default_control(f, variants),
    do: if(f.off_variant in variants, do: f.off_variant, else: hd(variants))

  @doc "Soft-deletes a policy (its models stay readable by id until the policy row is purged)."
  @spec delete(String.t(), String.t()) :: {:ok, Policy.t()} | {:error, Error.t()}
  def delete(env_id, ref) do
    with {:ok, p} <- get(env_id, ref),
         {:ok, p2} <- write(p, Ecto.Changeset.change(p, deleted_at: DateTime.utc_now()), true) do
      if p.experiment_id,
        do: Experiments.stop_policy_experiment(p.env_id, p.experiment_id, "policy_deleted")

      {:ok, p2}
    end
  end

  # ---- lifecycle (05 §8.6.5) ----

  @doc """
  Starts a draft (or stopped) policy: `learning`, or `active` when its current model is ready, and (re)starts its
  experiment (05 §8.6.5). `attrs`: `primary_metric`, `secondary_metrics`, `guardrail_metrics` (metric ids or keys)
  for the experiment; unset keeps the experiment's (first start: `$policy_distance` is the primary).
  """
  @spec start(String.t(), String.t(), map()) :: {:ok, Policy.t()} | {:error, Error.t()}
  def start(env_id, ref, attrs \\ %{}),
    do: go(env_id, ref, [:draft, :paused, :halted], "start", attrs)

  @doc "Pauses a learning or active policy: every user gets the rule's fallback until `resume/3`."
  @spec pause(String.t(), String.t(), map()) :: {:ok, Policy.t()} | {:error, Error.t()}
  def pause(env_id, ref, _attrs \\ %{}) do
    with {:ok, p} <- get(env_id, ref),
         :ok <- from(p, [:learning, :active], "pause"),
         do: move(p, %{status: :paused})
  end

  @doc """
  Resumes a paused or halted policy (`learning` or `active` by its current model); its experiment restarts (the
  data before, harm included, is not carried over). `attrs` as `start/3`.
  """
  @spec resume(String.t(), String.t(), map()) :: {:ok, Policy.t()} | {:error, Error.t()}
  def resume(env_id, ref, attrs \\ %{}), do: go(env_id, ref, [:paused, :halted], "resume", attrs)

  # start and resume: the experiment's window starts with serving, in the same transaction as the status; the row
  # is locked so a concurrent update cannot leave the experiment with stale shares
  defp go(env_id, ref, allowed, verb, attrs) do
    Repo.transact_write(fn ->
      with {:ok, p} <- get(env_id, ref, lock: true),
           :ok <- from(p, allowed, verb),
           {:ok, e} <- run_experiment(p, attrs) do
        changes = %{status: serving_status(p), halt_reason: nil, experiment_id: e.id}
        save(p, Ecto.Changeset.change(p, changes), true)
      end
    end)
    |> assign_if_active()
  end

  defp run_experiment(p, attrs) do
    d = p.definition

    Experiments.run_policy_experiment(p.env_id, %{
      policy_id: p.id,
      key: p.key,
      name: p.name,
      flag: hd(d["candidates"])["flag"],
      holdout_bp: d["holdout_bp"],
      explore_bp: d["explore_bp"],
      experiment_id: p.experiment_id,
      primary_metric: attrs[:primary_metric],
      secondary_metrics: attrs[:secondary_metrics],
      guardrail_metrics: attrs[:guardrail_metrics]
    })
  end

  # a policy that lands on active serves only after an assignment run: queue one now, not at the next :47
  defp assign_if_active({:ok, %Policy{status: :active} = p}) do
    enqueue_assign(p, if(p.assigned_model == p.current_model, do: :incremental, else: :full))
    {:ok, p}
  end

  defp assign_if_active(res), do: res

  @doc """
  Halts a policy: every user gets the fallback; `attrs` `reason` (default `manual`; the guardrails: `srm`,
  `guardrail`, `primary_metric`), `note`, `breached`, `srm` go to `halt_reason` with the time and the experiment.
  Fires the webhook `policy.halted` as `attrs[:actor]` (default the system) in the same transaction.
  """
  @spec halt(String.t(), String.t(), map()) :: {:ok, Policy.t()} | {:error, Error.t()}
  def halt(env_id, ref, attrs \\ %{}) do
    with {:ok, p} <- get(env_id, ref),
         :ok <- from(p, [:learning, :active, :paused], "halt") do
      why =
        %{
          "reason" => attrs[:reason] || "manual",
          "note" => attrs[:note],
          "breached" => attrs[:breached],
          "srm" => attrs[:srm],
          "experiment_id" => p.experiment_id,
          "at" => DateTime.to_iso8601(DateTime.utc_now())
        }
        |> Map.reject(fn {_, v} -> is_nil(v) end)

      Repo.transact_write(fn -> save_halt(p, why, attrs) end)
    end
  end

  defp save_halt(p, why, attrs) do
    with {:ok, p2} <- save(p, Ecto.Changeset.change(p, status: :halted, halt_reason: why), true) do
      Ket.Webhooks.enqueue("policy.halted", p.env_id, attrs[:actor] || @system, %{
        policy_id: p.id,
        key: p.key,
        previous_status: to_string(p.status),
        reason: why["reason"],
        halt_reason: why,
        experiment_id: p.experiment_id
      })

      # an Op halt is audited by Ket.Ops; a guardrail halt of the guard job is audited here
      if is_nil(attrs[:actor]), do: audit_halt(p2, why)

      {:ok, p2}
    end
  end

  defp audit_halt(p, why) do
    prj = Tenancy.get_project(p.project_id)

    {:ok, _} =
      Ket.Audit.record(%{
        org_id: prj.org_id,
        project_id: prj.id,
        env_id: p.env_id,
        actor_kind: "system",
        actor_id: "system",
        op: "policies.halt",
        resource_type: "policies",
        resource_id: p.id,
        changes: %{"status" => "halted", "halt_reason" => why}
      })
  end

  # ---- evaluation and guardrails (05 §8.6.5) ----

  @doc """
  Analyzes the policy's experiment now and applies the guardrails: halts the policy (`halt/3`, `policy.halted`) on
  an SRM failure (`srm`), a breached guardrail of the `policy` arm (`guardrail`; `primary_metric` when it is the
  primary metric, tested one-sided like a guardrail). `opts`: `force` (default true: skip the experiment's
  1/min limit), the ClickHouse options. `{:ok, %{policy, experiment_id, result, halted}}`; `conflict` unless the
  policy is learning or active with an experiment.
  """
  @spec check(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def check(env_id, ref, opts \\ []) do
    with {:ok, p} <- get(env_id, ref),
         :ok <- checkable(p),
         {:ok, ctx} <- ctx(p.env_id, opts),
         window = guard_window(p),
         {:ok, r} <-
           Experiments.analyze(p.env_id, p.experiment_id,
             policy: window,
             force: opts[:force] != false,
             conn: ctx.conn,
             database: ctx.database,
             canon_fn: ctx.canon_fn
           ),
         do: apply_harm(p, r, harm(r.result))
  end

  defp apply_harm(p, r, nil),
    do: {:ok, %{policy: p, experiment_id: p.experiment_id, result: r, halted: false}}

  defp apply_harm(p, r, why) do
    Logger.warning("policy #{p.id}: halted by its guardrails (#{why.reason})")

    with {:ok, p2} <- halt(p.env_id, p.id, why),
         do: {:ok, %{policy: p2, experiment_id: p.experiment_id, result: r, halted: true}}
  end

  defp checkable(%Policy{status: s, experiment_id: e})
       when s in [:learning, :active] and e != nil,
       do: :ok

  defp checkable(p),
    do:
      {:error,
       Error.new(:conflict, "only a learning or active policy's experiment is checked", %{
         status: to_string(p.status)
       })}

  # the primary flag's rules serving this policy, and the current model's target distance
  defp guard_window(p) do
    flag = hd(p.definition["candidates"])["flag"]

    rules =
      case Flags.get(p.env_id, flag) do
        {:ok, f} ->
          for %{"id" => id, "policy" => %{"id" => pid}} <- f.rules || [], pid == p.id, do: id

        _ ->
          []
      end

    %{rules: rules, distance: distance(p)}
  end

  defp distance(%Policy{current_model: nil}), do: nil

  defp distance(p) do
    case Repo.get_by(Model, policy_id: p.id, version: p.current_model) do
      %Model{diagnostics: %{"scoring" => meta}} = m ->
        Map.merge(Score.distance(meta), %{
          space: uuid(p.definition["space"], "bsp"),
          model_version: m.space_model_version
        })

      _ ->
        nil
    end
  end

  # SRM first (nothing else is trustworthy then), then the policy arm's harm on a guardrail or the primary metric
  defp harm(res) do
    srm = field(res, :srm) || %{}

    breached =
      for b <- field(field(res, :guardrails), :breached) || [],
          field(b, :variant) == "policy",
          do: b

    primary_id = primary_metric(res)

    cond do
      field(srm, :ok) == false ->
        %{reason: "srm", srm: %{"p" => field(srm, :p)}}

      breached != [] ->
        keys = Enum.map(breached, &%{"metric" => field(&1, :metric), "key" => field(&1, :key)})

        reason =
          if Enum.any?(breached, &(field(&1, :metric) == primary_id)),
            do: "primary_metric",
            else: "guardrail"

        %{reason: reason, breached: keys}

      true ->
        nil
    end
  end

  defp primary_metric(res) do
    primary = Enum.find(field(res, :metrics) || [], &(field(&1, :role) == "primary"))
    primary && field(primary, :metric)
  end

  defp field(m, k) when is_map(m), do: Map.get(m, k, Map.get(m, to_string(k)))
  defp field(_m, _k), do: nil

  @doc """
  The policy's evaluation (`policies.results`): `%{policy, experiment, readout, result}` from the latest analysis
  of its experiment's current window (nil before the first start or the first analysis).
  """
  @spec results(String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def results(env_id, ref) do
    with {:ok, p} <- get(env_id, ref) do
      model = p.current_model && Repo.get_by(Model, policy_id: p.id, version: p.current_model)
      biased = (model && model.biased) || false

      case p.experiment_id && Experiments.get(p.env_id, p.experiment_id) do
        {:ok, e} ->
          {:ok, readout} = Experiments.readout(p.env_id, e.id)
          latest = if readout.computed_at, do: Experiments.latest_result(e.id)
          {:ok, %{policy: p, experiment: e, readout: readout, result: latest, biased: biased}}

        _ ->
          {:ok, %{policy: p, experiment: nil, readout: nil, result: nil, biased: biased}}
      end
    end
  end

  @doc "Queues a guardrail check of every learning or active policy with an experiment (the hourly cron)."
  @spec enqueue_check_due() :: :ok
  def enqueue_check_due do
    for p <-
          Repo.all(
            from p in Policy,
              where:
                is_nil(p.deleted_at) and p.status in [:learning, :active] and
                  not is_nil(p.experiment_id)
          ),
        do: {:ok, _} = Oban.insert(GuardJob.new(%{policy_id: p.id}))

    :ok
  end

  @doc false
  # the job: a policy by id, any env; a policy no longer checkable is done
  def check_job(policy_id) do
    case Repo.get(Policy, policy_id) do
      %Policy{deleted_at: nil, status: s, experiment_id: e} = p
      when s in [:learning, :active] and e != nil ->
        check(p.env_id, p.id)

      _ ->
        {:ok, :gone}
    end
  end

  defp from(p, allowed, verb) do
    if p.status in allowed,
      do: :ok,
      else:
        {:error,
         Error.new(:conflict, "cannot #{verb} a #{p.status} policy", %{
           status: to_string(p.status)
         })}
  end

  defp serving_status(p) do
    case p.current_model && Repo.get_by(Model, policy_id: p.id, version: p.current_model) do
      %Model{diagnostics: %{"state" => "ready"}} -> :active
      _ -> :learning
    end
  end

  defp move(p, changes), do: write(p, Ecto.Changeset.change(p, changes), true)

  # a write that changes the serving state rebuilds the env's flag payload after its commit
  defp write(p, changeset, refresh?),
    do: Repo.transact_write(fn -> save(p, changeset, refresh?) end)

  defp save(p, changeset, refresh?) do
    with {:ok, p2} <- changeset |> Repo.update() |> result() do
      if refresh?, do: Flags.refresh(p.env_id)
      {:ok, p2}
    end
  end

  @doc "A live policy of the env by `pol_` id or key."
  @spec get(String.t(), String.t()) :: {:ok, Policy.t()} | {:error, Error.t()}
  def get(env_id, "pol_" <> _ = id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Policy.__schema__(:type, :id), id),
         %Policy{} = p <- Repo.one(from p in live(env_id), where: p.id == ^id) do
      {:ok, p}
    else
      _ -> not_found()
    end
  end

  def get(env_id, key) when is_binary(key) do
    case Repo.one(from p in live(env_id), where: p.key == ^key) do
      nil -> not_found()
      p -> {:ok, p}
    end
  end

  def get(_env_id, _), do: not_found()

  @doc "`get/2`; `lock: true` re-reads the row `FOR UPDATE` on Postgres (inside a write transaction)."
  @spec get(String.t(), String.t(), keyword()) :: {:ok, Policy.t()} | {:error, Error.t()}
  def get(env_id, ref, opts) do
    with {:ok, p} <- get(env_id, ref) do
      if opts[:lock], do: {:ok, fresh(p)}, else: {:ok, p}
    end
  end

  # SQLite: the IMMEDIATE write transaction already serializes, a plain re-read is current
  defp fresh(%Policy{id: id}) do
    q = from(x in Policy, where: x.id == ^id)
    Repo.one!(if Repo.dialect() == :postgres, do: lock(q, "FOR UPDATE"), else: q)
  end

  @doc """
  One page of the env's policies, oldest first, and the count of matches (`Ket.Repo.Page.counted/4`): `opts`
  `limit`, `after`, `status`, `q` (key or name).
  """
  @spec page(String.t(), keyword()) ::
          {:ok, {[Policy.t()], String.t() | nil, non_neg_integer()}} | {:error, Error.t()}
  def page(env_id, opts) do
    q = live(env_id)
    q = if opts[:status], do: from(p in q, where: p.status == ^opts[:status]), else: q

    q
    |> Repo.Page.search([:key, :name], opts[:q])
    |> Repo.Page.counted([asc: :inserted_at, asc: :id], opts[:limit], opts[:after])
  end

  defp live(env_id), do: from(p in Policy, where: p.env_id == ^env_id and is_nil(p.deleted_at))

  @doc "The control variant of each candidate flag: `%{flag => variant}`."
  @spec controls(Policy.t() | map()) :: %{String.t() => String.t()}
  def controls(%Policy{definition: d}), do: controls(d)

  def controls(d),
    do: Map.new(d["candidates"], &{&1["flag"], &1["control"] || hd(&1["variants"])})

  # ---- fits ----

  @doc """
  Fits the policy's deltas now and stores the model (`compute_fit/3` then `save_fit/1`). `opts`: `today`, the
  `Ket.Policies.Fit.defaults/0` thresholds, the ClickHouse options.
  """
  @spec fit(String.t(), String.t(), keyword()) :: {:ok, Model.t()} | {:error, Error.t()}
  def fit(env_id, ref, opts \\ []) do
    with {:ok, c} <- compute_fit(env_id, ref, opts), do: save_fit(c)
  end

  @doc "The ClickHouse and estimator part of a fit (no app DB writes): `%{policy, attrs, now}`."
  @spec compute_fit(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def compute_fit(env_id, ref, opts \\ []) do
    with {:ok, p} <- get(env_id, ref),
         {:ok, model} <- space_model(p),
         {:ok, ctx} <- ctx(p.env_id, opts),
         {:ok, attrs} <- Fit.run(p.definition, controls(p), model, ctx, opts),
         {:ok, attrs} <- scoring(p, model, ctx, attrs, opts) do
      {:ok, %{policy: p, attrs: attrs, now: DateTime.utc_now()}}
    end
  end

  # 05 §8.6.2: the targets in the model's units and the linear scorers (none for a blocked model)
  defp scoring(_p, _model, _ctx, %{diagnostics: %{"state" => "blocked"}} = attrs, _opts),
    do: {:ok, attrs}

  defp scoring(p, model, ctx, attrs, opts) do
    opts = Keyword.put(opts, :script, script_target(p, opts))

    with {:ok, targets, seeds} <- Targets.compute(p.definition, model, ctx, opts) do
      dims = model.stats["dim_names"] || []
      {scorers, meta} = Score.build(p.definition, controls(p), attrs.deltas, dims, targets, seeds)
      {:ok, %{attrs | scorers: scorers, diagnostics: Map.put(attrs.diagnostics, "scoring", meta)}}
    end
  end

  # `script` targets: the policies.target:<key> hook (always durable: retried with the fit; on the fit's last attempt,
  # or outside a job, a failure keeps the target the current model used)
  defp script_target(p, opts) do
    if Enum.any?(p.definition["targets"], &(&1["kind"] == "script")),
      do: script_target_fun(p, opts, hooks(opts), previous_targets(p))
  end

  defp script_target_fun(p, opts, hooks, prev) do
    # one fit job (its retries included) shares the bridge idempotency key; outside a job, one per day
    run =
      if opts[:fit_id],
        do: "job#{opts[:fit_id]}",
        else: Date.to_iso8601(opts[:today] || Date.utc_today())

    fn t, dims ->
      ctx = fn ->
        %{
          user: nil,
          policy: %{key: p.key, target: t["key"], dims: dims},
          invocation: %{attempt: opts[:attempt] || 1}
        }
      end

      trigger = "policy-target:#{p.id}:#{t["key"]}:#{run}"

      p.env_id
      |> hooks.run_job("policies.target:" <> p.key, ctx, trigger_id: trigger)
      |> target_result(opts, prev[t["key"]])
    end
  end

  defp target_result(:none, _opts, _prev), do: :none
  defp target_result({:ok, %{results: [r | _]}}, _opts, _prev), do: {:ok, r}
  defp target_result({:ok, _}, _opts, _prev), do: {:ok, nil}

  defp target_result({:error, e}, opts, prev),
    do: if(opts[:last_attempt] == false, do: {:error, e}, else: {:stale, prev})

  defp previous_targets(%Policy{current_model: nil}), do: %{}

  defp previous_targets(p) do
    case Repo.get_by(Model, policy_id: p.id, version: p.current_model) do
      %Model{diagnostics: %{"scoring" => %{"targets" => ts}}} when is_list(ts) ->
        Map.new(ts, &{&1["key"], &1})

      _ ->
        %{}
    end
  end

  defp hooks(opts),
    do: opts[:hooks] || Application.get_env(:ket, __MODULE__, [])[:hooks] || Ket.Scripts.Dispatch

  defp space_model(p) do
    space = p.definition["space"]

    with %{model_version: v} when is_integer(v) <- Behavior.state(p.env_id, space),
         %Behavior.Model{} = m <- Behavior.model(space, p.env_id, v) do
      {:ok, m}
    else
      _ ->
        {:error,
         Error.new(
           :conflict,
           "the behavior space has no computed model in this environment yet",
           %{
             space: space
           }
         )}
    end
  end

  @doc """
  Stores a `compute_fit/3` result as the policy's next model version and moves the policy: a usable model
  (not SRM-blocked) becomes `current_model`, and a `learning`/`active` policy follows its state.
  """
  @spec save_fit(map()) :: {:ok, Model.t()} | {:error, Error.t()}
  def save_fit(%{policy: p, attrs: attrs, now: now}) do
    id = Ket.ID.generate("plm")

    with {:ok, deltas} <- store_deltas(p, id, attrs.deltas, now),
         do: Repo.transact_write(fn -> insert_model(p, id, attrs, deltas, now) end)
  end

  defp insert_model(p0, id, attrs, deltas, now) do
    # locked fresh row: concurrent fits get distinct versions and the status moves from the current one
    case fresh(p0) do
      %Policy{deleted_at: nil} = p -> insert_version(p, id, attrs, deltas, now)
      _ -> not_found()
    end
  end

  defp insert_version(p, id, attrs, deltas, now) do
    version =
      (Repo.one(from m in Model, where: m.policy_id == ^p.id, select: max(m.version)) || 0) + 1

    model = %Model{
      id: id,
      policy_id: p.id,
      version: version,
      space_model_version: attrs.space_model_version,
      delta_source: attrs.delta_source,
      biased: attrs.biased,
      deltas: deltas,
      scorers: attrs.scorers,
      diagnostics: attrs.diagnostics,
      fitted_at: now
    }

    # the fit ran on a policy read minutes ago: follow the status as it is now (a pause/halt meanwhile stays)
    p = Repo.get!(Policy, p.id)
    changes = moved(p, attrs.diagnostics["state"], version, now)

    with {:ok, m} <- model |> Ecto.Changeset.change() |> Repo.insert() |> result(),
         {:ok, p2} <- p |> Ecto.Changeset.change(changes) |> Repo.update() |> result() do
      if p2.status != p.status, do: Flags.refresh(p.env_id)
      if p2.status == :active and p2.current_model == m.version, do: enqueue_assign(p2, :full)
      {:ok, m}
    end
  end

  defp moved(p, state, version, now) do
    case state do
      "blocked" -> %{fitted_at: now}
      state -> %{fitted_at: now, current_model: version, status: follow(p.status, state)}
    end
  end

  defp follow(status, "ready") when status in [:learning, :active], do: :active
  defp follow(status, _state) when status in [:learning, :active], do: :learning
  defp follow(status, _state), do: status

  # B7: deltas over 1 MB go to object storage, over 20 MB the fit fails
  defp store_deltas(p, id, deltas, now) do
    json = Jason.encode!(deltas)

    cond do
      byte_size(json) > @model_max ->
        {:error,
         Error.new(
           :invalid_input,
           "the fitted model is above 20 MB; use fewer dims, variants or clusters",
           %{
             bytes: byte_size(json)
           }
         )}

      byte_size(json) <= inline_max() ->
        {:ok, deltas}

      true ->
        prj = Tenancy.get_project(p.project_id)

        key =
          Ket.Storage.key(
            %{org_id: prj.org_id, project_id: p.project_id, env_id: p.env_id},
            "policy_models",
            id,
            "json",
            now
          )

        case Ket.Storage.put(key, json) do
          {:ok, _} -> {:ok, %{"$storage" => key, "bytes" => byte_size(json)}}
          {:error, _} -> {:error, Error.new(:unavailable, "object storage unavailable")}
        end
    end
  end

  defp inline_max, do: Application.get_env(:ket, __MODULE__, [])[:inline_max] || @inline_max

  @doc "Queues a fit of the policy (`Ket.Policies.Jobs.Fit`); a waiting one absorbs it."
  @spec enqueue_fit(Policy.t()) :: :ok
  def enqueue_fit(%Policy{} = p) do
    {:ok, _} = Oban.insert(Job.new(%{policy_id: p.id}))
    :ok
  end

  @doc "Queues a fit of every `learning`/`active` policy with `refit: daily` (the daily cron)."
  @spec enqueue_due() :: :ok
  def enqueue_due do
    for p <-
          Repo.all(
            from p in Policy, where: is_nil(p.deleted_at) and p.status in [:learning, :active]
          ),
        p.definition["refit"] != "manual",
        do: enqueue_fit(p)

    :ok
  end

  @doc false
  # the job: a policy by id, any env; `opts` `attempt`, `last_attempt` (the hooks' retry rule)
  def fit_job(policy_id, opts \\ []) do
    case Repo.get(Policy, policy_id) do
      %Policy{deleted_at: nil} = p -> fit(p.env_id, p.id, opts)
      _ -> {:ok, :gone}
    end
  end

  # ---- models ----

  @doc "One page of the policy's models, newest first (`Ket.Repo.Page`); deltas stay as stored (maybe a reference)."
  @spec models(String.t(), String.t(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def models(env_id, ref, opts) do
    with {:ok, p} <- get(env_id, ref) do
      q = from m in Model, where: m.policy_id == ^p.id
      Repo.Page.query(q, [desc: :version], opts[:limit], opts[:after])
    end
  end

  @doc "A model of the policy (`version`, or the current one, else the latest) with its deltas loaded."
  @spec model(String.t(), String.t(), integer() | nil) :: {:ok, Model.t()} | {:error, Error.t()}
  def model(env_id, ref, version \\ nil) do
    with {:ok, p} <- get(env_id, ref),
         %Model{} = m <-
           pick_model(p, version) || {:error, Error.new(:not_found, "policy model not found")} do
      load_deltas(m)
    end
  end

  defp pick_model(p, nil) when is_integer(p.current_model), do: pick_model(p, p.current_model)

  defp pick_model(p, nil),
    do:
      Repo.one(
        from m in Model, where: m.policy_id == ^p.id, order_by: [desc: m.version], limit: 1
      )

  defp pick_model(p, v), do: Repo.get_by(Model, policy_id: p.id, version: v)

  defp load_deltas(%Model{deltas: %{"$storage" => key}} = m) do
    with {:ok, json} <- Ket.Storage.get(key),
         {:ok, deltas} <- Jason.decode(json) do
      {:ok, %{m | deltas: deltas}}
    else
      _ ->
        {:error, Error.new(:unavailable, "the model's deltas cannot be read from object storage")}
    end
  end

  defp load_deltas(m), do: {:ok, m}

  # ---- assignments (05 §8.6.2) ----

  @doc """
  Runs an assignment of the policy now (`Ket.Policies.Assign`). `opts`: `mode` (`:full`, default, or
  `:incremental`; an incremental run after a new model is a full one), `now_ms`, the ClickHouse options. Needs a
  current model whose space model is the space's current one. `{:ok, summary}` (`run_ms`, `scored`, `changed`,
  `written`, `watermark`, `model`, `mode`), or `{:ok, :busy}` while another run of the policy holds its lock.
  """
  @spec assign(String.t(), String.t(), keyword()) :: {:ok, map() | :busy} | {:error, Error.t()}
  def assign(env_id, ref, opts \\ []) do
    with {:ok, p} <- get(env_id, ref),
         {:ok, m} <- assign_model(p),
         {:ok, ctx} <- ctx(p.env_id, opts) do
      nodes = [node() | Node.list()]
      lock = {{__MODULE__, :assign, p.id}, self()}

      if :global.set_lock(lock, nodes, 0) do
        try do
          run_assign(p, m, opts[:mode] || :full, ctx, opts)
        after
          :global.del_lock(lock, nodes)
        end
      else
        {:ok, :busy}
      end
    end
  end

  defp assign_model(%Policy{current_model: nil}),
    do: {:error, Error.new(:conflict, "the policy has no usable model yet: fit it first")}

  defp assign_model(p) do
    with {:ok, m} <- model(p.env_id, p.id, p.current_model),
         :ok <- same_space(p, m),
         do: {:ok, m}
  end

  defp same_space(p, m) do
    case Behavior.state(p.env_id, p.definition["space"]) do
      %{model_version: v} when v == m.space_model_version ->
        :ok

      %{model_version: v} ->
        {:error,
         Error.new(
           :conflict,
           "the policy model is in behavior space model #{m.space_model_version}, the space is at #{v}: refit",
           %{space_model_version: v}
         )}

      _ ->
        {:error, Error.new(:conflict, "the behavior space has no vectors in this environment")}
    end
  end

  defp run_assign(p, m, mode, ctx, opts) do
    mode = if mode == :incremental and p.assigned_model != m.version, do: :full, else: mode

    now_ms = opts[:now_ms] || System.os_time(:millisecond)
    decide = decide_hook(p, m, now_ms, opts)

    spec = %{
      env_id: p.env_id,
      policy: p,
      model: m,
      mode: mode,
      done_ms: (p.assigned_at && DateTime.to_unix(p.assigned_at, :millisecond)) || 0,
      watermark: p.assign_watermark || 0,
      now_ms: now_ms,
      decide: decide,
      dims: if(decide, do: dim_names(p, m), else: []),
      last_attempt: opts[:last_attempt] != false
    }

    with {:ok, sum} <- Assign.run(spec, ctx) do
      changes = %{
        assigned_model: m.version,
        assigned_at: DateTime.from_unix!((sum[:done_ms] || sum.run_ms) * 1000, :microsecond),
        assign_watermark: sum.watermark
      }

      with {:ok, _} <- write(p, Ecto.Changeset.change(p, changes), p.assigned_model != m.version),
           do: {:ok, Map.merge(sum, %{model: m.version, mode: mode})}
    end
  end

  defp dim_names(p, m) do
    case Behavior.model(p.definition["space"], p.env_id, m.space_model_version) do
      %Behavior.Model{stats: %{"dim_names" => names}} when is_list(names) -> names
      _ -> []
    end
  end

  # policies.decide:<key> (03 §6.2, always durable): one call per batch of changed users; nil without a handler
  defp decide_hook(p, m, now_ms, opts) do
    hooks = hooks(opts)
    id = "policies.decide:" <> p.key

    if hooks.handlers(p.env_id, id) != [] or
         hooks.handlers(p.env_id, "policies.decide.background:" <> p.key) != [],
       do: decide_fun(p, m, now_ms, opts, hooks, id)
  end

  defp decide_fun(p, m, now_ms, opts, hooks, id) do
    fn batch ->
      ctx = fn ->
        %{
          user: nil,
          policy: %{key: p.key, modelVersion: m.version},
          batch: batch,
          invocation: %{attempt: opts[:attempt] || 1}
        }
      end

      trigger = "policy-decide:#{p.id}:#{now_ms}:#{hd(batch).userId}"

      p.env_id |> hooks.run_job(id, ctx, trigger_id: trigger) |> decide_result()
    end
  end

  defp decide_result({:ok, %{results: [r | _]}}) when is_map(r), do: {:ok, r}
  defp decide_result({:error, e}), do: {:error, e}
  defp decide_result(_none_or_undefined), do: {:ok, %{}}

  @doc "Queues an assignment run of the policy (`Ket.Policies.Jobs.Assign`); a waiting one absorbs it."
  @spec enqueue_assign(Policy.t(), :full | :incremental) :: :ok
  def enqueue_assign(%Policy{} = p, mode) do
    {:ok, _} = Oban.insert(AssignJob.new(%{policy_id: p.id, mode: to_string(mode)}))
    :ok
  end

  @doc "Queues the hourly run of every active policy (full when its model changed since the last run)."
  @spec enqueue_assign_due() :: :ok
  def enqueue_assign_due do
    for p <-
          Repo.all(
            from p in Policy,
              where: is_nil(p.deleted_at) and p.status == :active and not is_nil(p.current_model)
          ),
        do:
          enqueue_assign(
            p,
            if(p.assigned_model == p.current_model, do: :incremental, else: :full)
          )

    :ok
  end

  @doc false
  # the job: a policy by id, any env; only active policies are assigned by jobs
  def assign_job(policy_id, mode, opts \\ []) do
    case Repo.get(Policy, policy_id) do
      %Policy{deleted_at: nil, status: :active} = p ->
        assign(p.env_id, p.id, Keyword.put(opts, :mode, mode))

      _ ->
        {:ok, :gone}
    end
  end

  @doc """
  The user's stored assignment: `%{policy_id, user_id, assignment, model_version, assigned_at}` from
  `$policy.<key>` (nil fields without one) and `row`: the user's latest row of the last completed run (`margin`,
  `sigma`, `cluster`, `since`, `changed`) or nil. `user`: `%{user_id: usr_ | nil, app_user_id: id | nil}`.
  """
  @spec assignment(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def assignment(env_id, ref, user, opts \\ []) do
    with {:ok, p} <- get(env_id, ref),
         {:ok, usr} <- user_ref(env_id, user),
         {:ok, entry} <- kv_assignment(env_id, usr, p.key),
         {:ok, ctx} <- ctx(p.env_id, opts),
         {:ok, row} <- Assign.latest(ctx, p, usr, done_ms(p)) do
      {:ok,
       %{
         policy_id: p.id,
         user_id: usr,
         assignment: entry && entry["a"],
         model_version: entry && entry["m"],
         assigned_at: at(entry),
         row: row
       }}
    end
  end

  defp at(%{"at" => ms}) when is_integer(ms), do: DateTime.from_unix!(ms, :millisecond)
  defp at(_entry), do: nil

  defp done_ms(p), do: (p.assigned_at && DateTime.to_unix(p.assigned_at, :millisecond)) || 0

  defp kv_assignment(env_id, usr, key) do
    case UserKV.get(env_id, usr, "$policy." <> key) do
      {:ok, %{value: %{} = v}} -> {:ok, v}
      {:ok, _} -> {:ok, nil}
      {:error, _} = e -> e
    end
  end

  defp user_ref(env_id, %{app_user_id: app}) when is_binary(app) and app != "",
    do: {:ok, Ket.ID.derive_user(env_id, :app_user, app)}

  defp user_ref(_env_id, %{user_id: "usr_" <> _ = id}), do: {:ok, id}

  defp user_ref(_env_id, _),
    do: {:error, Error.new(:invalid_input, "pass user_id (usr_ id) or app_user_id")}

  @doc """
  Why a user gets what they get (05 §8.6, `policies.explain`): the stored assignment, `reason` (`policy`,
  `explore`, `holdout`, `learning`, `excluded`, `halted`, `paused`, `draft`, `not_served`: no candidate flag
  served this policy's rule), `arm` (the bucket arm of the default `user` unit, with `app_user_id`), the candidate
  flags as served now (`Ket.Flags.Snapshot`), the user's vector cluster and every scorer's margin and σ on it (sorted
  by margin, `passes`: margin > 0 and > min_margin_z · σ), `choice` (what the model picks now, nil = control), the
  model version and the "possibly biased (observational)" flag.
  """
  @spec explain(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def explain(env_id, ref, user, opts \\ []) do
    with {:ok, p} <- get(env_id, ref),
         {:ok, usr} <- user_ref(env_id, user),
         {:ok, a} <- assignment(env_id, p.id, user, opts) do
      model = p.current_model && Repo.get_by(Model, policy_id: p.id, version: p.current_model)
      served = served(env_id, p, user, usr)
      {vector, scores, choice} = user_scores(env_id, p, model, usr, opts)

      {:ok,
       %{
         policy_id: p.id,
         key: p.key,
         status: to_string(p.status),
         user_id: usr,
         assignment: a.assignment,
         model_version: a.model_version,
         current_model: p.current_model,
         assigned_model: p.assigned_model,
         biased: (model && model.biased) || false,
         badge: badge((model && model.biased) || false),
         reason: reason(p, served),
         arm: arm(p, user[:app_user_id]),
         served: served,
         vector: vector,
         scores: scores,
         choice: choice,
         row: a.row
       }}
    end
  end

  defp served(env_id, p, user, usr) do
    keys = Enum.map(p.definition["candidates"], & &1["flag"])

    u =
      if is_binary(user[:app_user_id]),
        do: %{"appId" => user[:app_user_id]},
        else: %{"id" => usr}

    case Snapshot.evaluate_all(env_id, %{"user" => u}, keys: keys) do
      {:ok, _version, results} ->
        Map.new(results, fn {k, r} ->
          {k,
           %{
             variant: r.variant,
             reason: r.reason,
             reason_detail: r.reason_detail,
             rule_id: r.rule_id,
             policy_model: r.policy_model
           }}
        end)

      _ ->
        %{}
    end
  end

  defp reason(%Policy{status: :halted}, _served), do: "halted"
  defp reason(%Policy{status: :paused}, _served), do: "paused"
  defp reason(%Policy{status: :draft}, _served), do: "draft"

  defp reason(_p, served) do
    details = served |> Map.values() |> Enum.map(&{&1.reason_detail, &1.rule_id})

    cond do
      Enum.any?(details, &match?({"POLICY", _}, &1)) ->
        "policy"

      Enum.any?(details, fn {_, r} -> is_binary(r) and String.ends_with?(r, "#explore") end) ->
        "explore"

      Enum.any?(details, &match?({"POLICY_HOLDOUT", _}, &1)) ->
        "holdout"

      Enum.any?(details, &match?({"POLICY_LEARNING", _}, &1)) ->
        "learning"

      Enum.any?(details, &match?({"POLICY_OFF", _}, &1)) ->
        "excluded"

      true ->
        "not_served"
    end
  end

  defp arm(_p, nil), do: nil

  defp arm(p, unit) do
    b = Hash.bucket(p.salt, "x", unit)
    {h, e} = {p.definition["holdout_bp"] * 10, p.definition["explore_bp"] * 10}

    cond do
      b < h -> "holdout"
      b < h + e -> "explore"
      true -> "exploit"
    end
  end

  defp user_scores(_env_id, _p, nil, _usr, _opts), do: {nil, [], nil}

  defp user_scores(env_id, p, model, usr, opts) do
    case Behavior.vectors_of(env_id, usr, Keyword.put(opts, :space, p.definition["space"])) do
      {:ok, [v | _]} when v.model_version == model.space_model_version ->
        c = Score.compile(model.scorers, model.diagnostics["scoring"])
        z = p.definition["min_margin_z"]
        scores = Score.scores(c, v.vec, v.cluster)
        choice = Score.pick(scores, z)

        rendered =
          scores
          |> Enum.map(&Map.put(&1, :passes, &1.margin > 0 and &1.margin > z * &1.sigma))
          |> Enum.sort_by(&(-&1.margin))

        {%{cluster: v.cluster, model_version: v.model_version, window_end: v.window_end},
         rendered, choice && choice.assignment}

      {:ok, [v | _]} ->
        {%{cluster: v.cluster, model_version: v.model_version, window_end: v.window_end}, [], nil}

      _ ->
        {nil, [], nil}
    end
  end

  @doc """
  Dry run on a sample (`policies.preview`): up to `opts[:sample]` (1..1000, default 200) users' current vectors scored
  with the current model (`min_margin_z` may be overridden) and the caps applied: the arm shares of the definition,
  the share personalized, per assignment and per flag variant shares, margin mean/p50/p90 of the personalized users
  and per capped variant the wanted and served shares.
  """
  @spec preview(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def preview(env_id, ref, opts \\ []) do
    n = opts[:sample] |> Kernel.||(200) |> min(1000) |> max(1)

    with {:ok, p} <- get(env_id, ref),
         {:ok, m} <- assign_model(p),
         {:ok, ctx} <- ctx(p.env_id, opts),
         {:ok, rows} <- Assign.sample(ctx, p, m, n) do
      d = p.definition
      z = opts[:min_margin_z] || d["min_margin_z"]
      c = Score.compile(m.scorers, m.diagnostics["scoring"])
      picks = Enum.map(rows, fn {_u, cl, vec} -> Score.scores(c, vec, cl) end)
      {chosen, capped} = cap(picks, d["caps"] || %{}, z)
      {:ok, render_preview(p, m, chosen, capped, c, length(rows))}
    end
  end

  # the best pick per user; past a variant's cap (by margin), the best pick without a capped variant
  defp cap(picks, caps, z) do
    best = Enum.map(picks, &Score.pick(&1, z))
    n = length(best)

    over = caps |> Enum.flat_map(&over_cap(best, n, &1)) |> MapSet.new()

    chosen =
      for {{b, scores}, i} <- Enum.with_index(Enum.zip(best, picks)) do
        if MapSet.member?(over, i), do: Score.pick(scores, z, capped_keys(scores, caps)), else: b
      end

    wanted =
      Map.new(caps, fn {fv, share} ->
        [f, v] = String.split(fv, ".", parts: 2)

        {fv,
         %{
           cap: share,
           wanted: share_of(best, n, &(&1.assignment[f] == v)),
           served: share_of(chosen, n, &(&1.assignment[f] == v))
         }}
      end)

    {chosen, wanted}
  end

  # the users (indexes) past a variant's cap, by margin
  defp over_cap(best, n, {fv, share}) do
    [f, v] = String.split(fv, ".", parts: 2)

    best
    |> Enum.with_index()
    |> Enum.filter(fn {b, _} -> b && b.assignment[f] == v end)
    |> Enum.sort_by(fn {b, i} -> {-b.margin, i} end)
    |> Enum.drop(floor(share * n))
    |> Enum.map(&elem(&1, 1))
  end

  defp capped_keys(scores, caps) do
    held = for {fv, _} <- caps, do: String.split(fv, ".", parts: 2)
    for s <- scores, Enum.any?(held, fn [f, v] -> s.assignment[f] == v end), do: s.key
  end

  defp share_of(_list, 0, _fun), do: 0.0
  defp share_of(list, n, fun), do: Enum.count(list, &(&1 != nil and fun.(&1))) / n

  defp render_preview(p, m, chosen, capped, c, n) do
    d = p.definition
    hb = d["holdout_bp"] / 10_000
    eb = d["explore_bp"] / 10_000
    served = Enum.reject(chosen, &is_nil/1)
    margins = served |> Enum.map(& &1.margin) |> Enum.sort()

    assignments =
      served
      |> Enum.frequencies_by(& &1.key)
      |> Enum.map(fn {k, cnt} ->
        %{assignment: Enum.find(served, &(&1.key == k)).assignment, share: cnt / max(n, 1)}
      end)
      |> Enum.sort_by(&(-&1.share))

    variants =
      Map.new(c.flags, fn f ->
        counts = Enum.frequencies_by(chosen, &((&1 && &1.assignment[f]) || c.controls[f]))
        {f, Map.new(counts, fn {v, cnt} -> {v, cnt / max(n, 1)} end)}
      end)

    %{
      policy_id: p.id,
      model_version: m.version,
      biased: m.biased,
      sample: n,
      arms: %{holdout: hb, explore: eb, exploit: 1 - hb - eb},
      personalized: share_of(chosen, n, fn _ -> true end),
      assignments: assignments,
      variants: variants,
      margin: %{
        mean: if(margins == [], do: nil, else: Enum.sum(margins) / length(margins)),
        p50: quantile(margins, 0.5),
        p90: quantile(margins, 0.9)
      },
      caps: capped
    }
  end

  defp quantile([], _q), do: nil

  defp quantile(sorted, q),
    do: Enum.at(sorted, min(length(sorted) - 1, floor(q * length(sorted))))

  # ---- helpers ----

  defp env(env_id) do
    case Tenancy.get_environment(env_id) do
      nil -> {:error, Error.new(:not_found, "environment not found")}
      env -> {:ok, env}
    end
  end

  defp not_found, do: {:error, Error.new(:not_found, "policy not found")}

  defp bad(msg, path), do: {:error, Error.new(:invalid_input, msg, %{path: path})}

  defp result({:ok, _} = ok), do: ok
  defp result({:error, %Ecto.Changeset{} = cs}), do: {:error, Error.from_changeset(cs)}
  defp result({:error, _} = e), do: e

  defp ctx(env_id, opts) do
    cfg = Application.get_env(:ket, __MODULE__, [])

    with {:ok, q} <-
           Ctx.new(
             env_id: env_id,
             database: opts[:database] || cfg[:database] || database(),
             canon_fn: opts[:canon_fn] || cfg[:canon_fn]
           ) do
      {:ok,
       %{
         conn: opts[:conn] || cfg[:ch] || :batch,
         database: q.database,
         canon_fn: q.canon_fn,
         env_id: q.env_id
       }}
    end
  end

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    Ecto.UUID.load!(bin)
  end

  # the database `Ket.Analytics.CH.Migrator` created for the `KET_CH_URL` path; `ket` when the URL names none
  defp database do
    case Application.get_env(:ket, :boot, [])[:ch_url] |> then(&(&1 && URI.parse(&1).path)) do
      p when p in [nil, "", "/"] -> "ket"
      p -> String.trim_leading(p, "/")
    end
  end
end
