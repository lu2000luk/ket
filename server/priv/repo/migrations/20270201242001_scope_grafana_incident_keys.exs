defmodule Ket.Repo.Migrations.ScopeGrafanaIncidentKeys do
  use Ecto.Migration
  import Ecto.Query, only: [from: 2]
  alias Ket.AlertRules.Incident

  # Grafana incidents are keyed by install and fingerprint now (12 §7.3): the open ones follow, or their "resolved"
  # would not find them. Resolved ones keep the key they had. In Elixir: the column holds the raw id, not `int_…`.
  def up, do: rekey(repo(), "grafana:", &"grafana:#{&1}:")
  def down, do: rekey(repo(), &"grafana:#{&1}:", "grafana:")

  @doc false
  def rekey(repo, from, to) do
    open =
      from i in Incident,
        where: i.source == "grafana" and i.state != :resolved and not is_nil(i.integration_id),
        select: {i.id, i.integration_id, i.dedup_key}

    for {id, install, key} <- repo.all(open) do
      new = prefix(to, install) <> String.replace_prefix(key, prefix(from, install), "")
      repo.update_all(from(i in Incident, where: i.id == ^id), set: [dedup_key: new])
    end

    :ok
  end

  defp prefix(p, install) when is_function(p), do: p.(install)
  defp prefix(p, _install), do: p
end
