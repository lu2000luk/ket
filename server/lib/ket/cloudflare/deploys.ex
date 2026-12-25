defmodule Ket.Cloudflare.Deploys do
  @moduledoc """
  Deployments of the tracked workers (28 §19 idea 3, #587), read by the poller's `scripts` stream for each worker whose
  `modified_on` moved. A new active deployment

    * becomes a `deploy` annotation of the worker's env ("Cloudflare: deployed shop-api v3f2a1b9c"), one per deployment;
    * fires `cloudflare.deployChanged`;
    * has the export of the install's workers checked again (`Ket.Cloudflare.WorkerExports.recheck/1`), because a
      deploy writes the worker's Wrangler config over what Ket set.

  The first deployment Ket sees of a worker is where it starts, not an event. `hint/2` makes the poller look at once when
  an audit log delivered by Logpush says that a worker changed; the annotation is then the deployment's, not the audit
  record's.

  https://developers.cloudflare.com/api/resources/workers/subresources/scripts/subresources/deployments/methods/list/
  """
  require Logger

  alias Ket.{Annotations, Tenancy}
  alias Ket.Cloudflare.{Hooks, Poller}
  alias Ket.Compliance.PII
  alias Ket.Integrations.Integration

  @doc "Cloudflare's answer of a worker's deployments as its active one, or nil when it has none."
  @spec active(term()) :: map() | nil
  def active(%{"deployments" => [%{"id" => id} = d | _]}) when is_binary(id) do
    notes = if is_map(d["annotations"]), do: d["annotations"], else: %{}

    versions =
      for %{"version_id" => v} = x <- List.wrap(d["versions"]),
          do: %{id: v, percentage: x["percentage"] || 0}

    %{
      id: id,
      at: at(d["created_on"]),
      # of a gradual rollout the version with the most traffic
      version: versions |> Enum.max_by(& &1.percentage, fn -> nil end) |> then(&(&1 && &1.id)),
      versions: versions,
      message: text(notes["workers/message"]),
      trigger: text(notes["workers/triggered_by"]) || text(d["source"]),
      author: text(d["author_email"])
    }
  end

  def active(_), do: nil

  defp at(s) do
    case DateTime.from_iso8601(to_string(s)) do
      {:ok, t, _} -> DateTime.to_unix(t, :millisecond)
      _ -> System.system_time(:millisecond)
    end
  end

  defp text(s) when is_binary(s) and s != "", do: String.slice(s, 0, 500)
  defp text(_), do: nil

  @doc "Records deployment `d` of the tracked worker `w`; `previous` is the version that was active before."
  @spec changed(Integration.t(), map(), map(), String.t() | nil) :: :ok
  def changed(install, w, d, previous) do
    annotate(w, d)

    Hooks.fire(w.env_id, "cloudflare.deployChanged", "#{w.id}:#{d.id}", fn ->
      %{
        "worker" => w.script,
        "accountId" => w.account,
        "integrationId" => install.id,
        "deployment" => %{
          "id" => d.id,
          "versionId" => d.version,
          "previousVersionId" => previous,
          "versions" => for(v <- d.versions, do: %{"id" => v.id, "percentage" => v.percentage}),
          "message" => d.message,
          "author" => d.author,
          "trigger" => d.trigger,
          "at" => d.at
        }
      }
    end)
  end

  defp annotate(w, d) do
    with %{project_id: project_id} <- Tenancy.get_environment(w.env_id),
         {:error, reason} <-
           Annotations.upsert_auto(project_id, %{
             kind: "deploy",
             source_ref: "cloudflare:deployment:" <> d.id,
             env_id: w.env_id,
             starts_at: DateTime.from_unix!(d.at * 1000, :microsecond),
             text: words(w, d),
             tags: ["cloudflare", "workers"]
           }) do
      Logger.warning("Cloudflare deployment of #{w.script}: no annotation: #{inspect(reason)}")
    end

    :ok
  end

  defp words(w, d) do
    version = if d.version, do: " v" <> String.slice(d.version, 0, 8), else: ""
    part = if match?([_, _ | _], d.versions), do: " at #{share(d)} %", else: ""
    message = if d.message, do: ": " <> String.slice(d.message, 0, 200), else: ""
    author = if d.author, do: " by " <> PII.mask(d.author), else: ""
    "Cloudflare: deployed #{w.script}#{version}#{part}#{author}#{message}"
  end

  defp share(d), do: Enum.find(d.versions, &(&1.id == d.version)).percentage

  @doc """
  Workers `scripts` of `env_id` changed, as an audit log says: the poller reads their deployments now. Returns those a
  connection tracks in that env.
  """
  @spec hint(String.t(), [String.t()]) :: [String.t()]
  defdelegate hint(env_id, scripts), to: Poller, as: :look
end
