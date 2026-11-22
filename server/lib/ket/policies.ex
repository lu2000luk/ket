defmodule Ket.Policies do
  @moduledoc """
  Behavior policies (05 §8.6, R-16): per-user personalization of candidate flags by behavior vectors. A policy
  (`pol_`, env level, `Ket.Policies.Policy`) holds a checked definition (`Ket.Policies.Definition`: the space,
  candidate flags and variants, weighted targets, explore/holdout shares, `delta_source`, …); each fit
  (`fit/3`, `Ket.Policies.Fit`) writes a `Ket.Policies.Model` (`plm_`) with the per-dimension delta vector of
  every candidate variant against its flag's control.

  Lifecycle (this module): `draft` on create; `learning` and `active` follow the latest usable fit (`active` once
  a variant is exploitable). A fit whose explore arm fails the SRM check is stored but not used (the policy keeps
  its `current_model`). Starting, pausing, halting and the `policy` flag rule are #152/#153.

  Fits: on demand (`policies.fit`, queued or waited) and daily (`Ket.Policies.Jobs.Fit`, 03:53 UTC) for
  `learning` and `active` policies with `refit: "daily"`. Deltas above 1 MB are stored in `Ket.Storage` (the row
  holds the reference); a model above 20 MB fails the fit (B7).

  ClickHouse: `opts` `:conn`, `:database`, `:canon_fn`, else `config :ket, Ket.Policies, ch:, database:,
  canon_fn:` (tests), else `Ket.CH.Batch` and the `KET_CH_URL` database.
  """
  use Boundary,
    deps: [
      Ket.Behavior,
      Ket.Error,
      Ket.Experiments,
      Ket.Flags,
      Ket.ID,
      Ket.Query,
      Ket.Repo,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON
    ],
    exports: [Definition, Deltas, Fit, Model, Policy, Scorers, SQL]

  import Ecto.Query, only: [from: 2]

  alias Ket.{Behavior, Error, Repo, Tenancy}
  alias Ket.Flags.Store, as: Flags
  alias Ket.Policies.{Definition, Fit, Model, Policy}
  alias Ket.Policies.Jobs.Fit, as: Job
  alias Ket.Query.Ctx

  @inline_max 1_000_000
  @model_max 20_000_000
  @patch_fields [:explore_bp, :holdout_bp, :delta_source, :min_margin_z, :caps]

  @doc "This context's `Ket.Jobs` contribution: the daily fit cron (queue `rollups`, from `Ket.Behavior`)."
  def jobs, do: [crontab: Job.cron()]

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
    with {:ok, env} <- env(env_id),
         {:ok, p} <- get(env.id, ref),
         {:ok, merged} <- patch(attrs[:definition] || p.definition, attrs),
         {:ok, d} <- Definition.check(merged),
         {:ok, d} <- resolve(env, d) do
      changes = %{definition: d}
      changes = if attrs[:name], do: Map.put(changes, :name, attrs[:name]), else: changes
      p |> Policy.changeset(changes) |> Repo.update() |> result()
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
    with {:ok, p} <- get(env_id, ref) do
      p |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update() |> result()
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

  @doc "One page of the env's policies, oldest first (`Ket.Repo.Page`): `opts` `limit`, `after`, `status`."
  @spec page(String.t(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page(env_id, opts) do
    q = live(env_id)
    q = if opts[:status], do: from(p in q, where: p.status == ^opts[:status]), else: q
    Repo.Page.query(q, [asc: :inserted_at, asc: :id], opts[:limit], opts[:after])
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
         {:ok, attrs} <- Fit.run(p.definition, controls(p), model, ctx, opts) do
      {:ok, %{policy: p, attrs: attrs, now: DateTime.utc_now()}}
    end
  end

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

  defp insert_model(p, id, attrs, deltas, now) do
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

    with {:ok, m} <- model |> Ecto.Changeset.change() |> Repo.insert() |> result(),
         {:ok, _} <- p |> Ecto.Changeset.change(moved(p, m, now)) |> Repo.update() |> result(),
         do: {:ok, m}
  end

  defp moved(p, m, now) do
    case m.diagnostics["state"] do
      "blocked" ->
        %{fitted_at: now}

      state ->
        %{fitted_at: now, current_model: m.version, status: follow(p.status, state)}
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
  # the job: a policy by id, any env
  def fit_job(policy_id) do
    case Repo.get(Policy, policy_id) do
      %Policy{deleted_at: nil} = p -> fit(p.env_id, p.id)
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
             canon_fn: opts[:canon_fn] || cfg[:canon_fn] || "ket_canon"
           ) do
      {:ok,
       %{
         conn: opts[:conn] || cfg[:ch] || Ket.CH.Batch,
         database: q.database,
         canon_fn: q.canon_fn,
         env_id: q.env_id
       }}
    end
  end

  # the database `Ket.CH.Migrator` created for the `KET_CH_URL` path; `ket` when the URL names none
  defp database do
    case Application.get_env(:ket, :boot, [])[:ch_url] |> then(&(&1 && URI.parse(&1).path)) do
      p when p in [nil, "", "/"] -> "ket"
      p -> String.trim_leading(p, "/")
    end
  end
end
