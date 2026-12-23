defmodule Ket.Compliance.SubprocessorSourcesTest do
  # The plugin sources of the sub-processor list (22 §13.1, #425): integration installs with vendor metadata, message
  # channels and CRM destinations, each with its scope, and which of them end users' data reaches.
  use Ket.RepoCase, async: false

  alias Ket.Compliance.Subprocessors
  alias Ket.Integrations.{Integration, Kinds, Vendors}
  alias Ket.Messaging.Connection
  alias Ket.Messaging.Sync.SyncDestination
  alias Ket.Tenancy
  alias Ket.Test.ConnectorsFixture

  test "installs, channels and CRMs are listed by their vendor, others of the org's projects too" do
    c = ConnectorsFixture.tenancy()

    install = fn kind, attrs ->
      Repo.insert!(
        struct!(
          Integration,
          Map.merge(%{org_id: c.org, kind: kind, name: kind, created_by: c.member}, attrs)
        )
      )
    end

    install.("slack", %{env_id: c.env})
    install.("discord", %{enabled: false})
    install.("github", %{project_id: c.project})
    Repo.insert!(%Connection{env_id: c.env, channel: "email", provider: "postmark", name: "p"})

    Repo.insert!(%Connection{
      env_id: c.env,
      channel: "email",
      provider: "smtp",
      name: "s",
      config: %{"host" => "mx.example.com"}
    })

    Repo.insert!(%Connection{env_id: c.env, channel: "webhook", provider: "webhook", name: "w"})

    Repo.insert!(%SyncDestination{
      env_id: c.staging,
      name: "crm",
      kind: :twenty,
      config: %{"base_url" => "https://user:pw@crm.example.com/rest"},
      secret_ct: <<0>>
    })

    items = Subprocessors.list(c.org)
    by = Map.new(items, &{&1.name, &1})

    assert %{
             category: "integration",
             country: "US",
             scope: scope,
             personal: true,
             dpa_url: "https://" <> _
           } =
             by["Slack Technologies, LLC"]

    assert scope == c.env
    refute Enum.any?(items, &(&1.name =~ "Discord"))
    # source code is no data of end users
    assert %{personal: false, scope: scope} = Enum.find(items, &(&1.name =~ "GitHub"))
    assert scope == c.project

    assert %{category: "messaging", mechanism: "sccs", since: %Date{}} =
             by["ActiveCampaign, LLC (Postmark)"]

    assert %{host: "mx.example.com"} = by["Mail server"]
    assert %{category: "crm", host: "crm.example.com", scope: scope} = by["Twenty"]
    assert scope == c.staging
    refute inspect(items) =~ "pw"

    {:ok, other} = Tenancy.create_org(%{slug: "other", name: "Other"})

    refute Enum.any?(
             Subprocessors.list(other.id),
             &(&1.category in ~w(integration messaging crm))
           )
  end

  test "vendor metadata names kinds that exist, with a legal document's fields" do
    kinds = Kinds.all()
    assert Vendors.kinds() -- Map.keys(kinds) == []

    for k <- Vendors.kinds(), v = Vendors.of(k, kinds[k].meta()) do
      assert is_binary(v.name) and is_binary(v.purpose) and is_binary(v.data), k
      assert v[:country] in [nil] or v[:country] =~ ~r/\A[A-Z]{2}\z/, k
      assert v[:mechanism] in [nil | Subprocessors.mechanisms()], k
      assert v[:dpa_url] == nil or v[:dpa_url] =~ ~r{\Ahttps://}, k
    end
  end

  test "an install of a vendor's kind on another host is that host, not the vendor" do
    [{kind, vendor} | _] =
      for(k <- Vendors.kinds(), v = Vendors.of(k, %{}), v[:hosts], do: {k, v})

    meta = Kinds.all()[kind].meta()
    own = Vendors.describe(kind, meta, %{"url" => "https://obs.internal.example"})
    refute own.name == vendor.name
    assert own.host == "obs.internal.example"

    assert Vendors.describe(kind, meta, %{"url" => "https://#{hd(vendor.hosts)}"}).name ==
             vendor.name
  end
end
