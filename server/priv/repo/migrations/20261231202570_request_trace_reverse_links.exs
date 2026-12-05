defmodule Ket.Repo.Migrations.RequestTraceReverseLinks do
  use Ecto.Migration

  # 13 §15.5, §17.1 (#257): the request (`req_` id) that started an agent run or caused a webhook delivery, for the
  # "Request trace" link on those views; nil when none did
  def change do
    alter table(:agent_runs) do
      add :request_id, :text
    end

    alter table(:webhook_deliveries) do
      add :request_id, :text
    end
  end
end
