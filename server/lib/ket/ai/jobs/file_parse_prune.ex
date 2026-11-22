defmodule Ket.AI.Jobs.FileParsePrune do
  @moduledoc """
  Daily prune of the `file-parser` plugin's cache (`ai_file_parse_cache`, 04 §25.2): rows older than 7 days go
  (`Ket.AI.Plugins.FileParser.prune/0`). Reads already ignore them, so a missed run costs only disk.
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 3600]

  alias Ket.AI.Plugins.FileParser

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"53 3 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    FileParser.prune()
    :ok
  end
end
