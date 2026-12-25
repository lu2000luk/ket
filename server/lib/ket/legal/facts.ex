defmodule Ket.Legal.Facts do
  @moduledoc """
  What the install does, as one JSON snapshot templates read as `generated.*` and every document version keeps
  (22 §13), so a signed agreement holds the facts it was signed with. `snapshot/3` reads one environment of a project:

    * `subprocessors`: third parties personal data reaches, with the owner's changes and manual entries
      (`Ket.Legal.Subprocessors`: `key`, `name`, `category`, `host`, `purpose`, `data`, `location`, `country`,
      `mechanism`, `safeguard` in words, `dpa_url`, `since`); `infrastructure`: the databases, storage and key services
      with a host of their own. Both are recipients an agreement must name; hosts inside the install are in neither;
      `transfers`: the entries of both outside the EEA;
    * `activities`: the record of processing (`Ket.Legal.Ropa`);
    * `toms`: the technical measures by GDPR Art 32 category (`Ket.Compliance.Controls`);
    * `processing`: nature, data subjects, data categories and retention lines of Annex I;
    * `retention` and `purposes`: the env's retention per data kind and the consent purposes its banner lists, each
      with its `legal_basis`;
    * `consent`: the env's consent mode, `regions`: what applies where when the mode is `auto`; `cookies`: what the JS
      SDK stores in a browser (`priv/legal/sdk-storage.json`, the same list as `@ket/js/storage-keys`; nothing in
      cookieless mode) and the owner's own; an owner's entry with the name of an SDK one replaces it;
    * `data_request`: the published data request form (`name`, `url`); `notice`: `days` before a new sub-processor takes effect;
      `env`: the environment read.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Compliance.{Banner, Consent, Controls, PrivacyNotice, Retention}
  alias Ket.DataRequests.{Form, Forms}
  alias Ket.{Error, Repo, Tenancy}
  alias Ket.Legal.{Documents, Ropa, Subprocessors}

  @keys ~w(env subprocessors infrastructure transfers activities toms processing retention purposes consent cookies
    data_request notice)
  # they change without a change of what the install does
  @quiet ~w(since dpa_url)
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

  @sdk_file Path.expand("../../../priv/legal/sdk-storage.json", __DIR__)
  @external_resource @sdk_file
  @sdk @sdk_file |> File.read!() |> Jason.decode!()

  @doc "What the JS SDK stores in a browser; `option` names the setting an entry needs, others are always there."
  def sdk_storage, do: @sdk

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

  @doc "The snapshot of `env` for `org_id`; `settings` are the project's (`Ket.Legal.Settings`)."
  @spec snapshot(String.t(), struct(), struct() | nil) :: map()
  def snapshot(org_id, env, settings \\ nil) do
    settings = settings || Documents.settings(env.project_id)
    recipients = org_id |> Subprocessors.list(env, settings) |> Enum.reject(& &1.hidden)

    {infrastructure, others} =
      Enum.split_with(recipients, &(&1.category in Subprocessors.infrastructure()))

    activities = env |> Ropa.list(settings, recipients) |> Enum.reject(& &1.hidden)

    retention = retention(env)
    consent = Consent.from_settings(env.settings)
    banner = Banner.from_stored(Consent.stored(env.settings)["banner"])

    %{
      "env" => %{"id" => env.id, "name" => env.name, "slug" => env.slug},
      "subprocessors" => Enum.map(others, &Subprocessors.fact/1),
      "infrastructure" => Enum.map(infrastructure, &Subprocessors.fact/1),
      "transfers" =>
        for(
          e <- recipients,
          e.transfer,
          do: e |> Subprocessors.fact() |> Map.take(~w(key name country safeguard))
        ),
      "activities" =>
        for(a <- activities, do: Map.new([:key | Ropa.fields()], &{to_string(&1), a[&1]})),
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
      "purposes" => Enum.map(banner.purposes, &purpose(&1, settings.legal_bases[&1])),
      "consent" => %{
        "mode" => to_string(consent.mode),
        "description" => PrivacyNotice.mode_text(consent.mode) || to_string(consent.mode),
        "regions" => regions(consent)
      },
      "cookies" => cookies(consent.mode, settings.cookies),
      "data_request" => data_request(env.id),
      "notice" => %{"days" => settings.notice_days}
    }
  end

  defp retention(env) do
    for r <- Retention.list(env), label = PrivacyNotice.label(r.data_kind) do
      %{
        "kind" => r.data_kind,
        "label" => label,
        "category" => @neutral[r.data_kind] || label,
        "days" => r.days
      }
    end
  end

  defp purpose(key, basis) do
    {name, text} = Map.get(@purposes, key, {key, key})

    %{
      "key" => key,
      "name" => name,
      "description" => text,
      "legal_basis" => Ropa.basis(basis) || Ropa.open_basis()
    }
  end

  defp regions(%{mode: :auto, region_map: map}) do
    map
    |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
    |> Enum.map(fn {mode, codes} ->
      {rest, codes} = Enum.split_with(codes, &(&1 == "*"))
      where = Enum.sort(codes) ++ if(rest == [], do: [], else: ["everywhere else"])

      %{
        "key" => to_string(mode),
        "description" => PrivacyNotice.mode_text(mode),
        "regions" => Enum.join(where, ", ")
      }
    end)
    |> Enum.sort_by(& &1["key"])
  end

  defp regions(_), do: []

  defp cookies(mode, own) do
    names = Enum.map(own, & &1["name"])

    sdk =
      for c <- @sdk, mode != :cookieless, c["option"] == nil, c["name"] not in names do
        Map.put(c, "provider", nil)
      end

    sdk ++
      for c <- own, c["hidden"] != true do
        Map.merge(
          %{"provider" => nil, "lifetime" => nil, "type" => "cookie", "necessary" => false},
          Map.delete(c, "hidden")
        )
      end
  end

  defp data_request(env_id) do
    q =
      from(f in Form,
        where: f.env_id == ^env_id and f.status == "published" and is_nil(f.deleted_at),
        order_by: [asc: f.published_at, asc: f.id],
        limit: 1
      )

    with %Form{} = f <- Repo.one(q),
         "http" <> _ = url <- Forms.url(f),
         do: %{"name" => f.name, "url" => url},
         else: (_ -> nil)
  end

  # an agreement names no Ops: " (`audit.verify`)" goes, other code marks are dropped
  defp plain(text), do: text |> String.replace(~r/ \(`[^`]+`\)/, "") |> String.replace("`", "")

  @doc """
  What changed between two snapshots: `[%{section, change: "added" | "removed" | "changed", item, before, after}]`,
  lists compared by the name (and host) of their entries. A new `since` day or `dpa_url` alone is no change.
  """
  @spec diff(map() | nil, map()) :: [map()]
  def diff(old, new) do
    old = old || %{}

    Enum.flat_map(@keys -- ["env"], fn section ->
      a = index(section, old[section])
      b = index(section, new[section])

      for k <- Enum.uniq(Map.keys(a) ++ Map.keys(b)) |> Enum.sort(), loud(a[k]) != loud(b[k]) do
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

  defp loud(%{} = e), do: Map.drop(e, @quiet)
  defp loud(e), do: e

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
