defmodule Ket.Compliance.PIIOpsTest do
  # privacy_settings.*, pii_rules.*, pii_findings.list (06 §5.4, §7) and the EnvConfig snapshot they feed
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Compliance.PII.Findings
  alias Ket.Ingest.EnvConfig
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :production})

    {:ok, dev} =
      Tenancy.create_environment(%{project_id: p.id, slug: "dev", name: "D", kind: :development})

    Findings.reset()
    c = %{org: org, p: p, prod: prod, dev: dev}
    Map.merge(c, %{admin: org_member(c, "admin"), reader: project_member(c, "project_admin")})
  end

  defp org_member(c, role) do
    m = Repo.insert!(%Member{email: "#{role}#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: c.org.id, member_id: m.id, role: role})
    %Actor{kind: :member, id: m.id, org_id: c.org.id, request_id: "req-1"}
  end

  defp project_member(c, role) do
    %{id: id} = actor = org_member(c, "member")
    Repo.insert!(%ProjectGrant{project_id: c.p.id, member_id: id, role: role})
    actor
  end

  test "privacy_settings: defaults, update merges, ingest config follows, admins only, audited",
       c do
    assert {:ok, %{ip_mode: "drop", geo_precision: "city", ua_mode: "parsed"}} =
             Ops.run("privacy_settings.get", c.admin, %{"env_id" => c.prod.id})

    assert {:error, %{code: :forbidden}} =
             Ops.run("privacy_settings.update", c.reader, %{
               "env_id" => c.prod.id,
               "ip_mode" => "full"
             })

    assert {:ok, %{ip_mode: "truncate", geo_precision: "country", ua_mode: "parsed"}} =
             Ops.run("privacy_settings.update", c.admin, %{
               "env_id" => c.prod.id,
               "ip_mode" => "truncate",
               "geo_precision" => "country"
             })

    assert {:ok, %{ip_mode: "truncate", geo_precision: "country", ua_mode: "full"}} =
             Ops.run("privacy_settings.update", c.admin, %{
               "env_id" => c.prod.id,
               "ua_mode" => "full"
             })

    cfg = EnvConfig.get(c.prod.id)
    assert cfg.store_ip == :truncated
    assert cfg.privacy == %{ip_mode: :truncate, geo_precision: :country, ua_mode: :full}

    assert [
             %Entry{
               changes: %{
                 "ip_mode" => ["drop", "truncate"],
                 "geo_precision" => ["city", "country"]
               }
             },
             _
           ] =
             Repo.all(from(e in Entry, where: e.op == "privacy_settings.update", order_by: e.id))

    assert {:error, %{code: :invalid_input}} =
             Ops.run("privacy_settings.update", c.admin, %{
               "env_id" => c.prod.id,
               "ip_mode" => "all"
             })
  end

  test "pii_rules: list, update with validation, test with draft rules", c do
    assert {:ok, %{production: true, detectors: ds, actions: a, next: nil}} =
             Ops.run("pii_rules.list", c.reader, %{"env_id" => c.prod.id})

    assert length(ds) == 11

    assert %{name: "credit_card", locked: true, enabled: true} =
             Enum.find(ds, &(&1.name == "credit_card"))

    assert a["contact"]["feedback"] == "flag_only"

    assert {:ok, %{detectors: [%{name: "url_credentials"}], next: next}} =
             Ops.run("pii_rules.list", c.reader, %{"env_id" => c.prod.id, "limit" => 1})

    assert {:ok, %{detectors: [%{name: "sensitive_param"}]}} =
             Ops.run("pii_rules.list", c.reader, %{
               "env_id" => c.prod.id,
               "limit" => 1,
               "after" => next
             })

    # production refuses weaker secrets
    assert {:error,
            %{code: :invalid_input, details: %{errors: [%{path: "/actions/secret/crash"}]}}} =
             Ops.run("pii_rules.update", c.admin, %{
               "env_id" => c.prod.id,
               "actions" => %{"secret" => %{"crash" => "keep"}}
             })

    assert {:error, %{code: :forbidden}} =
             Ops.run("pii_rules.update", c.reader, %{
               "env_id" => c.prod.id,
               "disabled" => ["phone"]
             })

    assert {:ok, %{detectors: ds, actions: a}} =
             Ops.run("pii_rules.update", c.admin, %{
               "env_id" => c.prod.id,
               "actions" => %{"contact" => %{"event_props" => "hash"}},
               "disabled" => ["phone"],
               "custom" => [
                 %{"name" => "order_ref", "class" => "contact", "pattern" => "ORD-\\d{6}"}
               ]
             })

    assert a["contact"]["event_props"] == "hash" and a["contact"]["crash"] == "redact"
    assert %{enabled: false} = Enum.find(ds, &(&1.name == "phone"))
    assert %{builtin: false, pattern: "ORD-\\d{6}"} = Enum.find(ds, &(&1.name == "order_ref"))

    # the ingest snapshot follows at once
    policy = EnvConfig.get(c.prod.id).pii_policy
    assert [{"order_ref", :contact, _}] = policy.custom
    assert policy.skip_flag_props

    # the $flag/$variant scan switch: on by default, off scans them, a non-boolean is refused
    assert {:ok, %{skip_flag_props: true}} =
             Ops.run("pii_rules.list", c.reader, %{"env_id" => c.prod.id})

    assert {:ok, %{skip_flag_props: false}} =
             Ops.run("pii_rules.update", c.admin, %{
               "env_id" => c.prod.id,
               "skip_flag_props" => false
             })

    refute EnvConfig.get(c.prod.id).pii_policy.skip_flag_props

    assert {:error, %{code: :invalid_input}} =
             Ops.run("pii_rules.update", c.admin, %{
               "env_id" => c.prod.id,
               "skip_flag_props" => "no"
             })

    refute :phone in policy.detectors

    # a second update merges actions
    assert {:ok, %{actions: a}} =
             Ops.run("pii_rules.update", c.admin, %{
               "env_id" => c.prod.id,
               "actions" => %{"contact" => %{"crash" => "flag_only"}}
             })

    assert {a["contact"]["event_props"], a["contact"]["crash"]} == {"hash", "flag_only"}

    assert {:ok, %{result: result, dropped: false, findings: fs}} =
             Ops.run("pii_rules.test", c.reader, %{
               "env_id" => c.prod.id,
               "text" => "see ORD-123456 ada@example.com",
               "context" => "event_props"
             })

    # contact values are hashed in event props now (email and the custom order_ref)
    assert result =~ ~r/\Asee h:[A-Z2-7]{16} h:[A-Z2-7]{16}\z/
    assert Enum.map(fs, & &1.detector) == ["email", "order_ref"]

    # a throwaway pepper per call: the Op is no oracle for the env's real hash tokens
    assert {:ok, %{result: again}} =
             Ops.run("pii_rules.test", c.reader, %{
               "env_id" => c.prod.id,
               "text" => "see ORD-123456 ada@example.com",
               "context" => "event_props"
             })

    assert again != result

    assert {:ok, %{result: %{"a" => "[redacted:vip]"}, findings: [%{path: "/a"}]}} =
             Ops.run("pii_rules.test", c.reader, %{
               "env_id" => c.prod.id,
               "value" => %{"a" => "VIP-7"},
               "context" => "crash",
               "rules" => %{
                 "custom" => [%{"name" => "vip", "class" => "secret", "pattern" => "VIP-\\d"}]
               }
             })

    # draft rules are not saved
    assert {:ok, %{detectors: ds}} = Ops.run("pii_rules.list", c.reader, %{"env_id" => c.prod.id})
    refute Enum.any?(ds, &(&1.name == "vip"))

    assert {:error, %{code: :invalid_input}} =
             Ops.run("pii_rules.test", c.reader, %{
               "env_id" => c.prod.id,
               "text" => "x",
               "rules" => %{
                 "custom" => [%{"name" => "bad", "class" => "secret", "pattern" => "("}]
               }
             })
  end

  test "pii_findings.list: sampled once per minute and detector, filtered, paged, values never stored",
       c do
    f = fn d, path -> %{class: :contact, detector: d, path: path, action: :redact} end

    :ok =
      Findings.record(c.prod.id, :crash, "e1", [
        f.(:email, ["exception", "0", "value"]),
        f.(:email, ["message"]),
        f.(:phone, ["extra", "a/b"])
      ])

    # throttled: the same detector and context within the window is counted, not sampled
    :ok = Findings.record(c.prod.id, :crash, "e2", [f.(:email, ["message"])])
    :ok = Findings.record(c.prod.id, :event_props, "e3", [f.(:email, ["note"])])
    :ok = Findings.record(c.dev.id, :crash, "e4", [f.(:email, ["message"])])

    assert {:ok, %{findings: all, next: nil}} =
             Ops.run("pii_findings.list", c.reader, %{"env_id" => c.prod.id})

    assert length(all) == 4
    assert Enum.all?(all, &String.starts_with?(&1.id, "pif_"))
    assert Enum.map(all, & &1.ref) |> Enum.uniq() |> Enum.sort() == ["e1", "e3"]
    assert Enum.find(all, &(&1.detector == "phone")).path == "/extra/a~1b"

    assert {:ok, %{findings: [%{context: "event_props", path: "/note"}]}} =
             Ops.run("pii_findings.list", c.reader, %{
               "env_id" => c.prod.id,
               "context" => "event_props"
             })

    assert {:ok, %{findings: [_], next: next}} =
             Ops.run("pii_findings.list", c.reader, %{"env_id" => c.prod.id, "limit" => 1})

    assert is_binary(next)

    assert {:ok, %{findings: [%{detector: "phone"}]}} =
             Ops.run("pii_findings.list", c.reader, %{
               "env_id" => c.prod.id,
               "detector" => "phone"
             })
  end
end
