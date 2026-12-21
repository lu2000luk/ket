defmodule Ket.Ops.PeerGate do
  @moduledoc """
  What another Ket instance may call with its share key (21 §8.1), checked by `Ket.Ops` before every Op of a
  `:peer` actor. The key has no authority of its own: `check/3` returns the actor with the scopes of this one call,
  or why not (`forbidden` with `details.reason` and the setting to change).

  In order: the protocol (`426 peer_upgrade_required`), the pinned identity (`peer_identity_changed`, or
  `precondition_failed` before the first `peering.hello`), then `deny/2`:

    * `not_shareable`: org-level and admin permissions, credentials (`sensitive`, `secret_output`),
      approvals and specials other than `pii:read` / `messaging:send` are never shared
    * `mode`: a `read` share runs only `risk: :read` Ops of a read permission
    * `allow_destructive`: destructive, irreversible and egress Ops, and those marked for confirmation
    * `data_kinds`: every kind the Op reads or writes (`kinds/1`) must be shared
    * `ops`: the Op must match a pattern; without patterns, every read Op of the shared kinds is allowed, except the
      ones that spend AI budget (`@costly`)
    * `sql`: the raw SQL Ops need `sql: true`; they reach every table, so also every kind that has rows
    * `row_filter`: an Op that reads a filtered kind is refused, because Ops do not apply row filters
      (`peering.query` does, #412)

  Projects and environments are `Ket.Authz`'s check; `pii: masked` leaves out `pii:read`, so results mask as for a
  member without it.
  """
  alias Ket.{Actor, Authz, Error, Peering}
  alias Ket.Keys.Grants
  alias Ket.Ops.PeerSchemas
  alias Ket.Peering.{Filters, Shares}

  @own ~w(peering.hello peering.ops)
  # raw SQL (and the ES query DSL) can name any table
  @sql_ops ~w(sql obs.es_search)
  # they call an AI provider on this instance's bill: only when a pattern names them
  @costly ~w(insights.ask insights.summarize sql.assist)

  # ways around the gate, other credentials, and decisions a person of this instance takes
  @never ~w(ops.call shares.view shares.export report_runs.view approval_requests.approve
    approval_requests.reject deploy_requests.approve deploy_requests.reject proposals.approve
    proposals.reject agent.proposals_decide agent.proposals_undo)

  # data kinds by Op name or resource, the longest first; else by the permission's resource
  @by_name %{
    "events" => ["events"],
    "ingest" => ["events"],
    "event_permissions" => ["events"],
    "findings" => ["insights", "events"],
    "live_metrics" => ["events"],
    "users" => ["users"],
    "users.timeline" => ["users", "events"],
    "users.event_counts" => ["users", "events"],
    "otel_traces" => ["traces"],
    "obs.traceql" => ["traces"],
    "otel_logs" => ["logs"],
    "obs.logql" => ["logs"],
    "otel_metrics" => ["metrics"],
    "product_metrics" => ["metrics"],
    "krm_metrics" => ["metrics"],
    "obs.promql" => ["metrics"],
    "obs" => ["traces", "logs", "metrics"],
    "obs_api" => ["traces", "logs", "metrics"],
    "otel_settings" => ["traces", "logs", "metrics"],
    "tracing_settings" => ["traces"],
    "request_traces" => ["request_traces"],
    "request_trace_settings" => ["request_traces"],
    "railway_edge" => ["request_traces"],
    "ai_requests" => ["ai_requests"],
    "ai_spend" => ["ai_requests"],
    "ai_conversations" => ["ai_requests"],
    "ai_jobs" => ["ai_requests"],
    "ai_batches" => ["ai_requests"],
    "ai_satisfaction" => ["ai_requests"],
    "ai_online_evals" => ["ai_requests"],
    "cohorts.members" => ["cohorts", "users"],
    "cohorts.member_of" => ["cohorts", "users"],
    "cohorts.export" => ["cohorts", "users"],
    "insights.list" => ["insights"],
    "insights.get" => ["insights"],
    "insights.run" => ["insights"],
    "dashboards.variable_values" => ["insights", "events"],
    "dashboards" => ["insights"],
    "annotations" => ["insights"],
    "digests" => ["insights"],
    "reports" => ["insights"],
    "report_runs" => ["insights"],
    # ad hoc queries over events
    "insights" => ["insights", "events"],
    "attribution" => ["insights", "events"],
    "landing_pages" => ["insights", "events"],
    "campaigns" => ["insights", "events"],
    "revenue" => ["insights", "events"]
  }
  @by_permission %{
    "events" => ["events"],
    "users" => ["users"],
    "crashes" => ["crashes"],
    "issues" => ["crashes"],
    "feedback" => ["feedback"],
    "insights" => ["insights"],
    "flags" => ["flags"],
    "cohorts" => ["cohorts"],
    "computed" => ["computed"]
  }

  @doc "The data kinds Op `op` reads or writes; `[]` for configuration and other Ops outside the kinds."
  @spec kinds(Ket.Op.t()) :: [String.t()]
  def kinds(op) do
    [resource, _] = String.split(op.name, ".")

    cond do
      sql?(op) -> Filters.tables() |> Map.keys() |> Enum.sort()
      k = @by_name[op.name] || @by_name[resource] -> k
      true -> Map.get(@by_permission, hd(String.split(op.permission, ":")), [])
    end
  end

  defp sql?(op), do: op.name in @sql_ops or hd(String.split(op.name, ".")) in @sql_ops

  @doc """
  The actor allowed to run `op`, or the error. Actors of other kinds pass unchanged, except on the Ops only a share
  key may call.
  """
  @spec check(Actor.t(), Ket.Op.t(), keyword()) :: {:ok, Actor.t()} | {:error, Error.t()}
  def check(%Actor{kind: :peer, share: share} = actor, op, opts) do
    peer = opts[:peer] || %{}

    with :ok <- protocol(peer[:protocol]),
         :ok <- identity(op, share.peer_instance_id, peer[:instance_id]),
         :ok <- allowed(share, op) do
      scopes = if share.pii == "raw", do: [op.permission, "pii:read"], else: [op.permission]
      {:ok, %{actor | scopes: scopes, on_behalf_of: share.peer_instance_id || peer[:instance_id]}}
    end
  end

  def check(_actor, %{name: name}, _opts) when name in @own,
    do:
      {:error,
       Error.new(:forbidden, "#{name} takes the share key (ket_shr_…) another Ket instance gave")}

  def check(actor, _op, _opts), do: {:ok, actor}

  @doc "`:ok`, or `peer_upgrade_required` for a protocol older than this instance serves (nil: not named)."
  @spec protocol(integer() | nil) :: :ok | {:error, Error.t()}
  def protocol(nil), do: :ok

  def protocol(v) do
    {oldest, current} = Peering.Instance.protocols()

    if v >= oldest,
      do: :ok,
      else:
        {:error,
         Error.new(
           :peer_upgrade_required,
           "this Ket needs peering protocol #{oldest} or newer, the request speaks #{v}: upgrade the calling instance",
           %{
             min_protocol: oldest,
             protocol: current,
             ket_version: Peering.Instance.version()
           }
         )}
  end

  # hello pins, everything else needs the pinned instance
  defp identity(%{name: "peering.hello"}, _pinned, _instance), do: :ok

  defp identity(_op, nil, _instance),
    do:
      {:error,
       Error.new(
         :precondition_failed,
         "call GET /api/v1/peering/hello first: the share is pinned to the instance that says hello",
         %{reason: "handshake_required"}
       )}

  defp identity(_op, id, id), do: :ok
  defp identity(_op, _pinned, _other), do: {:error, Shares.identity_changed()}

  defp allowed(_share, %{name: name}) when name in @own, do: :ok

  defp allowed(share, op) do
    case deny(share, op) do
      nil ->
        :ok

      {reason, fix} ->
        {:error,
         Error.new(
           :forbidden,
           "the share \"#{share.name}\" does not allow #{op.name}: #{fix} (an admin of the sharing instance changes it with ket_shares.update)",
           %{reason: reason, op: op.name}
         )}
    end
  end

  # in the order they are reported
  @rules ~w(not_shareable mode allow_destructive data_kinds sql ops row_filter)

  @doc "Why `share` does not allow `op`: `{reason, what to change}`, or nil when it does."
  @spec deny(map(), Ket.Op.t()) :: {String.t(), String.t()} | nil
  def deny(share, op) do
    kinds = kinds(op)

    Enum.find_value(@rules, fn rule ->
      with fix when is_binary(fix) <- refuse(rule, share, op, kinds), do: {rule, fix}
    end)
  end

  defp refuse("not_shareable", _share, op, _kinds),
    do: unless_ok(shareable?(op), "this Op is never shared")

  defp refuse("mode", share, op, _kinds),
    do: unless_ok(mode?(share, op), "its mode is read, this Op writes")

  defp refuse("allow_destructive", share, op, _kinds) do
    ok = share.allow_destructive or not risky?(op)
    unless_ok(ok, "this Op is #{op.risk} and allow_destructive is off")
  end

  defp refuse("data_kinds", share, _op, kinds) do
    missing = kinds -- share.data_kinds
    unless_ok(missing == [], "add #{Enum.join(missing, ", ")} to its data_kinds")
  end

  defp refuse("sql", share, op, _kinds),
    do: unless_ok(share.sql or not sql?(op), "its sql setting is off")

  defp refuse("ops", share, op, kinds),
    do: unless_ok(matches?(share, op, kinds), "no pattern in its ops matches")

  defp refuse("row_filter", share, _op, kinds) do
    filtered = Enum.filter(Filters.closure(kinds), &is_map_key(share.row_filters, &1))

    unless_ok(
      filtered == [],
      "#{Enum.join(filtered, ", ")} has a row filter, which Ops do not apply"
    )
  end

  defp unless_ok(ok, fix), do: if(ok, do: nil, else: fix)

  defp shareable?(op) do
    Authz.shareable?(op.permission) and not op.sensitive and not op.secret_output and
      op.scope != :instance and op.toolset != :peering and
      op.name not in @never
  end

  defp mode?(%{mode: mode}, _op) when mode in ["read_write", :read_write], do: true

  # some read Ops of a write permission run code or call out (a scratch run, a prompt test)
  defp mode?(_share, op), do: op.risk == :read and String.ends_with?(op.permission, ":read")

  defp risky?(op), do: op.risk in [:destructive, :irreversible, :egress] or op.confirm != :never

  defp matches?(%{ops: nil}, op, kinds),
    do:
      kinds != [] and op.risk == :read and String.ends_with?(op.permission, ":read") and
        op.name not in @costly

  defp matches?(%{ops: patterns}, op, _kinds),
    do: Enum.any?(patterns, &Grants.glob?(String.split(&1, "*"), op.name))

  @doc "Every Op `share` (a `Ket.Peering.Share`, an actor's scope or share fields) allows, by name."
  @spec ops(map()) :: [Ket.Op.t()]
  def ops(share) do
    share = gated(share)
    Ket.Ops.all() |> Enum.filter(&(deny(share, &1) == nil)) |> Enum.sort_by(& &1.name)
  end

  @doc "The patterns of `share.ops` that allow nothing under the rest of the share."
  @spec idle_patterns(map()) :: [String.t()]
  def idle_patterns(%{ops: nil}), do: []

  def idle_patterns(%{ops: patterns} = share),
    do: Enum.filter(patterns, &(ops(Map.put(share, :ops, [&1])) == []))

  @doc "Why `pattern` of `share` allows nothing: the first Op it names and what refuses it; nil when it names none."
  @spec why_idle(map(), String.t()) :: {String.t(), String.t()} | nil
  def why_idle(share, pattern) do
    share = gated(Map.put(share, :ops, [pattern]))
    parts = String.split(pattern, "*")

    with %{} = op <-
           Ket.Ops.all() |> Enum.sort_by(& &1.name) |> Enum.find(&Grants.glob?(parts, &1.name)),
         {_, fix} <- deny(share, op),
         do: {op.name, fix}
  end

  # the share fields the gate reads, for scopes that have not got all of them (a pairing request)
  defp gated(share),
    do:
      Map.merge(
        %{allow_destructive: false, row_filters: %{}, sql: true},
        Map.delete(share, :__struct__)
      )

  @doc """
  An input error of a peer whose cached schema (`ket-op-schema`) is not ours: `details.reason` says
  `peer_schema_mismatch`, `details.fields` the paths, `details.schema_hash` the schema to fetch (21 §8.4).
  """
  @spec mismatch({:error, Error.t()} | {:ok, term()}, Actor.t(), Ket.Op.t(), keyword()) ::
          {:error, Error.t()} | {:ok, term()}
  def mismatch({:error, %Error{code: :invalid_input} = e}, %Actor{kind: :peer}, op, opts) do
    sent = (opts[:peer] || %{})[:op_schema]
    ours = PeerSchemas.hash(op)

    if is_binary(sent) and sent != ours do
      details =
        Map.merge(e.details, %{
          reason: "peer_schema_mismatch",
          fields: Enum.map(e.details[:errors] || [], & &1.path),
          schema_hash: ours
        })

      {:error,
       %{
         e
         | details: details,
           message: "#{e.message}: its schema here differs from the one the caller knows"
       }}
    else
      {:error, e}
    end
  end

  def mismatch(result, _actor, _op, _opts), do: result

  @doc "Runs `fun` in one of the share's concurrency slots (`concurrent_queries`); the handshake is not counted."
  def slot(%Actor{kind: :peer, share: share}, %{name: name}, fun) when name not in @own,
    do: Peering.slot(share, fun)

  def slot(_actor, _op, fun), do: fun.()
end
