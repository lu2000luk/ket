defmodule Ket.Messaging.Journeys do
  @moduledoc """
  Journeys (05 §11.1–§11.2, R-28, roadmap #117): env-level multi-step flows a trigger starts for one user at a time.

    * The draft graph is edited freely (`update_draft/3`, `draft_rev` for optimistic concurrency) and checked by
      `Ket.Messaging.Journeys.Graph` (`validate/2`); `publish/3` freezes it as the next `journey_versions` row and
      makes it the one new enrollments use. Active enrollments stay on their version.
    * `pause/2` holds every enrollment where it is (its next step parks; `resume/2` re-queues them), `archive/2`
      exits every live enrollment and stops the triggers.
    * Triggers: events and cohort entry/exit through `Ket.Messaging.Journeys.Triggers`, `enroll/4` (the API and the
      script bridge op `journeys.enroll`); `test/4` runs a chosen user through the draft (or the live version) with
      compressed waits and email to the member's own address, recording each node run (`test_run/2`).
    * `Ket.Messaging.Journeys.Engine` executes steps (`Ket.Messaging.Jobs.Step`), `stats/3` reads per-node counters,
      current positions and the sends' outcomes, `estimate/2` sizes the audience before a publish.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}

  alias Ket.Messaging.{
    Audience,
    Delivery,
    Enrollment,
    Journey,
    JourneyNodeCount,
    JourneyVersion
  }

  alias Ket.Messaging.Jobs.Resume
  alias Ket.Messaging.Journeys.{CustomNodes, Engine, Graph, Triggers}

  @max_draft 262_144
  @test_keep_days 7
  @statuses ~w(draft live paused archived)

  @doc "Journey statuses."
  def statuses, do: @statuses

  @doc "The draft a new journey starts with: an API trigger and one exit node."
  def blank_graph,
    do: %{
      "schema" => 1,
      "trigger" => %{"type" => "api"},
      "start" => "exit",
      "nodes" => %{"exit" => %{"type" => "exit"}}
    }

  # --- CRUD ---------------------------------------------------------------------------------------------------------

  @doc "Creates a journey in the target env: `key`, `name`, `description`, `draft` (default `blank_graph/0`)."
  @spec create(map(), map()) :: {:ok, Journey.t()} | {:error, term()}
  def create(target, attrs) do
    draft = attrs[:draft] || blank_graph()

    with :ok <- draft_ok(draft) do
      %Journey{project_id: target.project_id, env_id: target.env_id}
      |> Journey.changeset(attrs |> Map.put(:draft, draft) |> Map.put(:kind, kind(draft)))
      |> Repo.insert()
    end
  end

  @doc """
  Changes a journey's `name`, `description` or `draft`; `expected_rev` (the `draft_rev` read) fails with `conflict`
  when someone saved since. Every draft save bumps `draft_rev`.
  """
  @spec update_draft(map(), String.t(), map()) :: {:ok, Journey.t()} | {:error, term()}
  def update_draft(target, ref, attrs) do
    with {:ok, j} <- get(target.env_id, ref),
         :ok <- editable(j),
         :ok <- rev(j, attrs[:expected_rev]),
         :ok <- if(attrs[:draft], do: draft_ok(attrs[:draft]), else: :ok) do
      changes =
        if attrs[:draft],
          do: Map.merge(attrs, %{kind: kind(attrs[:draft])}),
          else: attrs

      j
      |> Journey.changeset(Map.take(changes, [:name, :description, :draft, :kind]))
      |> Ecto.Changeset.put_change(:draft_rev, j.draft_rev + if(attrs[:draft], do: 1, else: 0))
      |> Repo.update()
    end
  end

  defp editable(%Journey{status: "archived"}),
    do: {:error, Error.new(:conflict, "the journey is archived")}

  defp editable(_), do: :ok

  defp rev(_j, nil), do: :ok
  defp rev(%Journey{draft_rev: r}, r), do: :ok

  defp rev(j, _),
    do:
      {:error,
       Error.new(:conflict, "the draft changed since it was read", %{draft_rev: j.draft_rev})}

  defp draft_ok(draft) when is_map(draft) do
    if byte_size(Jason.encode!(draft)) <= @max_draft,
      do: :ok,
      else: {:error, Error.new(:invalid_input, "the draft exceeds 256 KB", %{field: "draft"})}
  end

  defp draft_ok(_),
    do: {:error, Error.new(:invalid_input, "draft must be an object", %{field: "draft"})}

  defp kind(%{"trigger" => %{"type" => "broadcast"}}), do: "broadcast"
  defp kind(_), do: "triggered"

  @doc "A journey of the env by `jrn_` id or key."
  @spec get(String.t(), String.t()) :: {:ok, Journey.t()} | {:error, Error.t()}
  def get(env_id, ref) when is_binary(ref) do
    q =
      case Ket.ID.decode(ref, "jrn") do
        {:ok, _} -> from(j in Journey, where: j.id == ^ref)
        _ -> from(j in Journey, where: j.key == ^ref)
      end

    case Repo.one(from(j in q, where: j.env_id == ^env_id and is_nil(j.deleted_at))) do
      nil -> {:error, Error.new(:not_found, "journey not found")}
      j -> {:ok, j}
    end
  end

  def get(_env_id, _ref), do: {:error, Error.new(:not_found, "journey not found")}

  @doc "A page of the env's journeys by key; filter `status`, `kind`, `q` (key or name)."
  @spec page(String.t(), map(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page(env_id, filters, opts) do
    q = from(j in Journey, where: j.env_id == ^env_id and is_nil(j.deleted_at))
    q = if filters[:status], do: from(j in q, where: j.status == ^filters[:status]), else: q
    q = if filters[:kind], do: from(j in q, where: j.kind == ^filters[:kind]), else: q

    q
    |> Repo.Page.search([:key, :name], opts[:q])
    |> Repo.Page.query([asc: :key, asc: :id], opts[:limit], opts[:after])
  end

  @doc "A page of a journey's published versions, newest first."
  @spec versions(Journey.t(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def versions(%Journey{id: id}, opts) do
    from(v in JourneyVersion, where: v.journey_id == ^id and v.version > 0)
    |> Repo.Page.query([desc: :version], opts[:limit], opts[:after])
  end

  @doc "Version `n` of a journey."
  @spec version(Journey.t(), integer()) :: {:ok, JourneyVersion.t()} | {:error, Error.t()}
  def version(%Journey{id: id}, n) do
    case Repo.get_by(JourneyVersion, journey_id: id, version: n) do
      nil -> {:error, Error.new(:not_found, "version #{n} not found")}
      v -> {:ok, v}
    end
  end

  # --- validate / publish -------------------------------------------------------------------------------------------

  @doc "Checks `graph` in `env`: `%{valid, errors, warnings, events}`."
  @spec validate(map(), map()) :: map()
  def validate(env, graph) do
    {compiled, errors, warnings} = Graph.check(env, graph)
    %{valid: errors == [], errors: errors, warnings: warnings, events: compiled["events"]}
  end

  @doc """
  Publishes the draft as the next version (`invalid_input` with `details.errors` when it does not validate) and
  makes the journey live (a paused one stays paused). `by`: the publisher recorded on the version.
  """
  @spec publish(map(), String.t(), String.t()) ::
          {:ok, Journey.t(), JourneyVersion.t()} | {:error, Error.t()}
  def publish(target, ref, by) do
    env = Ket.Tenancy.get_environment(target.env_id)

    with {:ok, j} <- get(target.env_id, ref),
         :ok <- editable(j),
         {:ok, compiled} <- compile(env, j.draft) do
      n = next_version(j.id)

      v = %JourneyVersion{
        journey_id: j.id,
        version: n,
        graph: j.draft,
        compiled: compiled,
        published_by: by,
        inserted_at: Engine.now()
      }

      with {:ok, v} <- Repo.insert(v),
           {:ok, j} <-
             j
             |> Ecto.Changeset.change(
               live_version: n,
               kind: kind(j.draft),
               status: if(j.status == "paused", do: "paused", else: "live")
             )
             |> Repo.update() do
        Triggers.invalidate(j.env_id)
        {:ok, j, v}
      end
    end
  end

  defp compile(env, graph) do
    case Graph.check(env, graph) do
      {compiled, [], _} ->
        {:ok, compiled}

      {_, errors, _} ->
        {:error,
         Error.new(:invalid_input, "the journey has #{length(errors)} error(s)", %{errors: errors})}
    end
  end

  defp next_version(id),
    do:
      (Repo.one(from(v in JourneyVersion, where: v.journey_id == ^id, select: max(v.version))) ||
         0)
      |> max(0)
      |> Kernel.+(1)

  # --- status -------------------------------------------------------------------------------------------------------

  @doc "Pauses a live journey: no new enrollments; every enrollment parks at its next step."
  @spec pause(map(), String.t()) :: {:ok, Journey.t()} | {:error, Error.t()}
  def pause(target, ref) do
    with {:ok, j} <- get(target.env_id, ref),
         :ok <- status_is(j, ["live"]),
         do: set_status(j, "paused")
  end

  @doc "Resumes a paused journey and re-queues its parked enrollments."
  @spec resume(map(), String.t()) :: {:ok, Journey.t()} | {:error, Error.t()}
  def resume(target, ref) do
    with {:ok, j} <- get(target.env_id, ref),
         :ok <- status_is(j, ["paused"]),
         {:ok, j} <- set_status(j, "live"),
         {:ok, _} <- Oban.insert(Resume.new(%{"journey_id" => j.id})) do
      {:ok, j}
    end
  end

  @doc "Archives a journey: its triggers stop and every live enrollment exits."
  @spec archive(map(), String.t()) :: {:ok, Journey.t(), non_neg_integer()} | {:error, Error.t()}
  def archive(target, ref) do
    with {:ok, j} <- get(target.env_id, ref),
         :ok <- editable(j),
         {:ok, j} <- set_status(j, "archived") do
      {n, _} =
        Repo.update_all(
          from(e in Enrollment,
            where: e.journey_id == ^j.id and e.state in ["active", "waiting"]
          ),
          set: [state: "exited", waiting_for: nil, updated_at: Engine.now()],
          inc: [step_seq: 1]
        )

      {:ok, j, n}
    end
  end

  defp status_is(j, allowed) do
    if j.status in allowed,
      do: :ok,
      else: {:error, Error.new(:conflict, "the journey is #{j.status}", %{status: j.status})}
  end

  defp set_status(j, status) do
    with {:ok, j} <- j |> Ecto.Changeset.change(status: status) |> Repo.update() do
      Triggers.invalidate(j.env_id)
      {:ok, j}
    end
  end

  # --- enroll / test ------------------------------------------------------------------------------------------------

  @doc """
  Enrolls a user (`user`: a `usr_` id or `%{app_id}`) into a live journey's
  current version (05 §11.1 trigger `api`). `attrs`: `vars`. `{:ok, %{status, enrollment_id, reason}}`.
  """
  @spec enroll(map(), String.t(), term(), map()) :: {:ok, map()} | {:error, Error.t()}
  def enroll(env, ref, user, attrs \\ %{}) do
    with {:ok, j} <- get(env.id, ref),
         :ok <- live(j),
         {:ok, v} <- version(j, j.live_version),
         {:ok, who} <- who(env.id, user) do
      Engine.enroll(j, v, who, vars: attrs[:vars] || %{})
    end
  end

  defp live(%Journey{status: "live", live_version: n}) when is_integer(n), do: :ok

  defp live(j),
    do:
      {:error, Error.new(:conflict, "the journey is not live (#{j.status})", %{status: j.status})}

  @doc "Resolves a user reference: `usr_` id, `%{app_id}` / `%{\"app_id\"}`."
  @spec who(String.t(), term()) :: {:ok, map()} | {:error, Error.t()}
  def who(_env_id, "usr_" <> _ = id) do
    case Ket.ID.decode(id, "usr") do
      {:ok, _} -> {:ok, %{user_id: id, app_user_id: nil}}
      _ -> bad_user()
    end
  end

  def who(env_id, %{} = u) do
    case u[:app_id] || u["app_id"] do
      app when is_binary(app) and app != "" and byte_size(app) <= 256 ->
        {:ok, %{user_id: Ket.ID.derive_user(env_id, :app_user, app), app_user_id: app}}

      _ ->
        bad_user()
    end
  end

  def who(_env_id, _), do: bad_user()

  defp bad_user,
    do: {:error, Error.new(:invalid_input, "user is a usr_ id or {app_id}", %{field: "user"})}

  @doc """
  Test mode (05 §11.2): runs `user` through the draft (`version: "draft"`, default; validated first) or the live
  version, entry rules skipped, waits ×1/1000 (at least 1 s), email only to `to` (the member's own address), other
  channels skipped. Test snapshots of the draft are negative versions; test runs older than #{@test_keep_days} days
  are deleted. `{:ok, %{enrollment_id, version}}`.
  """
  @spec test(map(), String.t(), term(), map()) :: {:ok, map()} | {:error, Error.t()}
  def test(env, ref, user, attrs) do
    with {:ok, j} <- get(env.id, ref),
         :ok <- editable(j),
         {:ok, who} <- who(env.id, user),
         {:ok, v} <- test_version(env, j, attrs[:version] || "draft"),
         {:ok, r} <-
           Engine.enroll(j, v, who,
             vars: attrs[:vars] || %{},
             event: attrs[:event],
             test: true,
             test_to: attrs[:to]
           ) do
      prune_tests(j.id)
      {:ok, %{enrollment_id: r.enrollment_id, version: v.version}}
    end
  end

  defp test_version(_env, j, "live") do
    if is_integer(j.live_version),
      do: version(j, j.live_version),
      else: {:error, Error.new(:conflict, "the journey has no published version")}
  end

  defp test_version(env, j, "draft") do
    with {:ok, compiled} <- compile(env, j.draft) do
      low =
        Repo.one(from(v in JourneyVersion, where: v.journey_id == ^j.id, select: min(v.version))) ||
          0

      Repo.insert(%JourneyVersion{
        journey_id: j.id,
        version: min(low, 0) - 1,
        graph: j.draft,
        compiled: compiled,
        published_by: "test",
        inserted_at: Engine.now()
      })
    end
  end

  defp test_version(_env, _j, _),
    do: {:error, Error.new(:invalid_input, "version is draft or live", %{field: "version"})}

  defp prune_tests(jid) do
    cutoff = DateTime.add(Engine.now(), -@test_keep_days * 86_400, :second)

    Repo.delete_all(
      from(e in Enrollment, where: e.journey_id == ^jid and e.test and e.inserted_at < ^cutoff)
    )

    Repo.delete_all(
      from(v in JourneyVersion,
        where: v.journey_id == ^jid and v.version < 0 and v.inserted_at < ^cutoff
      )
    )
  end

  @doc "A test-mode run: the enrollment with its per-node `trace`."
  @spec test_run(String.t(), String.t()) :: {:ok, Enrollment.t()} | {:error, Error.t()}
  def test_run(env_id, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Enrollment.__schema__(:type, :id), id),
         %Enrollment{test: true} = e <-
           Repo.one(from(e in Enrollment, where: e.env_id == ^env_id and e.id == ^id)) do
      {:ok, e}
    else
      _ -> {:error, Error.new(:not_found, "test run not found")}
    end
  end

  @doc "A page of a journey's enrollments, newest first; filters `state`, `user_id`, `test`."
  @spec enrollments(Journey.t(), map(), keyword()) ::
          {:ok, Repo.Page.page()} | {:error, Error.t()}
  def enrollments(%Journey{id: id}, filters, opts) do
    q = from(e in Enrollment, where: e.journey_id == ^id and e.test == ^(filters[:test] == true))
    q = if filters[:state], do: from(e in q, where: e.state == ^filters[:state]), else: q
    q = if filters[:user_id], do: from(e in q, where: e.user_id == ^filters[:user_id]), else: q
    Repo.Page.query(q, [desc: :inserted_at, desc: :id], opts[:limit], opts[:after])
  end

  # --- stats / estimate ---------------------------------------------------------------------------------------------

  @doc """
  Per-node stats of a journey (all versions, or `version`): `nodes` (entered, errors, per-port counts, the
  enrollments now there by state, the sends' outcomes by status) and `totals` (enrollments by state, goals
  reached). Test runs are not counted.
  """
  @spec stats(Journey.t(), integer() | nil) :: map()
  def stats(%Journey{id: id}, version) do
    counts =
      from(c in JourneyNodeCount,
        where: c.journey_id == ^id,
        group_by: [c.node, c.port, c.status],
        select: {c.node, c.port, c.status, sum(c.count)}
      )
      |> by_version(version)
      |> Repo.all()

    current =
      from(e in Enrollment,
        where: e.journey_id == ^id and e.test == false and e.state in ["active", "waiting"],
        group_by: [e.node, e.state],
        select: {e.node, e.state, count(e.id)}
      )
      |> by_version(version)
      |> Repo.all()

    sends =
      from(d in Delivery,
        where: d.journey_id == ^id and d.source in ["journey", "broadcast"],
        group_by: [d.node_id, d.status],
        select: {d.node_id, d.status, count(d.id)}
      )
      |> by_version(version, :journey_version)
      |> Repo.all()

    %{nodes: node_stats(counts, current, sends), totals: totals(id, version)}
  end

  # every published version (test snapshots are negative), or one
  defp by_version(q, version, f \\ :version)
  defp by_version(q, nil, f), do: from(x in q, where: field(x, ^f) > 0)
  defp by_version(q, v, f), do: from(x in q, where: field(x, ^f) == ^v)

  defp node_stats(counts, current, sends) do
    base = fn -> %{entered: 0, errors: 0, ports: %{}, active: 0, waiting: 0, sends: %{}} end

    acc =
      Enum.reduce(counts, %{}, fn {node, port, status, n}, acc ->
        Map.update(
          acc,
          node,
          count_into(base.(), port, status, n),
          &count_into(&1, port, status, n)
        )
      end)

    acc =
      Enum.reduce(current, acc, fn {node, state, n}, acc ->
        k = if state == "waiting", do: :waiting, else: :active
        Map.update(acc, node, Map.put(base.(), k, n), &Map.put(&1, k, n))
      end)

    Enum.reduce(sends, acc, fn {node, status, n}, acc ->
      Map.update(acc, node, %{base.() | sends: %{status => n}}, &put_in(&1, [:sends, status], n))
    end)
  end

  defp count_into(m, "", "error", n), do: %{m | entered: m.entered + n, errors: m.errors + n}
  defp count_into(m, "", _status, n), do: %{m | entered: m.entered + n}
  defp count_into(m, port, _status, n), do: %{m | ports: Map.update(m.ports, port, n, &(&1 + n))}

  defp totals(id, version) do
    rows =
      from(e in Enrollment,
        where: e.journey_id == ^id and e.test == false,
        group_by: e.state,
        select: {e.state, count(e.id), count(e.goal_reached_at)}
      )
      |> by_version(version)
      |> Repo.all()

    by_state = Map.new(rows, fn {s, n, _} -> {s, n} end)

    %{
      enrolled: Enum.sum(Map.values(by_state)),
      by_state: by_state,
      goal_reached: rows |> Enum.map(&elem(&1, 2)) |> Enum.sum()
    }
  end

  @doc """
  The audience estimate of a journey's draft (05 §16 publish dry run): `basis` `audience` (a broadcast block's
  audience, #417: its exact size and up to 10 members), `cohort` (the cohort's latest size and up to 10 members),
  `event` (the trigger event's 30-day volume, an upper bound on entries per day) or `api`.
  """
  @spec estimate(map(), Journey.t()) :: map()
  def estimate(env, %Journey{} = j) do
    {compiled, _, _} = Graph.check(env, j.draft)

    case {get_in(compiled, ["broadcast", "audience"]), compiled["trigger"]} do
      {%{} = a, _} -> audience_estimate(env, a)
      {_, trigger} -> trigger_estimate(env, trigger)
    end
  end

  defp audience_estimate(env, a) do
    with {:ok, %{audience: n}} <- Audience.count(env.id, a),
         {:ok, %{members: m}} <- Audience.page(env.id, a, nil, limit: 10) do
      %{basis: "audience", audience: n, entries_per_day: nil, sample: m}
    else
      _ -> %{basis: "audience", audience: nil, entries_per_day: nil, sample: []}
    end
  end

  defp trigger_estimate(env, trigger) do
    case trigger do
      %{"type" => t, "cohort" => coh} when t in ~w(cohort_entered cohort_exited broadcast) ->
        cohort_estimate(env, coh)

      %{"type" => "event", "event" => name} ->
        event_estimate(env, name)

      _ ->
        %{basis: "api", audience: nil, entries_per_day: nil, sample: []}
    end
  end

  defp cohort_estimate(env, coh) do
    size =
      case Ket.Cohorts.size_history(env.id, coh, 1) do
        [p | _] -> p.size
        [] -> nil
      end

    sample =
      with {:ok, c} <- Ket.Cohorts.get(env.project_id, coh),
           {:ok, %{members: m}} <- Ket.Cohorts.members(env.id, c, limit: 10) do
        m
      else
        _ -> []
      end

    %{basis: "cohort", audience: size, entries_per_day: nil, sample: sample}
  rescue
    _ -> %{basis: "cohort", audience: nil, entries_per_day: nil, sample: []}
  end

  defp event_estimate(env, name) do
    per_day =
      case Ket.Events.get_definition(env.project_id, name) do
        {:ok, d} -> Float.round(d.volume_30d / 30, 1)
        _ -> nil
      end

    %{basis: "event", audience: nil, entries_per_day: per_day, sample: []}
  end

  # --- node types ---------------------------------------------------------------------------------------------------

  @doc """
  The builder's palette: the built-in node types, then (with `env_id`) the custom nodes deployed in the env
  (`Ket.Messaging.Journeys.CustomNodes.palette/2`), each with `used_by`: the live and paused journeys whose
  published version uses it (`journey_id`, `journey_key`, `journey_name`, `version`, `node`, and `status`:
  `current` when the pinned schema hash matches, `compatible` when the definition changed in a way the run
  accepts, `mismatch` when those enrollments will take the error route with `schema_mismatch`).
  """
  @spec node_types(String.t() | nil) :: [map()]
  def node_types(env_id \\ nil)
  def node_types(nil), do: builtin_types()

  def node_types(env_id) do
    usage = custom_usage(env_id)

    builtin_types() ++
      for n <- CustomNodes.list(env_id) do
        used = for u <- Map.get(usage, n.slug, []), do: usage_entry(u, n)
        CustomNodes.palette(n, used)
      end
  end

  defp custom_usage(env_id) do
    from(j in Journey,
      join: v in JourneyVersion,
      on: v.journey_id == j.id and v.version == j.live_version,
      where: j.env_id == ^env_id and j.status in ["live", "paused"] and is_nil(j.deleted_at),
      order_by: j.key,
      select: {j.id, j.key, j.name, v.version, v.compiled}
    )
    |> Repo.all()
    |> Enum.flat_map(fn {id, key, name, ver, c} ->
      for {nid, %{"type" => "custom", "node" => slug} = cn} <- c["nodes"] || %{},
          do: {slug, %{id: id, key: key, name: name, version: ver, node: nid, compiled: cn}}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp usage_entry(u, n) do
    status =
      cond do
        u.compiled["schema_hash"] == n.schema_hash -> "current"
        CustomNodes.fits?(u.compiled, n.def) == :ok -> "compatible"
        true -> "mismatch"
      end

    %{
      journey_id: u.id,
      journey_key: u.key,
      journey_name: u.name,
      version: u.version,
      node: u.node,
      status: status
    }
  end

  defp builtin_types do
    [
      t("wait", "Wait", "clock", ~w(duration_ms until_local_time), ["next"]),
      t("wait_until", "Wait for event", "hourglass", ~w(event timeout_ms), [
        "next",
        "timeout_next"
      ]),
      t("branch", "Branch", "split", ~w(cases else), ["cases[].next", "else"]),
      t("split", "A/B split", "shuffle", ~w(arms), ["arms[].next"]),
      t("send", "Send message", "mail", ~w(channel template topic connection locale), ["next"]),
      t("in_app", "In-app message", "message-square", ~w(message survey ttl_ms), ["next"]),
      t(
        "action",
        "Action",
        "zap",
        ~w(action key value flag variant ttl_ms event properties connection data),
        ["next"]
      ),
      t("grant_offer", "Grant offer", "gift", ~w(offer value ttl_ms), ["next"]),
      t("exit", "Exit", "log-out", [], [])
    ]
  end

  defp t(type, name, icon, fields, outputs),
    do: %{type: type, name: name, icon: icon, fields: fields, outputs: outputs, custom: false}
end
