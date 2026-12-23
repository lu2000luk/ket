defmodule Ket.Otel.Forward do
  @moduledoc """
  Collector forwarding (21 §5.2, R-40, #402): received OTLP goes on to other backends, filtered, sampled, scrubbed and
  reshaped by ordered rules (`Ket.Otel.Forward.Rule`) per environment and destination. A destination is any install
  `Ket.Otel.Export.destinations/1` answers (`telemetry_sink`: `otlp`, the observability kinds and a Ket peer whose
  share takes pushes, 21 §9.4). One without rules receives nothing.

  The receiver marks the entries of an environment that has enabled rules (`fwd`, `Ket.Otel.Normalize`) and appends
  them to the edge WAL as always. On every edge node the WAL consumer group `:otel_forward`
  (`Ket.Ingest.WAL.Group`) runs one `Ket.Otel.Forward.Worker` per destination and environment with its own durable
  cursor, so a destination can be away for `max_lag` (`KET_FORWARD_MAX_LAG_S`, 900 s; `KET_FORWARD_MAX_LAG_BYTES`,
  512 MiB per node) without losing anything. Pulled telemetry (`include_pulled`) enters the WAL through `pulled/2`.

  With `otel.store: forward_only` nothing received is stored, so the setting needs an enabled rule and the last one
  cannot be turned off under it (`forward_only_ok/1`). What is then neither stored nor forwarded is counted as
  dropped by the receiver (`refused/4`): `loop` and, for a signal no rule takes, `unmatched`.

  Every write bumps the environment's ingest config (`Ket.Ingest.EnvConfig.changed/1`) and tells the groups
  (`topic/0`) after commit.
  """
  import Ecto.Query

  require Logger

  alias Ket.{Cluster, Error, Integrations, Repo, Tenancy}
  alias Ket.Ingest.{EnvConfig, WAL, Warnings}
  alias Ket.Otel.{Export, Settings}
  alias Ket.Otel.Forward.{Item, Rule, Worker}

  @header "x-ket-forwarded"
  @max_hops 8

  @typedoc "An Op target: `%{org_id, project_id, env_id, env}`."
  @type target :: map()

  # --- the forwarders -----------------------------------------------------------------------------------------------

  @doc "The PubSub topic of rule changes."
  @spec topic() :: String.t()
  def topic, do: "otel:forward"

  @doc """
  The `Ket.Ingest.WAL.children/1` entry of the edge role; `boot`: `forward_max_lag_s`, `forward_max_lag_bytes`,
  `forward_pending_bytes`. The forwarders' other bounds (`Ket.Otel.Forward.Worker.start_link/1`) come from
  `config :ket, Ket.Otel.Forward, worker: [...]`.
  """
  @spec consumer(keyword(), keyword()) :: {atom(), Supervisor.child_spec(), pos_integer()}
  def consumer(boot, opts \\ []) do
    max_lag_ms = 1_000 * (boot[:forward_max_lag_s] || 900)

    worker =
      [max_lag_ms: max_lag_ms, pending_bytes: boot[:forward_pending_bytes]]
      |> Keyword.merge(Application.get_env(:ket, __MODULE__, [])[:worker] || [])
      |> Keyword.merge(Keyword.get(opts, :worker, []))

    WAL.consumer(
      :otel_forward,
      {Worker, worker},
      Keyword.merge(
        [
          server: __MODULE__,
          members: &members/0,
          topics: [topic(), Integrations.topic()],
          max_lag_ms: max_lag_ms,
          max_bytes: boot[:forward_max_lag_bytes] || 512 * 1024 * 1024
        ],
        Keyword.delete(opts, :worker)
      )
    )
  end

  @doc """
  The forwarders this node runs: `%{"<int_>:<env_>" => %{env_id, inst, rules}}`, one per destination that has enabled
  rules and is on.
  """
  @spec members() :: {:ok, %{String.t() => map()}}
  def members do
    rules = Repo.all(from(r in Rule, where: r.enabled, order_by: [r.env_id, r.position, r.id]))
    {:ok, rules |> Enum.group_by(& &1.env_id) |> Enum.flat_map(&forwarders/1) |> Map.new()}
  end

  defp forwarders({env_id, rules}) do
    dests = destinations(env_id)
    unreachable(env_id, dests, rules)

    for {int_id, rules} <- Enum.group_by(rules, & &1.destination_id),
        inst = dests[int_id] do
      # only what shapes the data: an error time, or an install's pull cursor, is no change
      shapes = Enum.map(rules, &Map.take(&1, [:id | Rule.fields()]))
      {"#{int_id}:#{env_id}", %{env_id: env_id, inst: Map.delete(inst, :cursor), rules: shapes}}
    end
  end

  defp destinations(env_id), do: Map.new(Export.destinations(env_id), &{&1.id, &1})

  # every destination off or gone while nothing is stored: the telemetry is lost, and someone should hear it
  defp unreachable(env_id, dests, rules) do
    if not Enum.any?(rules, &is_map_key(dests, &1.destination_id)) and
         store(Tenancy.get_environment(env_id)) == "forward_only" do
      Logger.warning("#{env_id} is forward only and none of its destinations is on")
      Warnings.record(env_id, "otel_forward_no_destination", "", 1)
    end
  end

  @doc "Stores the newest error per rule (`nil`: not about one rule)."
  @spec record_errors(%{(String.t() | nil) => String.t()}) :: :ok
  def record_errors(problems) do
    for {id, msg} <- problems, id != nil do
      Repo.update_all(from(r in Rule, where: r.id == ^id),
        set: [last_error: String.slice(msg, 0, 500), last_error_at: DateTime.utc_now()]
      )
    end

    :ok
  end

  @doc """
  Hands newly pulled items (`Ket.Otel.Import`, already stored) to the forwarders: into this node's WAL, or an edge
  node's when this one runs no edge role. Lossy when no edge node answers (counted as dropped, reason `no_wal`).
  """
  @spec pulled(String.t(), [{atom(), map()}]) :: :ok
  def pulled(_env_id, []), do: :ok

  def pulled(env_id, entries) do
    entries = for {k, c} <- entries, do: {:otel_forward, {k, Map.put(c, :fwd, %{via: []})}}

    if WAL.append(env_id, entries) != :ok and remote_append(env_id, entries) != :ok do
      Logger.warning(
        "#{length(entries)} pulled items of #{env_id} were not forwarded: no edge node"
      )

      :telemetry.execute([:ket, :otel, :forward, :dropped], %{items: length(entries)}, %{
        signal: "pulled",
        reason: "no_wal"
      })
    end

    :ok
  end

  @doc """
  Hands an incident that started firing or was resolved to the forwarders with `alerts` rules (21 §9.4): of its
  environment, or of every environment of its project or org when it has none (the peer keeps one incident per id).
  `inc`: `org_id`, `project_id`, `env_id` and `alert`, the JSON the peer takes.
  """
  @spec alert(map()) :: :ok
  def alert(%{alert: json} = inc) do
    at = System.os_time(:millisecond)

    for env_id <- alert_envs(inc), do: pulled(env_id, [Item.alert(json, at)])
    :ok
  end

  defp alert_envs(inc) do
    rules =
      Repo.all(from(r in Rule, where: r.enabled, select: {r.env_id, r.signals}))

    for {env_id, signals} <- rules,
        "alerts" in signals,
        in_scope?(env_id, inc),
        uniq: true,
        do: env_id
  end

  defp in_scope?(env_id, %{env_id: id}) when is_binary(id), do: env_id == id

  defp in_scope?(env_id, inc) do
    with %{project_id: project_id} <- Tenancy.get_environment(env_id),
         %{org_id: org_id} <- Tenancy.get_project(project_id) do
      org_id == inc.org_id and inc.project_id in [nil, project_id]
    else
      _ -> false
    end
  end

  defp remote_append(env_id, entries) do
    case Cluster.members(:edge) -- [node()] do
      [] -> :error
      nodes -> :erpc.call(Enum.random(nodes), WAL, :append, [env_id, entries], 15_000)
    end
  catch
    _, _ -> :error
  end

  # --- loops --------------------------------------------------------------------------------------------------------

  @doc "The environments in an `x-ket-forwarded` header."
  @spec via(String.t() | nil) :: [String.t()]
  def via(nil), do: []

  def via(header) do
    header
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&match?({:ok, _}, Ket.ID.decode(&1, "env")))
    |> Enum.take(@max_hops)
  end

  @doc "Whether telemetry that came through `via` must not be forwarded by `env_id` (again)."
  @spec loop?([String.t()], String.t()) :: boolean()
  def loop?(via, env_id), do: env_id in via or length(via) >= @max_hops

  @doc "The header that tells a Ket at the other end where the telemetry has been."
  @spec headers([String.t()], String.t()) :: map()
  def headers(via, env_id),
    do: %{@header => [env_id | via] |> Enum.uniq() |> Enum.take(@max_hops) |> Enum.join(",")}

  @doc """
  Counts `n` items of `signal` the receiver did not hand to the forwarders: `loop` (`loop?/2`) or `unmatched` (no
  enabled rule takes the signal). Stored items are not lost, so only a loop is counted for them
  (`[:ket, :otel, :forward, :looped]`); under `forward_only` they are dropped, with an ingestion warning.
  """
  @spec refused(String.t(), atom(), String.t(), {non_neg_integer(), boolean()}) :: :ok
  def refused(_env_id, _signal, _reason, {0, _stored?}), do: :ok

  def refused(env_id, signal, reason, {n, stored?}) do
    if reason == "loop",
      do:
        :telemetry.execute([:ket, :otel, :forward, :looped], %{items: n}, %{signal: "#{signal}"})

    if not stored? do
      Warnings.record(env_id, "otel_forward_dropped", reason, n)

      :telemetry.execute([:ket, :otel, :forward, :dropped], %{items: n}, %{
        signal: "#{signal}",
        reason: reason
      })
    end

    :ok
  end

  # --- rules --------------------------------------------------------------------------------------------------------

  @doc "A page of `env_id`'s rules by destination and position; `opts`: `limit`, `after`, `destination`."
  @spec list(String.t(), keyword()) :: {:ok, {[Rule.t()], String.t() | nil}} | {:error, Error.t()}
  def list(env_id, opts) do
    q = from(r in Rule, where: r.env_id == ^env_id)

    with {:ok, q} <- of_destination(q, opts[:destination]) do
      Repo.Page.query(
        q,
        [asc: :destination_id, asc: :position, asc: :id],
        opts[:limit],
        opts[:after]
      )
    end
  end

  defp of_destination(q, nil), do: {:ok, q}

  defp of_destination(q, id) do
    case Ket.ID.decode(id, "int") do
      {:ok, _} -> {:ok, from(r in q, where: r.destination_id == ^id)}
      :error -> {:error, Error.new(:invalid_input, "destination is an int_ id")}
    end
  end

  @doc "One rule of `env_id`."
  @spec get(String.t(), String.t()) :: {:ok, Rule.t()} | {:error, Error.t()}
  def get(env_id, id) do
    with {:ok, _} <- Ket.ID.decode(id, "fwr"),
         %Rule{} = r <- Repo.get_by(Rule, id: id, env_id: env_id) do
      {:ok, r}
    else
      nil -> {:error, Error.new(:not_found, "no forward rule #{id} in this environment")}
      :error -> {:error, Error.new(:invalid_input, "id is a fwr_ id (forward_rules.list)")}
    end
  end

  @doc """
  The destinations of `target` by id: `%{id => %{name, kind, status, signals}}` (`status`: `on`, or `off` when the
  install is disabled here or lacks a credential), for a rule's view.
  """
  @spec destination_views(target()) :: %{String.t() => map()}
  def destination_views(target) do
    on = destinations(target.env_id)

    for %{row: r} <- Integrations.list(target), "telemetry_sink" in r.provides, into: %{} do
      status = if is_map_key(on, r.id), do: "on", else: "off"
      {r.id, %{name: r.name, kind: r.kind, status: status, signals: Export.receives(r)}}
    end
  end

  @doc "The install `ref` (an `int_` id or a name) when it can be a destination in `target`."
  @spec destination(target(), String.t() | nil) :: {:ok, map()} | {:error, Error.t()}
  def destination(target, ref) do
    views = destination_views(target)

    case Enum.find(views, fn {id, v} -> id == ref or v.name == ref end) do
      {id, v} ->
        {:ok, Map.put(v, :id, id)}

      nil ->
        {:error,
         Error.new(
           :invalid_input,
           "destination: no integration #{inspect(ref)} here can receive telemetry; create one of an observability kind (otlp, tempo, loki, …) first",
           %{field: "destination", destinations: views |> Map.values() |> Enum.map(& &1.name)}
         )}
    end
  end

  @doc """
  Creates a rule from `destination` (an id or a name), the definition (`Rule.parse/1`; `signals`
  default to all the destination receives) and `position` (0-based; default last; the rules from it on move down one).
  """
  @spec create(target(), map(), String.t()) :: {:ok, Rule.t()} | {:error, Error.t()}
  def create(target, attrs, created_by) do
    with {:ok, dest} <- destination(target, attrs["destination"]),
         {:ok, fields} <-
           Rule.parse(Map.update(attrs, "signals", dest.signals, &(&1 || dest.signals))),
         :ok <- supported(dest, fields.signals) do
      fields = Map.merge(fields, %{destination_id: dest.id, created_by: created_by})
      write(target.env_id, fn -> insert(target, fields, attrs["position"]) end)
    end
  end

  defp insert(target, fields, position) do
    others = ordered(target.env_id, fields.destination_id)

    with :ok <- room(target, fields.destination_id, length(others)) do
      pos = clamp(position, length(others))
      shift(others, pos)
      fields = Map.merge(fields, %{env_id: target.env_id, position: pos})
      {:ok, Repo.insert!(struct(Rule, fields))}
    end
  end

  defp supported(dest, signals) do
    if signals -- dest.signals == [],
      do: :ok,
      else:
        {:error,
         Error.new(
           :invalid_input,
           "signals: #{dest.name} (#{dest.kind}) receives #{Enum.join(dest.signals, ", ")} only",
           %{field: "signals"}
         )}
  end

  defp room(target, dest_id, n) do
    s = settings(target.env_id)

    used =
      from(r in Rule,
        where: r.env_id == ^target.env_id and r.destination_id != ^dest_id,
        select: r.destination_id
      )
      |> Repo.all()
      |> Enum.uniq()

    cond do
      n >= s["max_forward_rules"] ->
        {:error,
         Error.new(
           :conflict,
           "this destination has #{n} forward rules, the most allowed; delete one or raise max_forward_rules (otel_settings.update)"
         )}

      length(used) >= s["max_forward_destinations"] ->
        {:error,
         Error.new(
           :conflict,
           "this environment forwards to #{length(used)} destinations, the most allowed; delete one's rules or raise max_forward_destinations (otel_settings.update)"
         )}

      true ->
        :ok
    end
  end

  @doc """
  Changes the given fields of a rule, validated whole; `{:ok, rule, changes}`. `opts` (also of `delete/3` and
  `reorder/4`): `raw: false` refuses a change that would hand more items to an enabled `raw` rule, for an actor who
  may not read PII.
  """
  @spec update(target(), String.t(), map(), keyword()) ::
          {:ok, Rule.t(), map()} | {:error, Error.t()}
  def update(target, id, attrs, opts \\ []) do
    with {:ok, rule} <- get(target.env_id, id),
         {:ok, fields} <- rule |> Rule.definition() |> Map.merge(attrs) |> Rule.parse(),
         :ok <- still_receives(target, rule, fields, attrs) do
      changes =
        for {k, v} <- fields, Map.get(rule, k) != v, into: %{}, do: {k, [Map.get(rule, k), v]}

      write(target.env_id, fn -> save(rule, fields, changes, opts) end)
    end
  end

  defp save(rule, fields, changes, opts) do
    rules = ordered(rule.env_id, rule.destination_id)
    changed = Enum.map(rules, &if(&1.id == rule.id, do: Map.merge(&1, fields), else: &1))

    with :ok <- covered(rules, changed, opts),
         {:ok, r} <- rule |> Ecto.Changeset.change(fields) |> Repo.update(),
         :ok <- keeps_one(rule.env_id),
         do: {:ok, r, changes}
  end

  defp still_receives(_target, _rule, _fields, attrs) when not is_map_key(attrs, "signals"),
    do: :ok

  defp still_receives(target, rule, fields, _attrs) do
    case destination(target, rule.destination_id) do
      {:ok, dest} -> supported(dest, fields.signals)
      # a deleted install: the rule is inert and stays editable
      {:error, _} -> :ok
    end
  end

  @doc "Deletes a rule; the later ones of its destination move up."
  @spec delete(target(), String.t(), keyword()) :: {:ok, Rule.t()} | {:error, Error.t()}
  def delete(target, id, opts \\ []) do
    write(target.env_id, fn ->
      with {:ok, rule} <- get(target.env_id, id),
           rules = ordered(rule.env_id, rule.destination_id),
           rest = Enum.reject(rules, &(&1.id == rule.id)),
           :ok <- covered(rules, rest, opts),
           do: remove(rule, rest)
    end)
  end

  defp remove(rule, rest) do
    Repo.delete!(rule)
    renumber(rest)
    with :ok <- keeps_one(rule.env_id), do: {:ok, rule}
  end

  @doc "Sets the order of a destination's rules: `ids` lists each of them once."
  @spec reorder(target(), String.t(), [String.t()], keyword()) ::
          {:ok, [Rule.t()]} | {:error, Error.t()}
  def reorder(target, destination, ids, opts \\ []) do
    with {:ok, dest} <- destination(target, destination),
         do: write(target.env_id, fn -> order(ordered(target.env_id, dest.id), ids, opts) end)
  end

  defp order(rules, ids, opts) do
    by_id = Map.new(rules, &{&1.id, &1})

    if Enum.sort(ids) == Enum.sort(Map.keys(by_id)) do
      new = Enum.map(ids, &Map.fetch!(by_id, &1))
      with :ok <- covered(rules, new, opts), do: {:ok, renumber(new)}
    else
      {:error,
       Error.new(
         :invalid_input,
         "ids must list every forward rule of the destination exactly once (forward_rules.list)"
       )}
    end
  end

  # the first match decides: a rule that goes from in front of a raw one, or matches other items there, lets more
  # leave as received
  defp covered(old, new, opts) do
    exposed? =
      Enum.any?(new, fn r ->
        r.enabled and r.pii["mode"] == "raw" and in_front(old, r) -- in_front(new, r) != []
      end)

    if exposed? and opts[:raw] == false, do: {:error, raw_forbidden()}, else: :ok
  end

  defp in_front(rules, raw) do
    for r <- Enum.take_while(rules, &(&1.id != raw.id)),
        r.enabled,
        do: {r.id, r.signals, r.filter, r.include_pulled}
  end

  @doc "The error for an actor without `pii:read` whose change sends data as received."
  @spec raw_forbidden() :: Error.t()
  def raw_forbidden do
    Error.new(
      :forbidden,
      "this change makes a rule with pii.mode raw send (more) data the PII policy hides: it needs the permission pii:read",
      %{permission: "pii:read"}
    )
  end

  # the write, the ingest config version and, after commit, the forwarders' reload
  defp write(env_id, fun) do
    Repo.transact_write(fn ->
      # two writers of one environment take turns: positions and the forward_only guard read what they change
      Tenancy.lock_environment(Tenancy.get_environment(env_id))

      case fun.() do
        {:error, _} = error ->
          error

        {:ok, r, changes} ->
          changed(env_id)
          {:ok, {r, changes}}

        {:ok, _} = ok ->
          changed(env_id)
          ok
      end
    end)
    |> case do
      {:ok, {%Rule{} = r, changes}} -> {:ok, r, changes}
      other -> other
    end
  end

  @doc "Tells every edge node that the rules or the forwarding settings of `env_id` changed (after commit)."
  @spec changed(String.t()) :: :ok
  def changed(env_id) do
    EnvConfig.changed(env_id)
    Repo.after_commit(fn -> Phoenix.PubSub.broadcast(Ket.PubSub, topic(), :forward_changed) end)
  end

  defp ordered(env_id, dest_id) do
    Repo.all(
      from(r in Rule,
        where: r.env_id == ^env_id and r.destination_id == ^dest_id,
        order_by: [asc: r.position, asc: r.id]
      )
    )
  end

  defp shift(rules, from) do
    for r <- rules, r.position >= from do
      Repo.update_all(from(x in Rule, where: x.id == ^r.id), set: [position: r.position + 1])
    end
  end

  defp renumber(rules) do
    rules
    |> Enum.with_index()
    |> Enum.map(fn {r, i} ->
      if r.position != i,
        do: Repo.update_all(from(x in Rule, where: x.id == ^r.id), set: [position: i])

      %{r | position: i}
    end)
  end

  defp clamp(p, n) when is_integer(p), do: p |> max(0) |> min(n)
  defp clamp(_, n), do: n

  # --- forward_only -------------------------------------------------------------------------------------------------

  @doc "Whether `target` may set `otel.store: forward_only`: an enabled rule must lead somewhere."
  @spec forward_only_ok(target()) :: :ok | {:error, Error.t()}
  def forward_only_ok(target) do
    on = destinations(target.env_id)

    if Enum.any?(enabled(target.env_id), &is_map_key(on, &1)),
      do: :ok,
      else:
        {:error,
         Error.new(
           :conflict,
           "store: forward_only would drop everything: no enabled forward rule leads to an integration that is on. Create one first (forward_rules.create)",
           %{field: "store"}
         )}
  end

  @doc """
  The signals `env_id` neither stores nor forwards: under `store: forward_only` those without an enabled rule of a
  destination that is on; `[]` when everything is stored.
  """
  @spec lost_signals(map()) :: [String.t()]
  def lost_signals(env) do
    if store(env) == "forward_only" do
      on = destinations(env.id)
      rules = Repo.all(from(r in Rule, where: r.env_id == ^env.id and r.enabled))
      taken = for r <- rules, is_map_key(on, r.destination_id), s <- r.signals, do: s
      Enum.map(Ket.Otel.signals(), &Atom.to_string/1) -- taken
    else
      []
    end
  end

  defp keeps_one(env_id) do
    if enabled(env_id) == [] and store(Tenancy.get_environment(env_id)) == "forward_only",
      do:
        {:error,
         Error.new(
           :conflict,
           "this is the last enabled forward rule of an environment that stores nothing (forward_only): set store: all first (otel_settings.update)"
         )},
      else: :ok
  end

  defp enabled(env_id),
    do:
      Repo.all(
        from(r in Rule, where: r.env_id == ^env_id and r.enabled, select: r.destination_id)
      )

  defp store(nil), do: "all"
  defp store(env), do: Settings.effective((env.settings || %{})["otel"])["store"]

  defp settings(env_id),
    do: Settings.effective((Tenancy.get_environment(env_id).settings || %{})["otel"])
end
