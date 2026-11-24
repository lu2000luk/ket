defmodule Ket.Compliance.KitTest do
  # 06 §5.12-§5.13: the generated compliance docs are current, the subprocessor list follows the configuration
  # (hosts only, other orgs left out), the privacy notice lists what an env keeps, and the evidence pack holds the
  # control mapping's files without secrets.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Keys, Ops, Storage, Tenancy}
  alias Ket.AI.ProviderRow
  alias Ket.Audit.Sink
  alias Ket.Compliance.{Controls, Evidence, Subprocessors}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Webhooks.Endpoint
  alias Mix.Tasks.Ket.Gen.Compliance, as: Gen

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:ket, Ket.Storage, root: dir)
    on_exit(fn -> Application.delete_env(:ket, Ket.Storage) end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, other} = Tenancy.create_org(%{slug: "other", name: "Other"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    m = Repo.insert!(%Member{email: "o@b.c", totp_secret: "s3cr3t"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})
    owner = %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "req-1"}

    %{org: org, other: other, env: env, owner: owner}
  end

  test "docs/compliance generated files are up to date (run `mix ket.gen.compliance`)" do
    for {path, text} <- Gen.outputs() do
      assert File.read!(path) == text, "#{path} is stale: run `mix ket.gen.compliance`"
    end
  end

  test "every control names evidence files the pack has, and every measure names a control", c do
    ids = MapSet.new(Controls.controls(), & &1.id)
    assert Enum.all?(Controls.measures(), fn m -> Enum.all?(m.controls, &(&1 in ids)) end)

    {files, _} = Evidence.build(c.org.id, 1)
    names = MapSet.new(files, &elem(&1, 0))
    for c <- Controls.controls(), f <- c.evidence, do: assert(f in names, "#{c.id}: #{f}")
  end

  defp configure(c) do
    Repo.insert!(%ProviderRow{
      org_id: c.org.id,
      slug: "claude",
      name: "Claude",
      base_url: "https://api.anthropic.com/v1",
      api_type: :anthropic,
      settings: %{"region" => "us"}
    })

    for path <- ["a", "b"],
        do:
          Repo.insert!(%Endpoint{
            org_id: c.org.id,
            url: "https://user:pw@Hooks.Example.com/#{path}?token=x",
            events: ["dsr.completed"],
            secret: "whsec_x"
          })

    Repo.insert!(%Endpoint{
      org_id: c.other.id,
      url: "https://other.example.com/x",
      events: ["dsr.completed"],
      secret: "whsec_y"
    })

    Repo.insert!(%Sink{
      org_id: c.org.id,
      name: "SIEM",
      kind: :syslog,
      config: %{"host" => "siem.example.com", "port" => 6514}
    })
  end

  test "the subprocessor list follows the configuration", c do
    configure(c)
    items = Subprocessors.list(c.org.id)
    by = Map.new(items, &{{&1.category, &1.host}, &1})

    assert %{name: "Anthropic", region: "us", scope: "org", count: 1} =
             by[{"ai_provider", "api.anthropic.com"}]

    # credentials, path and query never leave; two endpoints on one host are one entry
    assert %{count: 2} = by[{"webhook", "hooks.example.com"}]
    assert by[{"audit_sink", "siem.example.com"}]
    assert %{host: nil} = Enum.find(items, &(&1.name == "Object storage"))
    refute Enum.any?(items, &(&1.host == "other.example.com"))
    refute inspect(items) =~ "pw"
    refute inspect(items) =~ "token"

    assert {:ok, %{items: ^items, markdown: md}} =
             Ops.run("compliance.subprocessors", c.owner, %{"org_id" => c.org.id})

    assert md =~ "| ai_provider | Anthropic | api.anthropic.com | us |"
  end

  test "the privacy notice lists the env's data kinds, consent mode and providers", c do
    configure(c)

    assert {:ok, %{markdown: md}} =
             Ops.run("compliance.privacy_notice", c.owner, %{"env_id" => c.env.id})

    assert md =~ "- product usage events and sessions: 365 days"
    assert md =~ "Consent: by region"
    assert md =~ "- Anthropic (api.anthropic.com)"
    # infrastructure is not a service provider; off-by-default kinds are not listed
    refute md =~ "Object storage"
    refute md =~ "per-user settings"
  end

  test "the evidence pack holds the mapped files and no secrets", c do
    configure(c)
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: c.org.id, env_id: c.env.id, name: "server"})

    {:ok, _} =
      Ket.Audit.record(%{
        org_id: c.org.id,
        actor_kind: "member",
        actor_id: c.owner.id,
        op: "scripts.deploy",
        resource_type: "scripts",
        resource_id: "scr_1",
        env_id: c.env.id
      })

    assert {:ok, out} =
             Ops.run("compliance.evidence_export", c.owner, %{"org_id" => c.org.id, "days" => 30})

    assert out.url =~ "/api/v1/objects/"
    assert "README.md" = hd(out.files)

    {:ok, zip} = Storage.get("#{c.org.id}/compliance/evidence.zip")
    {:ok, entries} = :zip.unzip(zip, [:memory])
    files = Map.new(entries, fn {n, d} -> {to_string(n), d} end)

    assert Enum.sort(Map.keys(files)) == Enum.sort(out.files)

    assert %{"require_2fa" => false, "members" => [%{"email" => "o@b.c", "two_factor" => true}]} =
             Jason.decode!(files["members.json"])

    assert [%{"kind" => "sk", "name" => "server", "age_days" => 0}] =
             Jason.decode!(files["keys.json"])

    assert [%{"op" => "scripts.deploy", "resource" => "scr_1"}] =
             Jason.decode!(files["deployments.json"])

    assert files["audit.jsonl"] =~ ~s("op":"scripts.deploy")
    assert [%{"env_id" => _, "policies" => [_ | _]}] = Jason.decode!(files["retention.json"])
    assert Enum.any?(Jason.decode!(files["subprocessors.json"]), &(&1["name"] == "Anthropic"))
    assert files["README.md"] =~ "| `members.json` | CC6.1 Logical access"

    all = Enum.map_join(files, "\n", &elem(&1, 1))
    refute all =~ sk
    refute all =~ "s3cr3t"
    refute all =~ "whsec_x"
  end

  test "the evidence export needs compliance:admin", c do
    m = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%Membership{org_id: c.org.id, member_id: m.id, role: "viewer"})
    viewer = %Actor{kind: :member, id: m.id, org_id: c.org.id, request_id: "req-2"}

    assert {:error, %{code: :forbidden}} =
             Ops.run("compliance.evidence_export", viewer, %{"org_id" => c.org.id})
  end
end
