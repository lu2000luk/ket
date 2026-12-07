defmodule Ket.Messaging.BroadcastsTest do
  # Broadcasts (roadmap #118, 05 §11.1–§11.2, §16): the broadcasts.* Ops, the chunked plan (members seam, pages of
  # 2), enrollment once per run and user under re-run plan and chunk jobs, the per-minute tick with a recurrence on a
  # fake clock, cancel, and the send pipeline's topic and "unsubscribe from all" checks on broadcast sends. Oban and
  # the app env are node-global: not async.
  use Ket.RepoCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ket.Messaging.{Broadcasts, Delivery, Enrollment, Journey}
  alias Ket.Messaging.Broadcasts.Recurrence
  alias Ket.Ops
  alias Ket.Test.{ConnectorsFixture, FakeESP}

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    esp = FakeESP.start()

    previous =
      for k <- [Ket.Messaging, Ket.Messaging.Journeys, Broadcasts],
          into: %{},
          do: {k, Application.get_env(:ket, k)}

    Application.put_env(:ket, Ket.Messaging, allow_hosts: ["127.0.0.1"])

    t0 = DateTime.truncate(DateTime.utc_now(), :second)
    clock = start_supervised!({Agent, fn -> t0 end})

    Application.put_env(:ket, Ket.Messaging.Journeys,
      clock: fn -> Agent.get(clock, & &1) end,
      # an opt-out region: an opted_in topic default applies (05 §12.3)
      profiles: fn _env, usr ->
        %{
          props: %{
            "$email" => "#{String.slice(usr, -6, 6)}@example.com",
            "$marketing_opt_out" => false
          },
          country: "US"
        }
      end,
      emit: fn _env, _events -> :ok end
    )

    users = Enum.sort(for i <- 1..5, do: Ket.ID.derive_user(c.env, :app_user, "u#{i}"))

    Application.put_env(:ket, Broadcasts,
      members: fn _env, _cohort, after_id ->
        rest = if after_id, do: Enum.drop_while(users, &(&1 <= after_id)), else: users
        page = Enum.take(rest, 2)
        {:ok, %{members: page, next: if(length(rest) > 2, do: List.last(page))}}
      end
    )

    on_exit(fn ->
      FakeESP.stop(esp)

      for {k, v} <- previous,
          do: if(v, do: Application.put_env(:ket, k, v), else: Application.delete_env(:ket, k))
    end)

    {:ok, _} =
      Ops.run("channels.connect", c.admin, %{
        env_id: c.env,
        provider: "postmark",
        name: "pm",
        config: %{"from" => "news@example.com", "base_url" => FakeESP.url(esp, "postmark")},
        secrets: %{"api_key" => "k"}
      })

    {:ok, _} =
      Ops.run("messaging_settings.update", c.admin, %{env_id: c.env, postal_address: "1 Main St"})

    {:ok, _} =
      Ops.run("topics.create", c.admin, %{
        project_id: c.project,
        key: "news",
        name: "News",
        channels: ["email"],
        default_status: "opted_in"
      })

    {:ok, _} =
      Ops.run("templates.create", c.admin, %{
        project_id: c.project,
        key: "newsletter",
        name: "Newsletter",
        channel: "email",
        category: "marketing",
        topic: "news",
        content: %{
          "default_locale" => "en",
          "locales" => %{
            "en" => %{
              "subject" => "News",
              "html" =>
                ~s(<p>Hi</p><a href="{{ ket.unsubscribe_url }}">unsubscribe</a> {{ ket.postal_address }})
            }
          }
        }
      })

    {:ok, _} =
      Ops.run("cohorts.create", c.admin, %{
        project_id: c.project,
        name: "VIP",
        key: "vip",
        definition: %{rules: [%{scope: "user", prop: "plan", op: "eq", value: "pro"}]}
      })

    Map.merge(c, %{esp: esp, clock: clock, t0: t0, users: users})
  end

  defp create!(c, key) do
    {:ok, b} =
      Ops.run("broadcasts.create", c.admin, %{
        env_id: c.env,
        key: key,
        name: key,
        cohort: "vip",
        template: "newsletter"
      })

    b
  end

  defp drain(recursion? \\ true),
    do: Oban.drain_queue(queue: :messaging, with_scheduled: false, with_recursion: recursion?)

  defp advance(c, s), do: Agent.update(c.clock, &DateTime.add(&1, s, :second))
  defp now(c), do: Agent.get(c.clock, & &1)

  defp enrollments(jid),
    do: Repo.all(from(e in Enrollment, where: e.journey_id == ^jid, order_by: e.id))

  defp deliveries(jid),
    do: Repo.all(from(d in Delivery, where: d.journey_id == ^jid, order_by: d.id))

  describe "the recurrence rule" do
    test "parses the supported subset and refuses the rest" do
      assert {:ok, %{freq: "WEEKLY", interval: 2, byday: [1, 3]}} =
               Recurrence.parse("rrule:FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,WE")

      assert {:ok, %{freq: "DAILY", count: 3}} = Recurrence.parse("FREQ=DAILY;COUNT=3")
      assert {:error, _} = Recurrence.parse("rrule:INTERVAL=2")
      assert {:error, _} = Recurrence.parse("rrule:FREQ=YEARLY")
      assert {:error, _} = Recurrence.parse("rrule:FREQ=DAILY;BYHOUR=9")
      assert {:error, _} = Recurrence.parse("rrule:FREQ=WEEKLY;BYDAY=XX")
      assert {:error, _} = Recurrence.parse("rrule:FREQ=DAILY;UNTIL=2026")
    end

    test "next occurrences: weekly days, monthly days a month lacks, count and until" do
      # 2026-03-02 is a Monday
      start = ~U[2026-03-02 09:00:00Z]
      {:ok, weekly} = Recurrence.parse("rrule:FREQ=WEEKLY;BYDAY=MO,TH")
      assert Recurrence.next(weekly, start, start, 1) == ~U[2026-03-05 09:00:00Z]

      assert Recurrence.next(weekly, start, ~U[2026-03-05 09:00:00Z], 2) ==
               ~U[2026-03-09 09:00:00Z]

      {:ok, biweekly} = Recurrence.parse("rrule:FREQ=WEEKLY;INTERVAL=2")
      assert Recurrence.next(biweekly, start, start, 1) == ~U[2026-03-16 09:00:00Z]

      {:ok, monthly} = Recurrence.parse("rrule:FREQ=MONTHLY;BYMONTHDAY=31")
      jan = ~U[2026-01-31 08:00:00Z]
      assert Recurrence.next(monthly, jan, jan, 1) == ~U[2026-03-31 08:00:00Z]

      {:ok, twice} = Recurrence.parse("rrule:FREQ=DAILY;COUNT=2")
      assert Recurrence.next(twice, start, start, 1) == ~U[2026-03-03 09:00:00Z]
      assert Recurrence.next(twice, start, ~U[2026-03-03 09:00:00Z], 2) == nil

      {:ok, until} = Recurrence.parse("rrule:FREQ=DAILY;UNTIL=20260303T120000Z")
      assert Recurrence.next(until, start, start, 1) == ~U[2026-03-03 09:00:00Z]
      assert Recurrence.next(until, start, ~U[2026-03-03 09:00:00Z], 2) == nil

      # a late tick skips the missed occurrences
      {:ok, daily} = Recurrence.parse("rrule:FREQ=DAILY")

      assert Recurrence.next(daily, start, ~U[2026-03-10 10:00:00Z], 1) ==
               ~U[2026-03-11 09:00:00Z]
    end
  end

  describe "broadcasts.*" do
    test "create, dry run, schedule now: planned in chunks, everyone enrolled and messaged once",
         c do
      b = create!(c, "news")
      assert b.kind == "broadcast" and b.status == "draft" and b.cohort == "vip"
      assert b.draft["nodes"]["send"]["template"] == "newsletter"

      assert {:ok, %{dry_run: true, version: nil, estimate: %{basis: "cohort"}}} =
               Ops.run("broadcasts.schedule", c.admin, %{env_id: c.env, id: "news", dry_run: true})

      assert Repo.get!(Journey, b.id).status == "draft"

      assert {:ok,
              %{dry_run: false, broadcast: %{status: "live", runs: 1}, version: %{version: 1}}} =
               Ops.run("broadcasts.schedule", c.admin, %{env_id: c.env, id: "news"})

      assert %{"state" => "planning", "run" => 1} = Repo.get!(Journey, b.id).last_run
      drain()

      j = Repo.get!(Journey, b.id)
      assert %{"state" => "planned", "planned" => 5, "chunks" => 3} = j.last_run
      assert j.next_run_at == nil

      es = enrollments(b.id)
      assert Enum.map(es, & &1.user_id) |> Enum.sort() == c.users
      assert Enum.all?(es, &(&1.state == "completed" and &1.vars["$broadcast_run"] == 1))

      ds = deliveries(b.id)

      assert length(ds) == 5 and
               Enum.all?(ds, &(&1.source == "broadcast" and &1.status == "sent"))

      assert length(FakeESP.log(c.esp)) == 5

      # a re-run plan job and a re-run chunk enroll and send nothing more
      :ok =
        Broadcasts.plan(%{
          "journey_id" => b.id,
          "run" => 1,
          "version" => 1,
          "page" => 0,
          "after" => nil,
          "planned" => 0
        })

      :ok =
        Broadcasts.chunk(%{
          "journey_id" => b.id,
          "run" => 1,
          "version" => 1,
          "page" => 0,
          "users" => c.users
        })

      drain()
      assert length(enrollments(b.id)) == 5
      assert length(FakeESP.log(c.esp)) == 5

      assert {:ok, %{totals: %{enrolled: 5}, nodes: %{"send" => %{sends: %{"sent" => 5}}}}} =
               Ops.run("journeys.stats", c.admin, %{env_id: c.env, id: "news"})
    end

    test "a future schedule waits for the tick; a recurrence runs again until COUNT", c do
      b = create!(c, "weekly")
      at = DateTime.add(c.t0, 3600, :second)

      assert {:ok, %{broadcast: %{runs: 0, recurrence: "rrule:FREQ=DAILY;COUNT=2"} = out}} =
               Ops.run("broadcasts.schedule", c.admin, %{
                 env_id: c.env,
                 id: "weekly",
                 at: DateTime.to_iso8601(at),
                 recurrence: "rrule:FREQ=DAILY;COUNT=2"
               })

      assert DateTime.compare(out.next_run_at, at) == :eq
      assert Broadcasts.tick(now(c)) == 0

      advance(c, 3600)
      assert Broadcasts.tick(now(c)) == 1
      assert Broadcasts.tick(now(c)) == 0
      j = Repo.get!(Journey, b.id)
      assert j.run_seq == 1 and DateTime.compare(j.next_run_at, DateTime.add(at, 86_400)) == :eq
      drain()
      assert length(enrollments(b.id)) == 5

      advance(c, 86_400)
      assert Broadcasts.tick(now(c)) == 1
      j = Repo.get!(Journey, b.id)
      assert j.run_seq == 2 and j.next_run_at == nil
      drain()

      es = enrollments(b.id)
      assert length(es) == 10

      assert es |> Enum.map(& &1.vars["$broadcast_run"]) |> Enum.frequencies() == %{
               1 => 5,
               2 => 5
             }

      assert length(deliveries(b.id)) == 10

      advance(c, 86_400)
      assert Broadcasts.tick(now(c)) == 0
    end

    test "cancel: a run being planned stops; enrolled recipients exit before their send", c do
      b = create!(c, "c1")
      {:ok, _} = Ops.run("broadcasts.schedule", c.admin, %{env_id: c.env, id: "c1"})

      assert {:ok, %{exited: 0, broadcast: %{next_run_at: nil, run: %{"state" => "cancelled"}}}} =
               Ops.run("broadcasts.cancel", c.admin, %{env_id: c.env, id: "c1"})

      drain()
      assert enrollments(b.id) == []

      b2 = create!(c, "c2")
      {:ok, _} = Ops.run("broadcasts.schedule", c.admin, %{env_id: c.env, id: "c2"})
      # the plan job, then the chunk jobs: everyone enrolled, no step run yet
      drain(false)
      drain(false)
      assert length(enrollments(b2.id)) == 5

      assert {:ok, %{exited: 5}} =
               Ops.run("broadcasts.cancel", c.admin, %{env_id: c.env, id: "c2"})

      drain()
      assert Enum.all?(enrollments(b2.id), &(&1.state == "exited"))
      assert deliveries(b2.id) == []
      assert FakeESP.log(c.esp) == []
    end

    test "cancel racing the tick: no run starts after a cancel, a run claimed before it is cancelled",
         c do
      b = create!(c, "race")
      at = DateTime.add(c.t0, 3600, :second)

      {:ok, _} =
        Ops.run("broadcasts.schedule", c.admin, %{
          env_id: c.env,
          id: "race",
          at: DateTime.to_iso8601(at),
          recurrence: "rrule:FREQ=DAILY;COUNT=3"
        })

      advance(c, 3600)
      # the tick's read, then a cancel commits before its claim
      stale = Repo.get!(Journey, b.id)
      {:ok, _} = Ops.run("broadcasts.cancel", c.admin, %{env_id: c.env, id: "race"})
      assert Broadcasts.start_run(stale, now(c)) == {:ok, :stale}
      j = Repo.get!(Journey, b.id)
      assert j.run_seq == 0 and j.next_run_at == nil

      # a run already claimed is the one cancelled
      b2 = create!(c, "race2")
      {:ok, _} = Ops.run("broadcasts.schedule", c.admin, %{env_id: c.env, id: "race2"})
      j2 = Repo.get!(Journey, b2.id)
      assert j2.run_seq == 1
      assert {:ok, _, _} = Broadcasts.cancel(%{env_id: c.env}, "race2")
      j2 = Repo.get!(Journey, b2.id)

      assert j2.cancelled_run == 1 and j2.last_run["run"] == 1 and
               j2.last_run["state"] == "cancelled"

      drain()
      assert enrollments(b2.id) == []
    end

    test "errors, full graphs and the list", c do
      assert {:error, %{code: :invalid_input}} =
               Ops.run("broadcasts.create", c.admin, %{env_id: c.env, key: "x", name: "x"})

      assert {:error, %{code: :invalid_input}} =
               Ops.run("broadcasts.create", c.admin, %{
                 env_id: c.env,
                 key: "x",
                 name: "x",
                 draft: %{"schema" => 1, "trigger" => %{"type" => "api"}}
               })

      {:ok, _} = Ops.run("journeys.create", c.admin, %{env_id: c.env, key: "flow", name: "Flow"})

      assert {:error, %{code: :conflict}} =
               Ops.run("broadcasts.schedule", c.admin, %{env_id: c.env, id: "flow"})

      create!(c, "news")
      past = DateTime.add(now(c), -3600) |> DateTime.to_iso8601()

      assert {:error, %{code: :invalid_input, details: %{field: "at"}}} =
               Ops.run("broadcasts.schedule", c.admin, %{env_id: c.env, id: "news", at: past})

      assert {:error, %{code: :invalid_input, details: %{field: "recurrence"}}} =
               Ops.run("broadcasts.schedule", c.admin, %{
                 env_id: c.env,
                 id: "news",
                 recurrence: "rrule:FREQ=HOURLY"
               })

      graph = %{
        "schema" => 1,
        "trigger" => %{"type" => "broadcast", "cohort" => "nope"},
        "start" => "x",
        "nodes" => %{"x" => %{"type" => "exit"}}
      }

      {:ok, _} =
        Ops.run("broadcasts.create", c.admin, %{
          env_id: c.env,
          key: "full",
          name: "Full",
          draft: graph
        })

      assert {:error,
              %{code: :invalid_input, details: %{errors: [%{"field" => "trigger.cohort"}]}}} =
               Ops.run("broadcasts.schedule", c.admin, %{env_id: c.env, id: "full"})

      assert {:ok, %{broadcasts: list, next: nil}} =
               Ops.run("broadcasts.list", c.admin, %{env_id: c.env})

      assert list |> Enum.map(& &1.key) |> Enum.sort() == ["full", "news"]
    end

    test "topic opt-outs and unsubscribe-from-all suppress broadcast sends", c do
      [u1, u2 | _] = c.users

      {:ok, _} =
        Ops.run("subscriptions.set_user", c.admin, %{
          env_id: c.env,
          user_id: u1,
          choices: [%{topic: "news", status: "opted_out"}]
        })

      assert {:ok, %{unsubscribed_all: true, subscriptions: [%{status: "opted_out"}]}} =
               Ops.run("subscriptions.set_user", c.admin, %{
                 env_id: c.env,
                 user_id: u2,
                 unsubscribe_all: true
               })

      b = create!(c, "news")
      {:ok, _} = Ops.run("broadcasts.schedule", c.admin, %{env_id: c.env, id: "news"})
      drain()

      by_user = Map.new(deliveries(b.id), &{&1.user_id, {&1.status, &1.reason}})
      assert by_user[u1] == {"suppressed", "topic"}
      assert by_user[u2] == {"suppressed", "unsubscribed"}
      assert length(FakeESP.log(c.esp)) == 3

      # an opt-in clears the unsubscribe
      assert {:ok, %{unsubscribed_all: false}} =
               Ops.run("subscriptions.set_user", c.admin, %{
                 env_id: c.env,
                 user_id: u2,
                 choices: [%{topic: "news", status: "opted_in"}]
               })

      assert {:error, %{code: :invalid_input}} =
               Ops.run("subscriptions.set_user", c.admin, %{env_id: c.env, user_id: u2})
    end
  end
end
