defmodule Ket.Messaging.Sync.ComplianceSource do
  @moduledoc """
  The CRM destinations of an org's environments in the subprocessor list (`Ket.Compliance.Subprocessors`, 22 §13.1).
  """
  @behaviour Ket.Compliance.Subprocessors.Source

  import Ecto.Query, only: [from: 2]

  alias Ket.Compliance.Subprocessors
  alias Ket.Messaging.Sync.SyncDestination
  alias Ket.{Repo, Tenancy}

  @vendors %{
    hubspot: %{
      name: "HubSpot, Inc.",
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://legal.hubspot.com/dpa"
    },
    salesforce: %{
      name: "Salesforce, Inc.",
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://www.salesforce.com/company/legal/"
    },
    intercom: %{
      name: "Intercom, Inc.",
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://www.intercom.com/legal/data-processing-agreement"
    },
    twenty: %{name: "Twenty"},
    webhook: %{name: "CRM webhook"}
  }

  @impl true
  def subprocessors(org_id) do
    envs =
      for p <- Tenancy.list_projects(org_id), e <- Tenancy.list_environments(p.id), do: e.id

    for d <-
          Repo.all(from(d in SyncDestination, where: d.env_id in ^envs and is_nil(d.deleted_at))) do
      vendor = @vendors[d.kind]
      config = d.config || %{}

      Subprocessors.entry(
        "crm",
        vendor.name,
        config["base_url"] || config["url"],
        "customer relationship management",
        "the synced contact fields and segments",
        d.env_id,
        vendor |> Subprocessors.vendor_opts() |> Keyword.put(:since, d.inserted_at)
      )
    end
  end
end
