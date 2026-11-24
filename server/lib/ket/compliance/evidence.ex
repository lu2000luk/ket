defmodule Ket.Compliance.Evidence do
  @moduledoc """
  The evidence pack (06 §5.12, Op `compliance.evidence_export`): one zip per org with the exports the SOC 2 /
  ISO 27001 control mapping cites (`Ket.Compliance.Controls`), over a window of `days` (default 90):

  | File | Content |
  |---|---|
  | `README.md` | what each file is, the window, the generation time |
  | `controls.json` | the control catalog with each control's evidence files |
  | `version.json` | installed Ket, OTP and Elixir versions; no support window (OD-80) |
  | `config.json` | the boot config with secrets and URL credentials redacted (`Ket.Config.redact/1`) |
  | `members.json` | members, org role, project grants, 2FA on/off, disabled; the org's 2FA/SSO enforcement |
  | `keys.json` | API key inventory (kind, scopes, surfaces, age, expiry, last use, revocation), never a token |
  | `encryption.json` | vault backend and keyring kids, KMS, per-environment data keys (kid, state, dates) |
  | `audit.jsonl` | the window's audit entries as canonical JSON (recompute `audit_checkpoints.json` roots) |
  | `audit_checkpoints.json` | the daily hash-chain roots of the window |
  | `deployments.json` | the window's script deploys, rollbacks, promotions and approvals (from the audit log) |
  | `jobs.json` | compliance and audit job runs still in the job table (retention, purge, DSR, checkpoints) |
  | `dsr.json` | the window's data subject requests with deadlines and on-time status, never a subject value |
  | `retention.json` | the retention policy of every data kind per environment |
  | `consent.json` | each environment's consent mode, region map and enforcement |
  | `subprocessors.json`, `subprocessors.md` | `Ket.Compliance.Subprocessors.list/1` |

  `audit.jsonl` holds at most 50,000 entries (`README.md` says when it was cut; `audit.export` pages the rest).
  The zip is stored as `<org>/compliance/evidence-<microseconds>.zip`, handed out as a 15-minute link and deleted
  when the link expires (`Ket.Compliance.Jobs.Export`) or with the org (`Ket.Tenancy.delete_org/1`).
  `jobs.json` is install-wide (job rows carry no org), `keys.json` includes MCP refresh credentials (`mcr`).
  shortcut: the zip is built in memory and stored unsealed (`Ket.Storage.Encrypted` keys are per environment);
  stream it and seal it under an org key when packs grow past a few MB or an org key exists.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Audit.{Checkpoint, Entry}
  alias Ket.Compliance.{Consent, Controls, Retention, Subprocessors}
  alias Ket.Compliance.DSR.Request
  alias Ket.Compliance.Jobs.Export
  alias Ket.{Error, Repo, Storage}
  alias Ket.Keys.Key

  @max_audit 50_000
  @deploy_ops ~w(scripts.deploy scripts.rollback scripts.promote scripts.pause scripts.resume
    deploy_requests.approve deploy_requests.reject)

  @doc """
  Builds the pack of `org_id` over the last `days` days, stores it and returns `%{url, expires_at, files,
  generated_at}`.
  """
  @spec export(String.t(), pos_integer()) :: {:ok, map()} | {:error, Error.t()}
  def export(org_id, days \\ 90) do
    {files, now} = build(org_id, days)
    key = "#{org_id}/compliance/evidence-#{DateTime.to_unix(now, :microsecond)}.zip"

    with {:ok, {_, zip}} <- :zip.create(~c"evidence.zip", charlist_names(files), [:memory]),
         {:ok, _} <- Storage.put(key, zip),
         :ok <- schedule_expiry(key, now),
         {:ok, url} <-
           Storage.presign_get(key, 900,
             filename: "ket-evidence-#{Date.to_iso8601(DateTime.to_date(now))}.zip",
             now: DateTime.to_unix(now)
           ) do
      {:ok,
       %{
         url: url,
         expires_at: DateTime.add(now, 900),
         files: Enum.map(files, &elem(&1, 0)),
         generated_at: now
       }}
    else
      _ -> {:error, Error.new(:unavailable, "the evidence pack could not be stored")}
    end
  end

  defp schedule_expiry(key, now) do
    job =
      Export.new(%{"evidence_key" => key},
        scheduled_at: DateTime.add(now, 900)
      )

    # every node with an app DB runs Oban (`Ket.Jobs`); only tests run without one
    if Oban.whereis(Oban) != nil, do: {:ok, _} = Oban.insert(job)
    :ok
  end

  @doc "The pack's files `[{name, binary}]` (README first) and the generation time."
  @spec build(String.t(), pos_integer()) :: {[{String.t(), binary()}], DateTime.t()}
  def build(org_id, days) do
    now = DateTime.utc_now()
    since = DateTime.add(now, -days * 86_400)
    envs = environments(org_id)
    subprocessors = Subprocessors.list(org_id)
    {audit, truncated?} = audit(org_id, since)

    files = [
      {"controls.json", json(Controls.index())},
      {"version.json", json(version())},
      {"config.json", json(config())},
      {"members.json", json(members(org_id))},
      {"keys.json", json(keys(org_id, now))},
      {"encryption.json", json(encryption(envs))},
      {"audit.jsonl", audit},
      {"audit_checkpoints.json", json(checkpoints(org_id, since, now))},
      {"deployments.json", json(deployments(org_id, since))},
      {"jobs.json", json(jobs(since))},
      {"dsr.json", json(dsr(envs, since, now))},
      {"retention.json", json(Enum.map(envs, &%{env_id: &1.id, policies: Retention.list(&1)}))},
      {"consent.json",
       json(Enum.map(envs, &%{env_id: &1.id, config: Consent.from_settings(&1.settings)}))},
      {"subprocessors.json", json(subprocessors)},
      {"subprocessors.md", Subprocessors.markdown(subprocessors)}
    ]

    {[{"README.md", readme(org_id, days, since, now, truncated?, files)} | files], now}
  end

  defp charlist_names(files), do: for({n, data} <- files, do: {String.to_charlist(n), data})

  defp json(term), do: term |> Jason.encode_to_iodata!(pretty: true) |> IO.iodata_to_binary()

  defp environments(org_id) do
    for p <- Ket.Tenancy.list_projects(org_id), e <- Ket.Tenancy.list_environments(p.id), do: e
  end

  # --- sections ---------------------------------------------------------------------------------------------

  defp version do
    %{
      ket: to_string(Application.spec(:ket, :vsn)),
      otp: to_string(:erlang.system_info(:otp_release)),
      elixir: System.version(),
      support:
        "No support or security-patch window (OD-80): track releases of the Ket repository and record your " <>
          "own patch decisions."
    }
  end

  defp config do
    boot = Application.get_env(:ket, :boot, []) |> Ket.Config.redact()
    Map.new(boot, fn {k, v} -> {k, jsonable(v)} end)
  end

  defp jsonable(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: v
  defp jsonable(v) when is_atom(v), do: Atom.to_string(v)
  defp jsonable(v) when is_list(v), do: Enum.map(v, &jsonable/1)
  defp jsonable(v), do: inspect(v)

  defp members(org_id) do
    org = Ket.Tenancy.get_org(org_id)
    settings = (org && org.settings) || %{}

    %{
      require_2fa: settings["require_2fa"] == true,
      require_sso: settings["require_sso"] == true,
      members:
        for %{member: m, role: role, grants: grants} <- Ket.Tenancy.list_org_members(org_id) do
          %{
            id: m.id,
            email: m.email,
            name: m.name,
            role: role,
            project_roles: for({prj, r} <- grants, do: %{project_id: prj, role: r}),
            two_factor: m.totp_secret != nil,
            disabled: m.disabled_at != nil,
            created_at: m.inserted_at
          }
        end
    }
  end

  defp keys(org_id, now),
    do:
      org_id
      |> all_keys(nil, [])
      |> Enum.reverse()
      |> List.flatten()
      |> Enum.map(&key_row(&1, now))

  defp all_keys(org_id, after_, acc) do
    {:ok, {rows, next}} =
      Ket.Keys.list(org_id, revoked: true, kinds: Key.kinds(), limit: 200, after: after_)

    if next, do: all_keys(org_id, next, [rows | acc]), else: [rows | acc]
  end

  defp key_row(k, now) do
    %{
      id: k.id,
      kind: k.kind,
      name: k.name,
      env_id: k.env_id,
      member_id: k.member_id,
      scopes: k.scopes,
      grants: k.grants,
      surfaces: k.surfaces,
      ip_allow: k.ip_allow,
      created_at: k.inserted_at,
      age_days: div(DateTime.diff(now, k.inserted_at), 86_400),
      expires_at: k.expires_at,
      last_used_at: k.last_used_at,
      revoked_at: k.revoked_at
    }
  end

  defp encryption(envs) do
    %{
      vault: Ket.Vault.status(),
      encrypted_object_kinds: Storage.encrypted_kinds(),
      env_data_keys: for(e <- envs, do: %{env_id: e.id, keys: Storage.data_keys(e.id)})
    }
  end

  defp audit(org_id, since) do
    rows =
      Repo.all(
        from(e in Entry,
          where: e.org_id == ^org_id and e.inserted_at >= ^since,
          order_by: [asc: e.inserted_at, asc: e.id],
          limit: ^(@max_audit + 1)
        )
      )

    {Enum.map_join(Enum.take(rows, @max_audit), "", &(Checkpoint.canonical(&1) <> "\n")),
     length(rows) > @max_audit}
  end

  defp checkpoints(org_id, since, now) do
    for c <- Checkpoint.list(org_id, DateTime.to_date(since), DateTime.to_date(now)),
        do: %{
          day: c.day,
          entry_count: c.entry_count,
          root_hash: c.root_hash,
          prev_root_hash: c.prev_root_hash
        }
  end

  defp deployments(org_id, since) do
    for e <-
          Repo.all(
            from(e in Entry,
              where: e.org_id == ^org_id and e.inserted_at >= ^since and e.op in ^@deploy_ops,
              order_by: [asc: e.inserted_at, asc: e.id],
              limit: @max_audit
            )
          ),
        do: %{
          at: e.inserted_at,
          op: e.op,
          env_id: e.env_id,
          resource: e.resource_id,
          actor_kind: e.actor_kind,
          actor_id: e.actor_id,
          changes: e.changes
        }
  end

  defp jobs(since) do
    for j <-
          Repo.all(
            from(j in Oban.Job,
              where:
                j.inserted_at >= ^since and
                  (like(j.worker, "Ket.Compliance.Jobs.%") or like(j.worker, "Ket.Audit.Jobs.%")),
              order_by: [asc: j.id],
              limit: 10_000,
              select:
                map(j, [
                  :worker,
                  :state,
                  :attempt,
                  :inserted_at,
                  :attempted_at,
                  :completed_at,
                  :discarded_at,
                  :errors
                ])
            )
          ),
        do: %{
          worker: j.worker,
          state: j.state,
          attempt: j.attempt,
          inserted_at: j.inserted_at,
          attempted_at: j.attempted_at,
          completed_at: j.completed_at,
          discarded_at: j.discarded_at,
          errors: length(j.errors || [])
        }
  end

  defp dsr(envs, since, now) do
    ids = Enum.map(envs, & &1.id)

    for r <-
          Repo.all(
            from(r in Request,
              where: r.env_id in ^ids and r.requested_at >= ^since,
              order_by: [asc: r.requested_at, asc: r.id]
            )
          ),
        do: %{
          id: r.id,
          env_id: r.env_id,
          type: r.type,
          region: r.region,
          status: r.status,
          requested_at: r.requested_at,
          deadline_at: r.deadline_at,
          completed_at: r.completed_at,
          on_time: on_time(r, now),
          report: r.report_key != nil
        }
  end

  # nil while open and not yet late
  defp on_time(%{completed_at: nil, deadline_at: d}, now),
    do: if(d && DateTime.compare(now, d) == :gt, do: false)

  defp on_time(%{completed_at: c, deadline_at: d}, _now),
    do: d == nil or DateTime.compare(c, d) != :gt

  defp readme(org_id, days, since, now, truncated?, files) do
    by_file =
      Controls.controls()
      |> Enum.flat_map(fn c -> for f <- c.evidence, do: {f, "#{c.tsc} #{c.area}"} end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    rows =
      for {name, _} <- files,
          do: "| `#{name}` | #{Enum.join(Enum.uniq(Map.get(by_file, name, [])), "; ")} |"

    """
    # Ket evidence pack

    Org `#{org_id}`, generated #{DateTime.to_iso8601(now)}, window #{days} days (from #{DateTime.to_iso8601(since)}).
    `jobs.json` covers the whole install: job rows carry no org.
    #{if truncated?, do: "\naudit.jsonl holds the first #{@max_audit} entries of the window: export the rest with audit.export.\n", else: ""}
    The control mapping is `docs/compliance/control-mapping.md` in the Ket repository. Not legal or audit advice.

    | File | Controls (SOC 2 TSC) |
    |---|---|
    #{Enum.join(rows, "\n")}
    """
  end
end
