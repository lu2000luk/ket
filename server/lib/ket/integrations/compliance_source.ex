defmodule Ket.Integrations.ComplianceSource do
  @moduledoc """
  The integration installs of an org in the subprocessor list (`Ket.Compliance.Subprocessors`, 22 §13.1): every enabled
  install, org, project and environment level, named after the vendor of its kind (`Ket.Integrations.Vendors`): alert
  channels, observability vendors, Ket peers, backup destinations, form platforms, forges and the rest.
  """
  @behaviour Ket.Compliance.Subprocessors.Source

  import Ecto.Query, only: [from: 2]

  alias Ket.Compliance.Subprocessors
  alias Ket.Integrations.{Integration, Kinds, Vendors}
  alias Ket.Repo

  @impl true
  def subprocessors(org_id) do
    kinds = Kinds.all()

    for i <-
          Repo.all(
            from(i in Integration,
              where: i.org_id == ^org_id and is_nil(i.deleted_at) and i.enabled
            )
          ),
        mod = kinds[i.kind] do
      d = Vendors.describe(i.kind, mod.meta(), i.config || %{})
      scope = i.env_id || i.project_id || "org"
      opts = Keyword.put(d.opts, :since, i.inserted_at)
      Subprocessors.entry("integration", d.name, d.host, d.purpose, d.data, scope, opts)
    end
  end
end
