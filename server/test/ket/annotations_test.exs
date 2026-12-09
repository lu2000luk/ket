defmodule Ket.AnnotationsTest do
  # 22 §19 (#431): automatic annotations from bus events, one row per entity; toggles hide and restore; retention.
  use Ket.RepoCase, async: true

  alias Ket.Annotations
  alias Ket.Annotations.{Annotation, Auto}
  alias Ket.Tenancy

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{
        project_id: p.id,
        slug: "production",
        name: "P",
        kind: :production
      })

    {:ok, dev} =
      Tenancy.create_environment(%{project_id: p.id, slug: "dev", name: "D", kind: :development})

    %{org: org.id, p: p.id, prod: prod.id, dev: dev.id}
  end

  # a bus event as `Ket.Webhooks.Dispatch` emits it
  defp bus(c, type, object, env, event_id) do
    Auto.on_event(%{
      type: type,
      org_id: c.org,
      project_id: c.p,
      env_id: env,
      object: object,
      event_id: event_id,
      created_at: "2026-12-01T10:00:00Z"
    })
  end

  defp rows(c),
    do: Repo.all(from(a in Annotation, where: a.project_id == ^c.p, order_by: a.starts_at))

  defp visible(c) do
    {:ok, {rows, _}} = Annotations.list(c.p, %{}, limit: 100)
    Enum.map(rows, & &1.kind)
  end

  test "fixture events write one automatic row per entity, also when redelivered", c do
    deploy = %{"id" => "dep_1", "version" => "1.4.2", "deployed_at" => "2026-12-01T09:00:00Z"}

    flag = %{
      "flag_id" => "flg_1",
      "flag_key" => "checkout",
      "version" => 3,
      "change" => "enabled"
    }

    halted = %{"flag_key" => "checkout", "action" => "paused"}
    script = %{"slug" => "welcome", "version" => 2, "track" => "stable"}

    for _ <- 1..2 do
      bus(c, "release.deployed", deploy, c.prod, "evt_1")
      bus(c, "flag.changed", flag, c.prod, "evt_2")
      bus(c, "flag.rollout_halted", halted, c.prod, "evt_3")
      bus(c, "script.deployed", script, c.prod, "evt_4")
      bus(c, "experiment.started", %{"key" => "exp"}, c.prod, "evt_5")
      bus(c, "ai.routing_changed", %{"summary" => "rule r1 created"}, c.prod, "evt_6")
      # an org event: its project in the object, every env
      Auto.on_event(%{
        type: "release.created",
        org_id: c.org,
        object: %{"id" => "rel_1", "version" => "1.4.2", "project_id" => c.p},
        event_id: "evt_7"
      })

      bus(c, "annotation.created", %{"id" => "ann_x", "text" => "no echo"}, nil, "evt_8")
      bus(c, "insight.created", %{"id" => "ins_1"}, c.prod, "evt_9")
    end

    assert Enum.sort(Enum.map(rows(c), & &1.kind)) ==
             ~w(ai_routing deploy experiment flag flag release script_deploy)

    assert %Annotation{text: "Deployed 1.4.2", source: "auto", env_id: env, starts_at: at} =
             Enum.find(rows(c), &(&1.kind == "deploy"))

    assert env == c.prod
    assert at == ~U[2026-12-01 09:00:00.000000Z]
    assert %Annotation{env_id: nil} = Enum.find(rows(c), &(&1.kind == "release"))

    assert %Annotation{text: "Flag checkout: enabled"} =
             Enum.find(rows(c), &(&1.source_ref =~ "flg_1"))
  end

  test "incidents and broadcast runs are ranges, open until their end event", c do
    inc = %{"id" => "inc_1", "title" => "Error rate", "started_at" => "2026-12-01T08:00:00Z"}
    bus(c, "incident.firing", inc, c.prod, "evt_1")
    assert [%Annotation{kind: "incident", open: true, ends_at: nil}] = rows(c)

    bus(
      c,
      "incident.resolved",
      Map.put(inc, "resolved_at", "2026-12-01T09:30:00Z"),
      c.prod,
      "evt_2"
    )

    # a late redelivery of the start never reopens it
    bus(c, "incident.firing", inc, c.prod, "evt_1")

    assert [%Annotation{open: false, ends_at: ~U[2026-12-01 09:30:00.000000Z]}] = rows(c)

    run = %{"id" => "bcr_1", "run" => 1}
    bus(c, "broadcast.run_started", %{"name" => "Winter", "run" => run}, c.prod, "evt_3")
    done = Map.put(run, "completed_at", "2026-12-01T11:00:00Z")
    bus(c, "broadcast.run_completed", %{"name" => "Winter", "run" => done}, c.prod, "evt_4")

    assert %Annotation{open: false, starts_at: ~U[2026-12-01 10:00:00.000000Z]} =
             Enum.find(rows(c), &(&1.kind == "broadcast"))
  end

  test "kind toggles and env overrides hide rows and turning them back on restores them", c do
    bus(
      c,
      "flag.changed",
      %{"flag_id" => "flg_1", "flag_key" => "f", "version" => 1},
      c.prod,
      "e1"
    )

    bus(
      c,
      "flag.changed",
      %{"flag_id" => "flg_1", "flag_key" => "f", "version" => 2},
      c.dev,
      "e2"
    )

    bus(c, "ai.routing_changed", %{"summary" => "x"}, c.prod, "e3")

    {:ok, _} =
      Annotations.create(c.p, %{
        text: "Launch",
        kind: "manual",
        source: "member",
        starts_at: DateTime.utc_now()
      })

    # flags show in production only by default; AI routing is off by default
    assert Enum.sort(visible(c)) == ["flag", "manual"]

    {:ok, _} = Annotations.update_settings(c.p, %{kinds: %{"flag" => %{"enabled" => false}}})
    assert visible(c) == ["manual"]

    {:ok, _} =
      Annotations.update_settings(c.p, %{
        kinds: %{
          "flag" => %{"enabled" => true, "envs" => [c.prod, c.dev]},
          "ai_routing" => %{"enabled" => true}
        }
      })

    assert Enum.sort(visible(c)) == ["ai_routing", "flag", "flag", "manual"]

    # nil drops the override: back to the defaults
    {:ok, _} = Annotations.update_settings(c.p, %{kinds: %{"flag" => nil, "ai_routing" => nil}})
    assert Enum.sort(visible(c)) == ["flag", "manual"]

    assert {:error, %{code: :invalid_input}} =
             Annotations.update_settings(c.p, %{kinds: %{"flag" => %{"envs" => ["env_other"]}}})

    # hide / unhide one row
    [manual] = Enum.filter(rows(c), &(&1.kind == "manual"))
    {:ok, hidden} = Annotations.hide(manual, "mem_1")
    assert visible(c) == ["flag"]
    {:ok, all} = Annotations.list(c.p, %{include_hidden: true}, limit: 100)
    assert length(elem(all, 0)) == 4
    {:ok, _} = Annotations.unhide(hidden)
    assert Enum.sort(visible(c)) == ["flag", "manual"]
  end

  test "prune deletes automatic rows past the retention, never manual ones or open ranges", c do
    old = DateTime.add(DateTime.utc_now(), -800 * 86_400)
    mid = DateTime.add(DateTime.utc_now(), -100 * 86_400)

    {:ok, _} =
      Annotations.create(c.p, %{
        text: "Old note",
        kind: "manual",
        source: "member",
        starts_at: old
      })

    {:ok, _} =
      Annotations.upsert_auto(c.p, %{
        kind: "deploy",
        source_ref: "deploy:1",
        text: "d1",
        starts_at: old
      })

    {:ok, _} =
      Annotations.upsert_auto(c.p, %{
        kind: "deploy",
        source_ref: "deploy:2",
        text: "d2",
        starts_at: mid
      })

    {:ok, _} =
      Annotations.upsert_auto(c.p, %{
        kind: "incident",
        source_ref: "incident:1",
        text: "i",
        starts_at: old,
        open: true
      })

    assert Annotations.prune() == 1
    assert Enum.sort(Enum.map(rows(c), & &1.text)) == ["Old note", "d2", "i"]

    {:ok, _} = Annotations.update_settings(c.p, %{retention_days: 30})
    assert Annotations.prune() == 1
    assert Enum.sort(Enum.map(rows(c), & &1.text)) == ["Old note", "i"]
  end

  test "the automatic kinds' bus handler is attached at boot" do
    assert Enum.any?(
             :telemetry.list_handlers([:ket, :webhooks, :event]),
             &(&1.id == "ket-annotations-auto")
           )
  end
end
