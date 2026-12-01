defmodule Ket.AI.Jobs.DatasetJob do
  @moduledoc """
  A job writing into an eval dataset (04 §15.3, owner item 3g): a Hugging Face import (`kind` `hf_import`) or a
  preprocess copy (`kind` `preprocess`), `Ket.AI.Evals.Datasets.run/1`, on queue `ai_async`. One attempt: a retry
  would append the rows again; a crash fails the dataset's `job`.
  """
  use Oban.Worker, queue: :ai_async, max_attempts: 1

  alias Ket.AI.Evals.Datasets

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: Datasets.run(args)
end
