defmodule Ket.Legal.Facts do
  @moduledoc """
  What the install does, as one JSON snapshot templates read as `generated.*` and every document version keeps
  (22 §13), so a signed agreement holds the facts it was signed with. `snapshot/2` reads one environment of a project:

    * `subprocessors`: third parties personal data reaches (`Ket.Compliance.Subprocessors`: name, category, host,
      purpose, data, location); `infrastructure`: the databases, storage and key services with a host of their own.
      Both are recipients an agreement must name; hosts inside the install (`localhost`, a container name) are in
      neither;
    * `toms`: the technical measures by GDPR Art 32 category (`Ket.Compliance.Controls`);
    * `processing`: nature, data subjects, data categories and retention lines of Annex I;
    * `retention` and `purposes`: the env's retention per data kind and the consent purposes its banner lists;
    * `consent`: the env's consent mode, `cookies`: the cookie inventory, `env`: the environment read.

  Seam (#425): integration vendor metadata, transfer mechanisms, overrides, manual entries, the RoPA activities and the
  cookie inventory (empty until then) join this map; a new key is available to templates once it is in `keys/0`.
  """
  alias Ket.Compliance.{Banner, Consent, Controls, PrivacyNotice, Retention, Subprocessors}
  alias Ket.{Error, Tenancy}

  @keys ~w(env subprocessors infrastructure toms processing retention purposes consent cookies)
  @infrastructure ~w(infrastructure key_management)
  @purposes %{
    "analytics" => {"Analytics", "to measure how the product is used and improve it"},
    "marketing" => {"Marketing", "to send and measure marketing messages and advertising"},
    "personalization" => {"Personalization", "to adapt content and features to the person"},
    "replay" => {"Session replay", "to see how a session went when something breaks or confuses"},
    "ai_logging" => {"AI logging", "to keep AI requests and answers for quality and debugging"}
  }

  # the notice's labels address the reader; agreements and records name the people
  @neutral %{
    "feedback" => "feedback sent by users",
    "deliveries" => "messages sent to users",
    "consent_records" => "consent choices (kept as proof)"
  }

  @doc "The names under `generated.*`."
  def keys, do: @keys

  @doc "The environment documents of a project read their facts from: `env_id`, else the first production one."
  @spec env(String.t(), String.t() | nil) :: {:ok, struct()} | {:error, Error.t()}
  def env(project_id, nil) do
    envs = Tenancy.list_environments(project_id)

    case Enum.find(envs, List.first(envs), &(&1.kind == :production)) do
      nil ->
        {:error, Error.new(:conflict, "the project has no environment to read its facts from")}

      env ->
        {:ok, env}
    end
  end

  def env(project_id, ref) do
    case Enum.find(Tenancy.list_environments(project_id), &(ref in [&1.id, &1.slug])) do
      nil ->
        {:error,
         Error.new(:invalid_input, "#{inspect(ref)} is not an environment of the project")}

      env ->
        {:ok, env}
    end
  end

  @doc "The snapshot of `env` for `org_id`."
  @spec snapshot(String.t(), struct()) :: map()
  def snapshot(org_id, env) do
    scopes = ["org", env.project_id, env.id]

    {infrastructure, others} =
      org_id
      |> Subprocessors.list()
      |> Enum.filter(fn e ->
        external?(e.host) and e.scope |> String.split(", ") |> Enum.any?(&(&1 in scopes))
      end)
      |> Enum.split_with(&(&1.category in @infrastructure))

    retention =
      for r <- Retention.list(env), label = PrivacyNotice.label(r.data_kind) do
        %{
          "kind" => r.data_kind,
          "label" => label,
          "category" => @neutral[r.data_kind] || label,
          "days" => r.days
        }
      end

    consent = Consent.from_settings(env.settings)
    banner = Banner.from_stored(Consent.stored(env.settings)["banner"])

    %{
      "env" => %{"id" => env.id, "name" => env.name, "slug" => env.slug},
      "subprocessors" => Enum.map(others, &entry/1),
      "infrastructure" => Enum.map(infrastructure, &entry/1),
      "toms" =>
        for m <- Controls.measures() do
          %{"title" => m.title, "gdpr" => m.gdpr, "measures" => Enum.map(m.technical, &plain/1)}
        end,
      "processing" => %{
        "nature" =>
          "collection, storage, analysis, display and deletion of data about the use of the services",
        "data_subjects" => ["end users of the apps and websites that use the services"],
        "data_categories" => Enum.map(retention, & &1["category"])
      },
      "retention" => retention,
      "purposes" =>
        for p <- banner.purposes, {name, text} = Map.get(@purposes, p, {p, p}) do
          %{"key" => p, "name" => name, "description" => text}
        end,
      "consent" => %{
        "mode" => to_string(consent.mode),
        "description" => PrivacyNotice.mode_text(consent.mode) || to_string(consent.mode)
      },
      "cookies" => []
    }
  end

  # a loopback address or a bare name (`postgres` in a compose file) is the install itself. Private addresses count as
  # external: a managed database is often reached over one, and a recipient left out is worse than one to delete
  defp external?(nil), do: false
  defp external?("127." <> _), do: false
  defp external?(host) when host in ["::1", "host.docker.internal"], do: false
  defp external?(host), do: String.contains?(host, [".", ":"])

  # an agreement names no Ops: " (`audit.verify`)" goes, other code marks are dropped
  defp plain(text), do: text |> String.replace(~r/ \(`[^`]+`\)/, "") |> String.replace("`", "")

  # markup and separators of admin-set names are escaped where a template prints them
  defp entry(e) do
    %{
      "category" => e.category,
      "name" => e.name,
      "host" => e.host,
      "purpose" => e.purpose,
      "data" => e.data,
      "location" => e.region
    }
  end

  @doc """
  What changed between two snapshots: `[%{section, change: "added" | "removed" | "changed", item, before, after}]`,
  lists compared by the name (and host) of their entries.
  """
  @spec diff(map() | nil, map()) :: [map()]
  def diff(old, new) do
    old = old || %{}

    Enum.flat_map(@keys -- ["env"], fn section ->
      a = index(section, old[section])
      b = index(section, new[section])

      for k <- Enum.uniq(Map.keys(a) ++ Map.keys(b)) |> Enum.sort(), a[k] != b[k] do
        %{
          section: section,
          item: k,
          change:
            cond do
              not Map.has_key?(a, k) -> "added"
              not Map.has_key?(b, k) -> "removed"
              true -> "changed"
            end,
          before: a[k],
          after: b[k]
        }
      end
    end)
  end

  defp index(_section, nil), do: %{}
  defp index(section, map) when is_map(map), do: %{section => map}

  defp index(_section, list) do
    Map.new(list, fn e ->
      name =
        Enum.join(Enum.reject([e["category"], e["name"] || e["title"]], &is_nil/1), ": ")

      {e["kind"] || e["key"] || if(e["host"], do: "#{name} (#{e["host"]})", else: name), e}
    end)
  end
end
