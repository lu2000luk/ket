defmodule Ket.Backups.Plans do
  @moduledoc """
  Backup plans (13 §7.1, §7.2): CRUD, validation, the next cron fires and the default plan.

  A plan's `schedule` (5-field cron in `timezone`, nil = manual only) sets `next_run_at`; `verify.deep_cron`
  (default weekly, Sunday 04:00) sets `next_verify_at`; the minute tick (`Ket.Backups.Jobs.Tick`) runs what is due
  and moves both to their next fire (a missed fire runs once, late). A passphrase is kept wrapped by the vault
  (`passphrase_enc`, AAD `ket-backup-plan:<id>`); a scheduled passphrase plan needs one. The default plan (instance
  scope, logical, zstd 3, keyring encryption, daily 02:00) is seeded once, disabled until a destination is chosen.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Backups.{Destination, Plan, Retention}
  alias Ket.Repo
  alias Ket.Repo.Page
  alias Ket.Scripts.Schedules

  @verify_levels ~w(none header full)
  @fields ~w(name destination include compression encryption passphrase schedule timezone retention verify
             download_ttl_h enabled)

  @doc "A page of `org_id`'s plans by name; filters: `scope`, `project_id`, `env_id`."
  @spec list(String.t(), map(), pos_integer() | nil, String.t() | nil) ::
          {:ok, {[Plan.t()], String.t() | nil}} | {:error, Ket.Error.t()}
  def list(org_id, filters, limit, cursor) do
    q = from(p in Plan, where: p.org_id == ^org_id and is_nil(p.deleted_at))
    q = if s = filters[:scope], do: from(p in q, where: p.scope == ^s), else: q
    q = if pr = filters[:project_id], do: from(p in q, where: p.project_id == ^pr), else: q
    q = if e = filters[:env_id], do: from(p in q, where: p.env_id == ^e), else: q
    Page.query(q, [asc: :name, asc: :id], limit, cursor)
  end

  @doc "The plan `id` of `org_id` (not deleted)."
  @spec get(String.t(), String.t()) :: {:ok, Plan.t()} | {:error, Ket.Error.t()}
  def get(org_id, id) do
    case Repo.get_by(Plan, id: id, org_id: org_id) do
      %Plan{deleted_at: nil} = p -> {:ok, p}
      _ -> {:error, Ket.Error.new(:not_found, "backup plan not found")}
    end
  rescue
    Ecto.Query.CastError -> {:error, Ket.Error.new(:not_found, "backup plan not found")}
  end

  @doc """
  Creates a plan of `scope` (`%{kind, org_id, project_id, env_id}`) from `attrs` (string keys: `name`,
  `destination`, `include`, `compression`, `encryption`, `passphrase`, `schedule`, `timezone`, `retention`,
  `verify`, `download_ttl_h`, `enabled`).
  """
  @spec create(map(), map(), String.t(), DateTime.t()) ::
          {:ok, Plan.t()} | {:error, Ket.Error.t()}
  def create(scope, attrs, created_by, now \\ DateTime.utc_now()) do
    base = %Plan{
      id: Ket.ID.generate("bpl"),
      org_id: scope.org_id,
      project_id: scope[:project_id],
      env_id: scope[:env_id],
      scope: to_string(scope.kind),
      created_by: created_by,
      retention: Retention.defaults(),
      verify: %{"after_upload" => "header", "deep_cron" => "0 4 * * 0"}
    }

    with {:ok, changes} <- validate(base, attrs, now) do
      {:ok, Repo.insert!(struct(base, changes))}
    end
  end

  @doc "Updates plan `plan` with `attrs` (the `create/4` keys; given keys only)."
  @spec update(Plan.t(), map(), DateTime.t()) :: {:ok, Plan.t()} | {:error, Ket.Error.t()}
  def update(%Plan{} = plan, attrs, now \\ DateTime.utc_now()) do
    with {:ok, changes} <- validate(plan, attrs, now) do
      {:ok, plan |> Ecto.Changeset.change(changes) |> Repo.update!()}
    end
  end

  @doc "Soft-deletes a plan; its backups stay in the catalog and at their destination."
  @spec delete(Plan.t()) :: {:ok, Plan.t()}
  def delete(%Plan{} = plan),
    do:
      {:ok,
       plan
       |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(), enabled: false)
       |> Repo.update!()}

  # --- validation -------------------------------------------------------------------------------------------------

  defp validate(plan, attrs, now) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    with :ok <- known(attrs),
         merged = merged(plan, attrs),
         {:ok, name} <- name(merged["name"]),
         {:ok, dest} <- Destination.normalize(merged["destination"]),
         {:ok, spec} <- spec_check(plan, merged, dest),
         {:ok, expr, tz} <- schedule(merged["schedule"], merged["timezone"]),
         {:ok, retention} <- retention(merged["retention"]),
         {:ok, verify, vexpr} <- verify(merged["verify"]),
         {:ok, ttl} <- ttl(merged["download_ttl_h"]),
         {:ok, pass_enc} <- passphrase(plan, attrs, spec),
         :ok <- scheduled_passphrase(expr, spec, pass_enc),
         :ok <- native(plan, spec, dest) do
      enabled = merged["enabled"] != false

      {:ok,
       %{
         name: name,
         destination: dest,
         include: spec["include"],
         compression: spec["compression"],
         encryption: spec["encryption"],
         passphrase_enc: pass_enc,
         schedule: if(expr, do: merged["schedule"]),
         timezone: tz,
         retention: retention,
         verify: verify,
         download_ttl_h: ttl,
         enabled: enabled,
         next_run_at: if(expr && enabled, do: Schedules.next_after(expr, tz, now)),
         next_verify_at: if(vexpr && enabled, do: Schedules.next_after(vexpr, tz, now))
       }}
    end
  end

  defp known(attrs) do
    case Map.keys(attrs) -- @fields do
      [] -> :ok
      bad -> invalid("unknown plan fields: #{Enum.join(bad, ", ")}")
    end
  end

  defp merged(plan, attrs) do
    Map.merge(
      %{
        "name" => plan.name,
        "destination" => plan.destination,
        "include" => plan.include,
        "compression" => plan.compression,
        "encryption" => plan.encryption,
        "schedule" => plan.schedule,
        "timezone" => plan.timezone,
        "retention" => plan.retention,
        "verify" => plan.verify,
        "download_ttl_h" => plan.download_ttl_h,
        "enabled" => plan.enabled
      },
      attrs
    )
  end

  defp name(n) when is_binary(n) and byte_size(n) in 1..120, do: {:ok, String.trim(n)}
  defp name(_), do: invalid("name: 1 to 120 characters")

  # the backup spec checks of Ket.Backups.normalize/1; a stored passphrase satisfies a passphrase recipient
  defp spec_check(plan, merged, dest) do
    stored? = plan.passphrase_enc != nil and merged["passphrase"] == nil
    pass = merged["passphrase"] || if(stored?, do: String.duplicate("x", 12))

    with {:ok, spec} <-
           Ket.Backups.normalize(%{
             "include" => merged["include"],
             "compression" => merged["compression"],
             "encryption" => merged["encryption"],
             "passphrase" => pass,
             "destination" => %{"kind" => "staging"}
           }) do
      {:ok, Map.put(spec, "destination", dest)}
    end
  end

  defp schedule(cron, tz) when cron in [nil, ""],
    do: with({:ok, tz} <- timezone(tz), do: {:ok, nil, tz})

  defp schedule(cron, tz) do
    case Schedules.check(cron, timezone_name(tz)) do
      {:ok, expr, tz} -> {:ok, expr, tz}
      {:error, e} -> invalid("schedule: " <> e.message)
    end
  end

  defp timezone(tz) do
    case Schedules.timezone(timezone_name(tz)) do
      {:ok, tz} -> {:ok, tz}
      {:error, e} -> invalid(e.message)
    end
  end

  defp timezone_name(nil), do: "Etc/UTC"
  defp timezone_name("UTC"), do: "Etc/UTC"
  defp timezone_name(tz), do: tz

  defp retention(r) do
    case Retention.normalize(r) do
      {:ok, r} -> {:ok, r}
      {:error, m} -> invalid(m)
    end
  end

  defp verify(v) when is_map(v) do
    v = Map.new(v, fn {k, x} -> {to_string(k), x} end)
    level = v["after_upload"] || "header"
    cron = Map.get(v, "deep_cron", "0 4 * * 0")

    cond do
      Map.keys(v) -- ["after_upload", "deep_cron"] != [] ->
        invalid("verify takes after_upload and deep_cron")

      level not in @verify_levels ->
        invalid("verify.after_upload: none, header or full")

      cron in [nil, ""] ->
        {:ok, %{"after_upload" => level, "deep_cron" => nil}, nil}

      true ->
        case Schedules.parse(cron) do
          {:ok, expr} -> {:ok, %{"after_upload" => level, "deep_cron" => cron}, expr}
          {:error, e} -> invalid("verify.deep_cron: " <> e.message)
        end
    end
  end

  defp verify(nil), do: verify(%{})
  defp verify(_), do: invalid("verify is an object")

  defp ttl(nil), do: {:ok, 24}
  defp ttl(n) when is_integer(n) and n in 1..720, do: {:ok, n}
  defp ttl(_), do: invalid("download_ttl_h: 1 to 720 hours")

  # a new passphrase replaces the stored one; changing to an encryption without one drops it
  defp passphrase(plan, attrs, spec) do
    needs? = spec["encryption"] in ["passphrase", "keyring+passphrase"]

    cond do
      not needs? ->
        {:ok, nil}

      is_binary(attrs["passphrase"]) ->
        if Ket.Vault.backend() do
          {:ok, env, _kid} = Ket.Vault.encrypt(attrs["passphrase"], aad(plan.id))
          {:ok, env}
        else
          invalid("a stored passphrase needs KET_ENCRYPTION_KEYS or KET_KMS_URI")
        end

      true ->
        {:ok, plan.passphrase_enc}
    end
  end

  defp scheduled_passphrase(nil, _spec, _enc), do: :ok

  defp scheduled_passphrase(_expr, %{"encryption" => e}, nil)
       when e in ["passphrase", "keyring+passphrase"],
       do: invalid("a scheduled passphrase plan needs its passphrase")

  defp scheduled_passphrase(_expr, _spec, _enc), do: :ok

  defp native(plan, %{"include" => %{"analytics" => "native"}}, dest) do
    cond do
      plan.scope != "instance" ->
        invalid("native analytics backups are instance-scope only")

      dest["kind"] != "integration" ->
        invalid("native analytics backups need an S3 or R2 destination")

      true ->
        :ok
    end
  end

  defp native(_plan, _spec, _dest), do: :ok

  defp invalid(message), do: {:error, Ket.Error.new(:invalid_input, message)}

  defp aad(id), do: "ket-backup-plan:" <> id

  # --- use --------------------------------------------------------------------------------------------------------

  @doc "The plan's passphrase (unwrapped), nil when it stores none."
  @spec passphrase(Plan.t()) :: {:ok, String.t() | nil} | {:error, Ket.Error.t()}
  def passphrase(%Plan{passphrase_enc: nil}), do: {:ok, nil}

  def passphrase(%Plan{passphrase_enc: env, id: id}) do
    case Ket.Vault.decrypt(env, aad(id)) do
      {:ok, pw} -> {:ok, pw}
      _ -> {:error, Ket.Error.new(:unavailable, "the plan's passphrase could not be unwrapped")}
    end
  end

  @doc "The backup spec of a plan (`Ket.Backups.normalize/1` shape plus `verify`, `plan_id`)."
  @spec spec(Plan.t()) :: map()
  def spec(%Plan{} = p),
    do: %{
      "include" => p.include,
      "compression" => p.compression,
      "encryption" => p.encryption,
      "destination" => p.destination,
      "verify" => p.verify,
      "download_ttl_h" => p.download_ttl_h,
      "plan_id" => p.id
    }

  @doc "The scope map of a plan (`Ket.Backups.create/4`)."
  @spec scope(Plan.t()) :: map()
  def scope(%Plan{} = p),
    do: %{
      kind: String.to_existing_atom(p.scope),
      org_id: p.org_id,
      project_id: p.project_id,
      env_id: p.env_id
    }

  @doc "The target (`%{org_id, project_id, env_id}`) a plan's integration is resolved in."
  @spec target(map()) :: map()
  def target(p), do: %{org_id: p.org_id, project_id: p.project_id, env_id: p.env_id}

  @doc "Enabled plans whose `field` (`:next_run_at` or `:next_verify_at`) is due at `now`."
  @spec due(atom(), DateTime.t()) :: [Plan.t()]
  def due(col, now) when col in [:next_run_at, :next_verify_at] do
    Repo.all(
      from(p in Plan,
        where:
          p.enabled and is_nil(p.deleted_at) and not is_nil(field(p, ^col)) and
            field(p, ^col) <= ^now
      )
    )
  end

  @doc """
  Moves `field` of `plan` to its next fire after `now`; false when another node already moved it (the update
  matches the old value), so a fire runs once.
  """
  @spec advance(Plan.t(), atom(), DateTime.t()) :: boolean()
  def advance(%Plan{} = p, col, now) do
    cron = if col == :next_run_at, do: p.schedule, else: p.verify["deep_cron"]
    {:ok, expr, tz} = Schedules.check(cron, timezone_name(p.timezone))
    next = Schedules.next_after(expr, tz, now)
    old = Map.fetch!(p, col)

    {n, _} =
      Repo.update_all(
        from(x in Plan, where: x.id == ^p.id and field(x, ^col) == ^old),
        set: [{col, next}]
      )

    n == 1
  end

  @doc """
  Seeds the default plan of the owner's org once (13 §7.2): instance scope, logical, zstd 3, keyring encryption
  (none without a keyring), daily 02:00, disabled until a destination is chosen. Never again once any plan exists
  (deleted ones count).
  """
  @spec seed_default(String.t() | nil) :: :ok
  def seed_default(nil), do: :ok

  def seed_default(org_id) do
    unless Repo.exists?(from(p in Plan, select: 1)) do
      {:ok, _} =
        create(
          %{kind: :instance, org_id: org_id},
          %{
            "name" => "Daily instance backup",
            "destination" => %{"kind" => "download"},
            "encryption" => if(Ket.Vault.backend(), do: "keyring", else: "none"),
            "schedule" => "0 2 * * *",
            "enabled" => false
          },
          "ket"
        )
    end

    :ok
  end
end
