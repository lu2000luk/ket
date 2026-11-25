defmodule Ket.Repo.Migrations.CreateAgentRuns do
  use Ecto.Migration
  import Ket.Migration

  # #110 (07 §5.17): dashboard agent runs and their event log. `pending` holds what a waiting run waits on (the
  # tool calls of a propose-mode turn, or an agent_ask question); proposals proper are #111 (`action_proposals`).
  def change do
    create table(:agent_runs) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      add :member_id, references(:members)
      id(:api_key_id)
      enum(:kind, ~w(chat api background automation eval subrun), null: false, default: "chat")
      id(:parent_run_id)

      enum(
        :status,
        ~w(running awaiting_approval awaiting_input completed stopped_limit cancelled failed interrupted),
        null: false,
        default: "running"
      )

      enum(:mode, ~w(ask propose auto dry_run), null: false, default: "propose")
      add :plan_first, :boolean, null: false, default: false
      enum(:model_mode, ~w(fast smart), null: false, default: "smart")
      add :model_alias, :text, null: false
      add :title, :text
      add :node, :text
      add :last_seq, :bigint, null: false, default: 0
      add :turns, :integer, null: false, default: 0
      add :tool_calls, :integer, null: false, default: 0
      add :input_tokens, :bigint, null: false, default: 0
      add :output_tokens, :bigint, null: false, default: 0
      add :cache_read_tokens, :bigint, null: false, default: 0
      add :cost_micros, :bigint, null: false, default: 0
      add :budget_micros, :bigint, null: false
      add :shared, :boolean, null: false, default: false
      add :pending, :map
      add :error, :map
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :completed_at, :utc_datetime_usec
    end

    create index(:agent_runs, [:member_id, :id], name: :agent_runs_member)
    create index(:agent_runs, [:env_id, :id], name: :agent_runs_env)
    create index(:agent_runs, [:status, :updated_at], name: :agent_runs_status)

    create table(:agent_events, primary_key: false) do
      add :run_id, references(:agent_runs, on_delete: :delete_all), null: false, primary_key: true
      add :seq, :bigint, null: false, primary_key: true
      add :type, :text, null: false
      add :payload, :map, null: false, default: fragment("'{}'")
      add :inserted_at, :utc_datetime_usec, null: false
    end
  end
end
