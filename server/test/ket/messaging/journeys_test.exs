defmodule Ket.Messaging.JourneysTest do
  # Journeys (roadmap #117, 05 §11.1–§11.2): the journeys.* Ops, every built-in node type on a fake clock (seams in
  # `config :ket, Ket.Messaging.Journeys`), event and cohort-event triggers through `Triggers.handle/2` (the
  # `Ket.Ingest.FanOut` hook), wait_until / exit_on / goal, pause and resume, the chaos case (a step re-run after its
  # node died between the send and the commit sends once), `$journey_step` events, test mode and stats. Oban and the
  # app env are node-global: not async.
  use Ket.RepoCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ket.Flags.Store, as: FlagStore
  alias Ket.Messaging.{Delivery, Enrollment, Journeys}
  alias Ket.Messaging.Jobs.Step
  alias Ket.Messaging.Journeys.{Engine, Graph, Nodes, Triggers}
  alias Ket.Ops
  alias Ket.Scripts.Bridge.Catalog
  alias Ket.Test.{ConnectorsFixture, FakeESP}

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    esp = FakeESP.start()

    previous =
      for k <- [Ket.Messaging, Ket.Webhooks, Ket.Messaging.Journeys],
          into: %{},
          do: {k, Application.get_env(:ket, k)}

    for k <- [Ket.Messaging, Ket.Webhooks],
        do: Application.put_env(:ket, k, allow_hosts: ["127.0.0.1"])

    t0 = DateTime.truncate(DateTime.utc_now(), :second)
    clock = start_supervised!({Agent, fn -> t0 end})
    me = self()

    Application.put_env(:ket, Ket.Messaging.Journeys,
      clock: fn -> Agent.get(clock, & &1) end,
      profiles: fn _env, _usr ->
        %{
          props: %{
            "$email" => "u@example.com",
            "$marketing_opt_out" => false,
            "$timezone" => "Europe/Rome"
          }
        }
      end,
      emit: fn env, events -> send(me, {:emitted, env, events}) end
    )

    on_exit(fn ->
      FakeESP.stop(esp)

      for {k, v} <- previous,
          do: if(v, do: Application.put_env(:ket, k, v), else: Application.delete_env(:ket, k))
    end)

    on_exit(&Ket.Shard.flush/0)

    {:ok, _} =
      Ops.run("channels.connect", c.admin, %{
        env_id: c.env,
        provider: "postmark",
        name: "pm",
        config: %{"from" => "news@example.com", "base_url" => FakeESP.url(esp, "postmark")},
        secrets: %{"api_key" => "k"}
      })

    {:ok, _} =
      Ops.run("templates.create", c.admin, %{
        project_id: c.project,
        key: "welcome",
        name: "Welcome",
        channel: "email",
        category: "transactional",
        content: %{
          "default_locale" => "en",
          "locales" => %{"en" => %{"subject" => "Welcome", "html" => "<p>Welcome aboard</p>"}}
        }
      })

    Map.merge(c, %{esp: esp, clock: clock, t0: t0, u1: Ket.ID.derive_user(c.env, :app_user, "u1")})
  end

  # --- helpers --------------------------------------------------------------------------------------------------------

  defp graph(trigger, start, nodes, extra \\ %{}),
    do:
      Map.merge(%{"schema" => 1, "trigger" => trigger, "start" => start, "nodes" => nodes}, extra)

  defp live!(c, key, g) do
    {:ok, _} =
      Ops.run("journeys.create", c.admin, %{env_id: c.env, key: key, name: key, draft: g})

    {:ok, %{version: %{version: 1}}} =
      Ops.run("journeys.publish", c.admin, %{env_id: c.env, id: key})

    :ok
  end

  defp enroll!(c, key, app, vars \\ %{}) do
    {:ok, %{status: "enrolled", enrollment_id: id}} =
      Ops.run("journeys.enroll", c.admin, %{
        env_id: c.env,
        journey: key,
        user: %{app_id: app},
        vars: vars
      })

    id
  end

  defp drain(scheduled? \\ false),
    do: Oban.drain_queue(queue: :messaging, with_scheduled: scheduled?, with_recursion: true)

  defp advance(c, ms), do: Agent.update(c.clock, &DateTime.add(&1, ms, :millisecond))

  defp enr(id), do: Repo.get!(Enrollment, id)

  defp kv(c, usr, key) do
    case Ket.UserKV.get(c.env, usr, key) do
      {:ok, %{value: v}} -> v
      _ -> nil
    end
  end

  defp emitted do
    receive do
      {:emitted, _env, events} -> events ++ emitted()
    after
      0 -> []
    end
  end

  defp steps(events), do: for(%{"event" => "$journey_step"} = e <- events, do: e["properties"])

  defp deliveries(c),
    do: Repo.all(from(d in Delivery, where: d.env_id == ^c.env, order_by: [d.channel, d.id]))

  # the WAL form of an accepted event (`Ket.Ingest`)
  defp wal(name, app, props, uuid \\ Ecto.UUID.generate()),
    do:
      {name, System.os_time(:millisecond), nil, app, nil, nil, nil, Ecto.UUID.dump!(uuid),
       Jason.encode!(props), nil, nil, nil, nil, true}

  defp fire(c, rows, ctx \\ %{}),
    do:
      Triggers.handle(
        Map.merge(%{env_id: c.env, key_kind: :sk, import?: false}, ctx),
        List.wrap(rows)
      )

  # --- Ops ----------------------------------------------------------------------------------------------------------

  describe "journeys.* Ops" do
    test "create, update_draft with expected_rev, validate, publish (dry run, errors), list, get, versions",
         c do
      assert {:ok, %{status: "draft", draft_rev: 1, live_version: nil, draft: draft}} =
               Ops.run("journeys.create", c.admin, %{
                 env_id: c.env,
                 key: "onb",
                 name: "Onboarding"
               })

      assert draft["trigger"] == %{"type" => "api"}

      assert {:error, %{code: :conflict}} =
               Ops.run("journeys.create", c.admin, %{env_id: c.env, key: "onb", name: "Again"})

      bad =
        graph(%{"type" => "event", "event" => "signup"}, "n1", %{
          "n1" => %{"type" => "send", "channel" => "email", "template" => "nope", "next" => "n2"},
          "n2" => %{"type" => "wait", "duration_ms" => 10, "next" => "ghost"},
          "n3" => %{"type" => "custom", "node" => "mine"},
          "lonely" => %{"type" => "exit"}
        })

      assert {:ok, %{draft_rev: 2}} =
               Ops.run("journeys.update_draft", c.admin, %{
                 env_id: c.env,
                 id: "onb",
                 draft: bad,
                 expected_rev: 1
               })

      assert {:error, %{code: :conflict}} =
               Ops.run("journeys.update_draft", c.admin, %{
                 env_id: c.env,
                 id: "onb",
                 name: "X",
                 expected_rev: 1
               })

      assert {:ok,
              %{
                valid: false,
                errors: errors,
                warnings: warnings,
                events: %{"start" => ["signup"]}
              }} =
               Ops.run("journeys.validate", c.admin, %{env_id: c.env, id: "onb"})

      fields = MapSet.new(errors, &{&1.node, &1.field})

      assert MapSet.subset?(
               MapSet.new([{"n1", "template"}, {"n2", "duration_ms"}, {"n3", "node"}]),
               fields
             )

      assert {"n2", "next"} in fields
      assert Enum.any?(warnings, &(&1.node == "lonely"))

      assert {:error, %{code: :invalid_input, details: %{errors: [_ | _]}}} =
               Ops.run("journeys.publish", c.admin, %{env_id: c.env, id: "onb", dry_run: true})

      assert {:error, %{code: :invalid_input}} =
               Ops.run("journeys.publish", c.admin, %{env_id: c.env, id: "onb"})

      # an unsaved graph is checked without saving it
      good =
        graph(%{"type" => "event", "event" => "signup"}, "n1", %{
          "n1" => %{
            "type" => "send",
            "channel" => "email",
            "template" => "welcome",
            "next" => "n2"
          },
          "n2" => %{"type" => "exit"}
        })

      assert {:ok, %{valid: true, errors: []}} =
               Ops.run("journeys.validate", c.admin, %{env_id: c.env, id: "onb", graph: good})

      {:ok, _} =
        Ops.run("journeys.update_draft", c.admin, %{env_id: c.env, id: "onb", draft: good})

      assert {:ok,
              %{
                dry_run: true,
                version: nil,
                estimate: %{basis: "event"},
                journey: %{status: "draft"}
              }} =
               Ops.run("journeys.publish", c.admin, %{env_id: c.env, id: "onb", dry_run: true})

      assert {:ok, %{dry_run: false, journey: %{status: "live", live_version: 1}, version: v}} =
               Ops.run("journeys.publish", c.admin, %{env_id: c.env, id: "onb"})

      # stored templates are pinned to their version at publish
      assert v.graph["nodes"]["n1"]["template"] == "welcome" and v.events["start"] == ["signup"]

      {:ok, j} = Journeys.get(c.env, "onb")
      {:ok, ver} = Journeys.version(j, 1)
      assert ver.compiled["nodes"]["n1"]["template_version"] == 1

      assert {:ok, %{journeys: [%{key: "onb"}]}} =
               Ops.run("journeys.list", c.admin, %{env_id: c.env, status: "live"})

      assert {:ok, %{journeys: []}} =
               Ops.run("journeys.list", c.admin, %{env_id: c.env, status: "paused"})

      assert {:ok, %{journeys: [_]}} =
               Ops.run("journeys.list", c.admin, %{env_id: c.env, q: "ONB"})

      assert {:ok, %{id: "jrn_" <> _ = id}} =
               Ops.run("journeys.get", c.admin, %{env_id: c.env, id: "onb"})

      assert {:ok, %{key: "onb"}} = Ops.run("journeys.get", c.admin, %{env_id: c.env, id: id})

      assert {:error, %{code: :not_found}} =
               Ops.run("journeys.get", c.admin, %{env_id: c.env, id: "nope"})

      assert {:ok, %{versions: [%{version: 1}]}} =
               Ops.run("journeys.versions", c.admin, %{env_id: c.env, id: id})

      assert {:ok, %{node_types: types}} =
               Ops.run("journeys.node_types", c.admin, %{env_id: c.env})

      assert Enum.map(types, & &1.type) -- Graph.types() == []
      refute Enum.any?(types, &(&1.type == "custom"))

      # a broadcast trigger needs an existing cohort (#118)
      assert {:ok, %{valid: false, errors: [%{field: "trigger.cohort"} | _]}} =
               Ops.run("journeys.validate", c.admin, %{
                 env_id: c.env,
                 id: "onb",
                 graph: graph(%{"type" => "broadcast"}, "n", %{"n" => %{"type" => "exit"}})
               })

      # loops must pass a wait of at least 1 h
      loop = %{
        "a" => %{"type" => "wait", "duration_ms" => 60_000, "next" => "b"},
        "b" => %{"type" => "branch", "cases" => [%{"if" => "true", "next" => "a"}], "else" => nil}
      }

      assert {:ok, %{valid: false, errors: [%{field: "next"}]}} =
               Ops.run("journeys.validate", c.admin, %{
                 env_id: c.env,
                 id: "onb",
                 graph: graph(%{"type" => "api"}, "a", loop)
               })

      loop = put_in(loop, ["a", "duration_ms"], 3_600_000)

      assert {:ok, %{valid: true}} =
               Ops.run("journeys.validate", c.admin, %{
                 env_id: c.env,
                 id: "onb",
                 graph: graph(%{"type" => "api"}, "a", loop)
               })
    end

    test "enroll: entry rules, user forms, a non-live journey; the script bridge maps to the Op",
         c do
      live!(
        c,
        "api",
        graph(%{"type" => "api"}, "w", %{
          "w" => %{"type" => "wait", "duration_ms" => 60_000, "next" => nil}
        })
      )

      assert {:ok, %{status: "enrolled", enrollment_id: "enr_" <> _}} =
               Ops.run("journeys.enroll", c.admin, %{
                 env_id: c.env,
                 journey: "api",
                 user: c.u1,
                 vars: %{"a" => 1}
               })

      # reentry "never" (default)
      assert {:ok, %{status: "already_enrolled", reason: "reentry", enrollment_id: nil}} =
               Ops.run("journeys.enroll", c.admin, %{
                 env_id: c.env,
                 journey: "api",
                 user: %{app_id: "u1"}
               })

      assert {:error, %{code: :invalid_input}} =
               Ops.run("journeys.enroll", c.admin, %{
                 env_id: c.env,
                 journey: "api",
                 user: %{app_id: ""}
               })

      assert {:error, %{code: :invalid_input}} =
               Ops.run("journeys.enroll", c.admin, %{
                 env_id: c.env,
                 journey: "api",
                 user: %{app_id: "u9"},
                 vars: %{"big" => String.duplicate("x", 17_000)}
               })

      # audience KEX and a cooldown
      g =
        graph(
          %{"type" => "api"},
          "w",
          %{"w" => %{"type" => "wait", "duration_ms" => 60_000, "next" => nil}},
          %{
            "entry" => %{
              "audience" => ~s(vars.plan == "pro"),
              "reentry" => %{"cooldown_ms" => 86_400_000}
            }
          }
        )

      live!(c, "aud", g)

      assert {:ok, %{status: "ineligible", reason: "audience"}} =
               Ops.run("journeys.enroll", c.admin, %{
                 env_id: c.env,
                 journey: "aud",
                 user: %{app_id: "u2"},
                 vars: %{"plan" => "free"}
               })

      id = enroll!(c, "aud", "u2", %{"plan" => "pro"})
      drain(true)
      assert enr(id).state == "completed"

      assert {:ok, %{status: "ineligible", reason: "cooldown"}} =
               Ops.run("journeys.enroll", c.admin, %{
                 env_id: c.env,
                 journey: "aud",
                 user: %{app_id: "u2"},
                 vars: %{"plan" => "pro"}
               })

      advance(c, 86_400_001)
      assert enroll!(c, "aud", "u2", %{"plan" => "pro"}) != id

      {:ok, _} =
        Ops.run("journeys.create", c.admin, %{env_id: c.env, key: "draft-only", name: "D"})

      assert {:error, %{code: :conflict}} =
               Ops.run("journeys.enroll", c.admin, %{
                 env_id: c.env,
                 journey: "draft-only",
                 user: %{app_id: "u1"}
               })

      assert {:ok, {"messaging:write", {:op, "journeys.enroll", "messaging:send"}}} =
               Catalog.fetch("journeys.enroll")
    end
  end

  # --- nodes --------------------------------------------------------------------------------------------------------

  describe "node types on the fake clock" do
    setup c do
      {:ok, _} =
        Ops.run("flags.create", c.admin, %{
          "project_id" => c.project,
          "key" => "f",
          "name" => "F",
          "value_type" => "boolean"
        })

      {:ok, f} = FlagStore.get(c.env, "f")

      {:ok, e} =
        Ops.run("webhooks.create", c.admin, %{
          org_id: c.org,
          env_id: c.env,
          url: FakeESP.url(c.esp, "hook") <> "/hook",
          events: ["message.sent"]
        })

      {:ok, _} =
        Ops.run("channels.connect", c.admin, %{
          env_id: c.env,
          provider: "webhook",
          name: "wh",
          config: %{"endpoint_id" => e.id}
        })

      %{variant: hd(f.variants)["key"]}
    end

    test "every built-in node type runs; waits schedule on the clock; $journey_step per step",
         c do
      nodes = %{
        "kv" => %{
          "type" => "action",
          "action" => "kv.set",
          "key" => "stage",
          "value" => "started",
          "next" => "flag"
        },
        "flag" => %{
          "type" => "action",
          "action" => "flag.override",
          "flag" => "f",
          "variant" => c.variant,
          "ttl_ms" => 3_600_000,
          "next" => "track"
        },
        "track" => %{
          "type" => "action",
          "action" => "event.track",
          "event" => "journey_touch",
          "properties" => %{"k" => 1},
          "next" => "inbox"
        },
        "inbox" => %{"type" => "in_app", "message" => "welcome_banner", "next" => "offer"},
        "offer" => %{
          "type" => "grant_offer",
          "offer" => "discount10",
          "value" => 10,
          "ttl_ms" => 86_400_000,
          "next" => "br"
        },
        "br" => %{
          "type" => "branch",
          "cases" => [
            %{"if" => ~s(vars.plan == "free"), "next" => "done"},
            %{"if" => ~s(vars.plan == "pro"), "next" => "split"}
          ],
          "else" => "done"
        },
        "split" => %{
          "type" => "split",
          "arms" => [
            %{"key" => "a", "weight" => 100_000, "next" => "w1"},
            %{"key" => "b", "weight" => 0, "next" => "done"}
          ]
        },
        "w1" => %{"type" => "wait", "duration_ms" => 86_400_000, "next" => "local"},
        "local" => %{"type" => "wait", "until_local_time" => "09:00", "next" => "mail"},
        "mail" => %{
          "type" => "send",
          "channel" => "email",
          "template" => "welcome",
          "next" => "hook"
        },
        "hook" => %{
          "type" => "action",
          "action" => "webhook",
          "data" => %{"x" => 1},
          "next" => "del"
        },
        "del" => %{"type" => "action", "action" => "kv.delete", "key" => "stage", "next" => "wu"},
        "wu" => %{
          "type" => "wait_until",
          "event" => "purchase",
          "timeout_ms" => 3_600_000,
          "next" => "done",
          "timeout_next" => "done"
        },
        "done" => %{"type" => "exit"}
      }

      live!(c, "all", graph(%{"type" => "api"}, "kv", nodes))
      id = enroll!(c, "all", "u1", %{"plan" => "pro"})
      drain()

      e = enr(id)
      assert {e.state, e.node} == {"waiting", "local"}
      assert DateTime.compare(e.next_at, DateTime.add(c.t0, 86_400, :second)) == :eq
      assert e.vars["$splits"] == %{"split" => "a"} and e.vars["$offer"]["key"] == "discount10"

      assert kv(c, c.u1, "stage") == "started"
      assert %{"variant" => v, "source" => _} = kv(c, c.u1, "$flags.f")
      assert v == c.variant
      assert [%{"message" => "welcome_banner", "journey" => "all"}] = kv(c, c.u1, "$inbox")
      assert %{"value" => 10, "source" => "journey:jrn_" <> _} = kv(c, c.u1, "$offer.discount10")

      events = emitted()

      assert [%{"app_user_id" => "u1", "properties" => %{"k" => 1, "$journey" => "all"}}] =
               for(%{"event" => "journey_touch"} = x <- events, do: x)

      ran = steps(events)
      assert Enum.map(ran, & &1["$node"]) == ~w(kv flag track inbox offer br split w1)

      assert %{"$port" => "case_1", "$node_type" => "branch", "$version" => 1, "$status" => "ok"} =
               Enum.at(ran, 5)

      assert %{"$port" => "a"} = Enum.at(ran, 6)
      assert Enum.all?(ran, &(&1["$journey"] == "all" and &1["$enrollment"] == id))

      # a day later: the local-time wait, the send, the webhook, kv.delete, then wait_until times out
      advance(c, 86_400_000)
      drain(true)

      e = enr(id)
      assert {e.state, e.node} == {"completed", "done"}
      assert kv(c, c.u1, "stage") == nil

      assert [mail, hook] = deliveries(c)

      assert {mail.channel, mail.source, mail.node_id, mail.journey_id} ==
               {"email", "journey", "mail", e.journey_id}

      assert mail.template_version == 1
      assert {hook.channel, hook.category} == {"webhook", "operational"}
      assert [{"postmark", _}] = FakeESP.log(c.esp)

      # the webhook node's data reaches the endpoint as a message.sent webhook delivery
      Oban.drain_queue(queue: :webhooks, with_scheduled: true)
      assert [_, {"hook", req}] = FakeESP.log(c.esp)
      data = Jason.decode!(req.body)["data"]["data"]
      assert data["x"] == 1 and data["enrollment_id"] == id and data["journey"]["node"] == "hook"

      ran = steps(emitted())
      assert Enum.map(ran, & &1["$node"]) == ~w(local mail hook del wu wu done)

      assert [%{"$port" => "waiting"}, %{"$port" => "timeout"}] =
               Enum.filter(ran, &(&1["$node"] == "wu"))

      assert {:ok, %{nodes: nodes, totals: %{enrolled: 1, by_state: %{"completed" => 1}}}} =
               Ops.run("journeys.stats", c.admin, %{env_id: c.env, id: "all"})

      assert nodes["br"].ports == %{"case_1" => 1} and nodes["br"].entered == 1
      assert nodes["mail"].ports == %{"queued" => 1} and map_size(nodes["mail"].sends) == 1
      assert nodes["wu"].ports == %{"waiting" => 1, "timeout" => 1}
    end

    test "a failing node follows on_error; an undeployed custom node does not publish", c do
      mail = %{"type" => "send", "channel" => "email", "template" => "welcome", "next" => "x"}
      nodes = %{"mail" => mail, "x" => %{"type" => "exit"}}

      for {key, on_error, state} <- [{"fail", "fail", "failed"}, {"exit", "exit", "exited"}] do
        live!(c, key, graph(%{"type" => "api"}, "mail", nodes, %{"on_error" => on_error}))
        {:ok, j} = Journeys.get(c.env, key)
        {:ok, v} = Journeys.version(j, 1)

        # a test run without the member's address: the send node errors
        {:ok, %{enrollment_id: id}} =
          Engine.enroll(j, v, %{user_id: c.u1, app_user_id: "u1"}, test: true)

        drain()

        assert %{state: ^state, trace: [%{"node" => "mail", "status" => "error", "error" => _}]} =
                 enr(id)
      end

      assert {:ok, %{valid: false, errors: [%{node: "c", field: "node"}]}} =
               Ops.run("journeys.validate", c.admin, %{
                 env_id: c.env,
                 id: "fail",
                 graph:
                   graph(%{"type" => "api"}, "c", %{
                     "c" => %{"type" => "custom", "node" => "lead_score"}
                   })
               })
    end

    test "next_local: the next HH:MM in the zone, across a DST gap" do
      assert Nodes.next_local(~U[2026-03-01 10:00:00Z], "09:00", "Europe/Rome") ==
               ~U[2026-03-02 08:00:00Z]

      assert Nodes.next_local(~U[2026-03-01 07:00:00Z], "09:00", "Europe/Rome") ==
               ~U[2026-03-01 08:00:00Z]

      # 02:30 does not exist on 2026-03-29 in Rome: the gap's end (03:00 CEST)
      assert Nodes.next_local(~U[2026-03-28 12:00:00Z], "02:30", "Europe/Rome") ==
               ~U[2026-03-29 01:00:00Z]
    end
  end

  # --- triggers and events ------------------------------------------------------------------------------------------

  describe "triggers" do
    test "an event trigger with where enrolls once per event; reentry never; unverified pk events change nothing",
         c do
      g =
        graph(
          %{"type" => "event", "event" => "signup", "where" => ~s(event.props.plan == "pro")},
          "kv",
          %{
            "kv" => %{
              "type" => "action",
              "action" => "kv.set",
              "key" => "plan",
              "value" => "x",
              "next" => nil
            }
          }
        )

      live!(c, "trig", g)
      uuid = Ecto.UUID.generate()

      fire(c, [
        wal("signup", "u1", %{"plan" => "free"}),
        wal("signup", "u2", %{"plan" => "pro"}, uuid)
      ])

      fire(c, wal("signup", "u2", %{"plan" => "pro"}, uuid))
      fire(c, wal("signup", "u2", %{"plan" => "pro"}))
      fire(c, wal("pageview", "u3", %{}))

      assert [e] = Repo.all(Enrollment)

      assert e.app_user_id == "u2" and e.vars == %{"plan" => "pro"} and
               e.event["name"] == "signup"

      # an /import batch never triggers; an unverified pk event (strict env) neither
      fire(c, wal("signup", "u4", %{"plan" => "pro"}), %{import?: true})
      unverified = put_elem(wal("signup", "u5", %{"plan" => "pro"}), 13, false)
      fire(c, unverified, %{key_kind: :pk})
      assert Repo.aggregate(Enrollment, :count) == 1

      drain()
      assert enr(e.id).state == "completed"

      # a paused journey takes no new enrollments
      {:ok, _} = Ops.run("journeys.pause", c.admin, %{env_id: c.env, id: "trig"})
      fire(c, wal("signup", "u6", %{"plan" => "pro"}))
      assert Repo.aggregate(Enrollment, :count) == 1
    end

    test "cohort_entered starts the journey for its cohort only; a cohort without emit_events is refused",
         c do
      rules = %{rules: [%{scope: "user", prop: "country", op: "eq", value: "IT"}]}

      {:ok, coh} =
        Ops.run("cohorts.create", c.admin, %{
          project_id: c.project,
          name: "Italy",
          key: "italy",
          emit_events: true,
          definition: rules
        })

      {:ok, quiet} =
        Ops.run("cohorts.create", c.admin, %{
          project_id: c.project,
          name: "Quiet",
          key: "quiet",
          definition: rules
        })

      exit_node = %{"x" => %{"type" => "exit"}}

      {:ok, _} = Ops.run("journeys.create", c.admin, %{env_id: c.env, key: "q", name: "Q"})
      quiet_graph = graph(%{"type" => "cohort_entered", "cohort" => quiet.key}, "x", exit_node)

      assert {:ok, %{valid: false, errors: [%{field: "trigger.cohort"}]}} =
               Ops.run("journeys.validate", c.admin, %{env_id: c.env, id: "q", graph: quiet_graph})

      live!(c, "coh", graph(%{"type" => "cohort_entered", "cohort" => "italy"}, "x", exit_node))

      fire(c, [
        wal("$cohort_entered", "u1", %{"$cohort" => coh.id, "$cohort_key" => "italy"}),
        wal("$cohort_entered", "u2", %{"$cohort" => quiet.id, "$cohort_key" => "quiet"}),
        wal("$cohort_exited", "u3", %{"$cohort" => coh.id, "$cohort_key" => "italy"})
      ])

      assert [%{app_user_id: "u1"}] = Repo.all(Enrollment)
    end

    test "wait_until: the event moves on, its timeout job is stale", c do
      nodes = %{
        "wu" => %{
          "type" => "wait_until",
          "event" => "purchase",
          "timeout_ms" => 3_600_000,
          "next" => "thanks",
          "timeout_next" => "nudge"
        },
        "thanks" => %{
          "type" => "action",
          "action" => "kv.set",
          "key" => "bought",
          "value" => true,
          "next" => nil
        },
        "nudge" => %{
          "type" => "action",
          "action" => "kv.set",
          "key" => "nudged",
          "value" => true,
          "next" => nil
        }
      }

      live!(c, "wu", graph(%{"type" => "api"}, "wu", nodes))
      id = enroll!(c, "wu", "u1")
      drain()

      e = enr(id)
      assert {e.state, e.waiting_for, e.node} == {"waiting", "purchase", "wu"}
      assert DateTime.compare(e.next_at, DateTime.add(c.t0, 3600, :second)) == :eq

      fire(c, wal("purchase", "u1", %{"amount" => 5}))
      drain(true)

      e = enr(id)
      assert e.state == "completed" and e.event["props"] == %{"amount" => 5}
      assert kv(c, c.u1, "bought") == true and kv(c, c.u1, "nudged") == nil

      assert {:ok, %{nodes: %{"wu" => %{ports: %{"event" => 1, "waiting" => 1}}}}} =
               Ops.run("journeys.stats", c.admin, %{env_id: c.env, id: "wu"})
    end

    test "an event that both resumes a wait_until and reaches an exiting goal exits", c do
      nodes = %{
        "wu" => %{
          "type" => "wait_until",
          "event" => "purchase",
          "timeout_ms" => 3_600_000,
          "next" => "thanks",
          "timeout_next" => nil
        },
        "thanks" => %{
          "type" => "action",
          "action" => "kv.set",
          "key" => "thanked",
          "value" => true,
          "next" => nil
        }
      }

      g =
        graph(%{"type" => "api"}, "wu", nodes, %{
          "goal" => %{"event" => "purchase", "exit" => true}
        })

      live!(c, "wug", g)
      id = enroll!(c, "wug", "u1")
      drain()

      fire(c, wal("purchase", "u1", %{}))
      drain(true)

      assert %{state: "exited", goal_reached_at: %DateTime{}} = enr(id)
      assert kv(c, c.u1, "thanked") == nil
    end

    test "exit_on exits; a goal is recorded once and exits with goal.exit; nothing is sent after",
         c do
      g =
        graph(
          %{"type" => "api"},
          "w",
          %{
            "w" => %{"type" => "wait", "duration_ms" => 86_400_000, "next" => "mail"},
            "mail" => %{
              "type" => "send",
              "channel" => "email",
              "template" => "welcome",
              "next" => nil
            }
          },
          %{
            "exit_on" => [%{"event" => "unsubscribe_clicked"}],
            "goal" => %{"event" => "purchase", "within_ms" => 7 * 86_400_000, "exit" => true}
          }
        )

      live!(c, "goal", g)
      a = enroll!(c, "goal", "u1")
      b = enroll!(c, "goal", "u2")
      x = enroll!(c, "goal", "u3")
      drain()

      fire(c, [
        wal("unsubscribe_clicked", "u1", %{}),
        wal("purchase", "u2", %{}),
        wal("purchase", "u2", %{})
      ])

      assert enr(a).state == "exited"
      assert %{state: "exited", goal_reached_at: %DateTime{}} = enr(b)

      advance(c, 86_400_000)
      drain(true)
      assert enr(x).state == "completed"
      assert [%{user_id: usr}] = deliveries(c)
      assert usr == Ket.ID.derive_user(c.env, :app_user, "u3")

      assert {:ok, %{totals: %{goal_reached: 1, by_state: %{"exited" => 2, "completed" => 1}}}} =
               Ops.run("journeys.stats", c.admin, %{env_id: c.env, id: "goal"})
    end
  end

  # --- lifecycle and chaos --------------------------------------------------------------------------------------------

  describe "pause, resume, archive and re-runs" do
    test "a paused journey holds users at their step; resume continues them; archive exits everyone",
         c do
      g =
        graph(%{"type" => "api"}, "w", %{
          "w" => %{"type" => "wait", "duration_ms" => 3_600_000, "next" => "kv"},
          "kv" => %{
            "type" => "action",
            "action" => "kv.set",
            "key" => "after",
            "value" => 1,
            "next" => nil
          }
        })

      live!(c, "p", g)
      id = enroll!(c, "p", "u1")
      drain()

      assert {:ok, %{status: "paused"}} =
               Ops.run("journeys.pause", c.admin, %{env_id: c.env, id: "p"})

      assert {:error, %{code: :conflict}} =
               Ops.run("journeys.enroll", c.admin, %{
                 env_id: c.env,
                 journey: "p",
                 user: %{app_id: "u2"}
               })

      advance(c, 3_600_000)
      drain(true)

      assert %{state: "waiting", waiting_for: "$resume", node: "kv"} = enr(id)
      assert kv(c, c.u1, "after") == nil

      # publishing while paused keeps it paused
      assert {:ok, %{journey: %{status: "paused", live_version: 2}}} =
               Ops.run("journeys.publish", c.admin, %{env_id: c.env, id: "p"})

      assert {:ok, %{status: "live"}} =
               Ops.run("journeys.resume", c.admin, %{env_id: c.env, id: "p"})

      drain(true)
      assert %{state: "completed", version: 1} = enr(id)
      assert kv(c, c.u1, "after") == 1

      other = enroll!(c, "p", "u2")
      assert enr(other).version == 2

      assert {:ok, %{status: "archived"}} =
               Ops.run("journeys.archive", c.admin, %{env_id: c.env, id: "p"})

      assert enr(other).state == "exited"
      drain(true)
      assert kv(c, Ket.ID.derive_user(c.env, :app_user, "u2"), "after") == nil

      assert {:error, %{code: :conflict}} =
               Ops.run("journeys.update_draft", c.admin, %{env_id: c.env, id: "p", name: "again"})
    end

    test "chaos: a step re-run after its jobs node died between the send and the commit sends once",
         c do
      g =
        graph(%{"type" => "api"}, "mail", %{
          "mail" => %{
            "type" => "send",
            "channel" => "email",
            "template" => "welcome",
            "next" => "x"
          },
          "x" => %{"type" => "exit"}
        })

      live!(c, "chaos", g)
      id = enroll!(c, "chaos", "u1")

      [job] = Repo.all(from(j in Oban.Job, where: j.worker == "Ket.Messaging.Jobs.Step"))
      before = enr(id)

      # the first run sends and commits, then the node "dies": the commit is lost (the row goes back) and the job,
      # never completed, is rescued and runs again
      assert :ok = Step.perform(job)

      Repo.delete_all(
        from(j in Oban.Job, where: j.worker == "Ket.Messaging.Jobs.Step" and j.id != ^job.id)
      )

      Repo.update_all(from(e in Enrollment, where: e.id == ^id),
        set: [node: before.node, step_seq: before.step_seq, state: before.state]
      )

      assert :ok = Step.perform(job)
      # a duplicate of the same job (two nodes picked it) is stale
      assert :ok = Step.perform(job)
      assert :ok = Engine.step(job.args)

      drain(true)

      assert [d] = deliveries(c)
      assert d.node_id == "mail" and d.status in ["sent", "delivered"]
      assert [{"postmark", _}] = FakeESP.log(c.esp)
      assert enr(id).state == "completed"

      # the step job is unique per (enrollment, step_seq)
      args = %{"enrollment_id" => id, "node" => "x", "step_seq" => 99}
      assert {:ok, %Oban.Job{conflict?: false}} = Oban.insert(Step.new(args))
      assert {:ok, %Oban.Job{conflict?: true}} = Oban.insert(Step.new(args))
    end
  end

  # --- test mode ----------------------------------------------------------------------------------------------------

  describe "test mode" do
    test "runs the draft for one user: email to the member, waits compressed, a trace, no $journey_step",
         c do
      g =
        graph(%{"type" => "event", "event" => "signup"}, "mail", %{
          "mail" => %{
            "type" => "send",
            "channel" => "email",
            "template" => "welcome",
            "next" => "w"
          },
          "w" => %{"type" => "wait", "duration_ms" => 86_400_000, "next" => "kv"},
          "kv" => %{
            "type" => "action",
            "action" => "kv.set",
            "key" => "tested",
            "value" => true,
            "next" => "track"
          },
          "track" => %{
            "type" => "action",
            "action" => "event.track",
            "event" => "trial_started",
            "next" => "hook"
          },
          "hook" => %{"type" => "action", "action" => "webhook", "next" => nil}
        })

      {:ok, _} =
        Ops.run("journeys.create", c.admin, %{env_id: c.env, key: "t", name: "T", draft: g})

      assert {:ok, %{enrollment_id: id, version: -1, to: "a@b.c"}} =
               Ops.run("journeys.test", c.admin, %{
                 env_id: c.env,
                 id: "t",
                 user: %{app_id: "u1"},
                 event: %{"name" => "signup", "props" => %{"plan" => "pro"}}
               })

      drain()
      e = enr(id)
      assert e.test and e.state == "waiting"
      # 1 day compressed 1000x
      assert DateTime.compare(e.next_at, DateTime.add(c.t0, 86_400, :millisecond)) == :eq
      assert e.vars == %{"plan" => "pro"}

      drain(true)

      assert {:ok, %{state: "completed", test: true, trace: trace}} =
               Ops.run("journeys.test_run", c.admin, %{env_id: c.env, id: id})

      assert Enum.map(trace, & &1["node"]) == ~w(mail w kv track hook)
      assert [%{"port" => "queued", "delivery_id" => "dlv_" <> _} | _] = trace
      # event.track and webhook are skipped: no real event, no webhook delivery
      assert Enum.map(Enum.take(trace, -2), & &1["port"]) == ~w(skipped skipped)

      assert [%{source: "test"}] = deliveries(c)
      assert [{"postmark", req}] = FakeESP.log(c.esp)
      assert Jason.decode!(req.body)["To"] =~ "a@b.c"
      assert emitted() == []
      assert kv(c, c.u1, "tested") == true

      # test runs are not counted in stats and are not listed with real enrollments
      assert {:ok, %{totals: %{enrolled: 0}}} =
               Ops.run("journeys.stats", c.admin, %{env_id: c.env, id: "t"})

      assert {:ok, %{enrollments: []}} =
               Ops.run("journeys.enrollments", c.admin, %{env_id: c.env, id: "t"})

      assert {:ok, %{enrollments: [_]}} =
               Ops.run("journeys.enrollments", c.admin, %{env_id: c.env, id: "t", test: true})

      # live needs a published version
      assert {:error, %{code: :conflict}} =
               Ops.run("journeys.test", c.admin, %{
                 env_id: c.env,
                 id: "t",
                 user: %{app_id: "u1"},
                 version: "live"
               })
    end
  end
end
