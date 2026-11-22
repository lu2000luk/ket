defmodule Ket.Repo.Migrations.CreateApprovalRequests do
  use Ecto.Migration
  import Ket.Migration

  # 05 §18 / 01 §4.5 (#70): generic approval requests. An Op gated by its environment's `require_approval` is
  # stored here (op name + the caller's params) until a second member approves (the Op then runs) or rejects it.
  def change do
    create table(:approval_requests) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      add :op, :text, null: false
      add :permission, :text, null: false
      add :params, :map, null: false
      add :subject, :text
      add :base, :map
      enum(:status, [:pending, :applied, :rejected, :failed, :expired], null: false)
      add :comment, :text
      add :requested_by, :text, null: false
      add :requested_kind, :text, null: false
      add :decided_by, :text
      add :decided_at, :utc_datetime_usec
      add :reason, :text
      add :result, :map
      add :error, :map
      add :expires_at, :utc_datetime_usec, null: false
      timestamps()
    end

    create index(:approval_requests, [:env_id, :status])
    create index(:approval_requests, [:env_id, :inserted_at])
  end
end
