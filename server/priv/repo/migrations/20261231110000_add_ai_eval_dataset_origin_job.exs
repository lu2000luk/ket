defmodule Ket.Repo.Migrations.AddAiEvalDatasetOriginJob do
  use Ecto.Migration

  # 04 §15.3 (as built, Milestone F, owner item 3g): where a dataset's items came from (`origin`: a Hugging Face
  # dataset, or the dataset and script a preprocess copied it from) and its background job (`job`: a Hugging Face
  # import or a preprocess writing into it, with progress).
  def change do
    alter table(:ai_eval_datasets) do
      add :origin, :map
      add :job, :map
    end
  end
end
