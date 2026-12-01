defmodule Ket.Repo.Migrations.AddAiProviderParamCorrections do
  use Ecto.Migration

  # 04 §5.3 (as built, Milestone F): the request-param corrections the self-heal saved per upstream model
  # (`%{model => %{max_tokens_param, drop_params, force_reasoning_effort, at, warning}}`), `Ket.AI.ParamCorrections`.
  def change do
    alter table(:ai_providers) do
      add :param_corrections, :map, null: false, default: fragment("'{}'")
    end
  end
end
