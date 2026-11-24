defmodule Mix.Tasks.Ket.Compliance.ReapplyErasures do
  @shortdoc "Re-runs every DSR erasure filed after a backup (mandatory after a restore)"
  @moduledoc """
  Re-runs every erase request filed after `--since` (the restored backup's time, ISO 8601), in every environment
  or one (`--env env_...`), as Op `compliance.reapply_erasures` does (06 §5.6.3 Backups). The jobs run on the
  install's `jobs` nodes.

      mix ket.compliance.reapply_erasures --since 2026-11-01T00:00:00Z [--env env_...]
  """
  use Mix.Task
  use Boundary, classify_to: Ket.Compliance

  alias Ket.Compliance.DSR

  @impl true
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: [since: :string, env: :string])

    since =
      case DateTime.from_iso8601(opts[:since] || "") do
        {:ok, t, _} -> t
        _ -> Mix.raise("--since must be an ISO 8601 time, e.g. 2026-11-01T00:00:00Z")
      end

    Mix.Task.run("app.start")
    {:ok, n} = DSR.reapply(since, opts[:env])
    Mix.shell().info("started #{n} erase request(s) again")
  end
end
