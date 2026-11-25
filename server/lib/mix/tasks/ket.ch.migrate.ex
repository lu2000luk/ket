defmodule Mix.Tasks.Ket.Ch.Migrate do
  @shortdoc "Old name of ket.analytics.migrate"
  @moduledoc "`mix ket.analytics.migrate` under its pre-#191 name, kept for one release (11 §3.5)."
  use Mix.Task
  use Boundary, classify_to: Ket.Analytics

  @impl true
  defdelegate run(args), to: Mix.Tasks.Ket.Analytics.Migrate

  @doc false
  defdelegate conn_opts(env), to: Mix.Tasks.Ket.Analytics.Migrate
end
