defmodule Ket.Integrations.GrafanaAnnotationsTest do
  # 22 §21 (roadmap #432): chart annotations both ways against a stateful fake of Grafana's annotations API (v12's
  # behaviour: `timeEnd` = `time` for a moment, PATCH keeps what is not sent, `matchAny`, 404 JSON). App env and Oban
  # are node-global: not async.
  use Ket.RepoCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ket.Annotations.{Annotation, Auto}
  alias Ket.{Integrations, Ops, Tenancy}
  alias Ket.Integrations.{AnnotationPull, Integration}
  alias Ket.Integrations.Jobs.{Annotate, Pull, Run}
  alias Ket.Integrations.Kinds.Grafana
  alias Ket.Test.ConnectorsFixture

  defmodule FakeGrafana do
    @moduledoc false
    # rows in an Agent: %{id => item}; `calls` counts writes
    import Plug.Conn

    def init(o), do: o

    def start_link(_ \\ []),
      do:
        Agent.start_link(fn -> %{next: 1, rows: %{}, calls: [], down: false} end,
          name: __MODULE__
        )

    def child_spec(_), do: %{id: __MODULE__, start: {__MODULE__, :start_link, []}}

    def rows,
      do: Agent.get(__MODULE__, &(&1.rows |> Map.values() |> Enum.sort_by(fn r -> r["id"] end)))

    def down(v), do: Agent.update(__MODULE__, &%{&1 | down: v})

    def calls do
      Agent.get_and_update(__MODULE__, &{Enum.reverse(&1.calls), %{&1 | calls: []}})
    end

    # what a person does in Grafana
    def add(item) do
      Agent.get_and_update(__MODULE__, fn s ->
        t = item["time"]

        row =
          Map.merge(
            %{
              "id" => s.next,
              "alertId" => 0,
              "timeEnd" => t,
              "tags" => [],
              "updated" => now(),
              "login" => "ops"
            },
            item
          )

        {s.next, %{s | next: s.next + 1, rows: Map.put(s.rows, s.next, row)}}
      end)
    end

    def edit(id, change),
      do:
        Agent.update(__MODULE__, fn s ->
          update_in(s.rows[id], &(&1 |> Map.merge(change) |> Map.put_new("updated", now())))
        end)

    def remove(id), do: Agent.update(__MODULE__, &%{&1 | rows: Map.delete(&1.rows, id)})

    # an edit made now is later than any earlier change of a row
    def now, do: System.system_time(:millisecond) + 1000

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn)
      conn = fetch_query_params(conn)
      down? = Agent.get(__MODULE__, & &1.down)

      if conn.method != "GET",
        do: Agent.update(__MODULE__, &%{&1 | calls: [{conn.method, decode(body)} | &1.calls]})

      cond do
        down? -> json(conn, 500, %{"message" => "down"})
        get_req_header(conn, "authorization") != ["Bearer glsa_good"] -> json(conn, 401, %{})
        true -> api(conn, conn.method, conn.path_info, decode(body))
      end
    end

    defp decode(""), do: nil
    defp decode(b), do: Jason.decode!(b)

    defp api(conn, "GET", ["api", "annotations"], _) do
      q = conn.query_string |> URI.query_decoder() |> Enum.to_list()
      one = Map.new(q)
      tags = for {"tags", v} <- q, do: v
      {from, to} = {int(one["from"]), int(one["to"])}
      dash = one["dashboardUID"]

      list =
        for r <- rows(),
            from == nil or (r["time"] <= to and r["timeEnd"] >= from),
            tags == [] or Enum.any?(r["tags"], &tag?(&1, tags)),
            dash == nil or r["dashboardUID"] == dash,
            do: r

      json(conn, 200, list |> Enum.sort_by(&(-&1["timeEnd"])) |> Enum.take(int(one["limit"])))
    end

    defp api(conn, "GET", ["api", "annotations", id], _),
      do: found(conn, id, &json(conn, 200, &1))

    defp api(conn, "POST", ["api", "annotations"], b) do
      id = add(Map.reject(b, fn {_k, v} -> v == nil end))
      json(conn, 200, %{"message" => "Annotation added", "id" => id})
    end

    defp api(conn, "PATCH", ["api", "annotations", id], b),
      do:
        found(conn, id, fn r ->
          edit(r["id"], Map.put(b, "updated", System.system_time(:millisecond)))
          json(conn, 200, %{"message" => "Annotation patched"})
        end)

    defp api(conn, "DELETE", ["api", "annotations", id], _),
      do:
        found(conn, id, fn r ->
          remove(r["id"])
          json(conn, 200, %{"message" => "Annotation deleted"})
        end)

    defp found(conn, id, fun) do
      case Enum.find(rows(), &(&1["id"] == int(id))) do
        nil -> json(conn, 404, %{"message" => "Annotation not found"})
        r -> fun.(r)
      end
    end

    # Grafana matches a bare tag against the key of `key:value` tags too
    defp tag?(tag, wanted), do: tag in wanted or hd(String.split(tag, ":")) in wanted
    defp int(nil), do: nil
    defp int(s), do: String.to_integer(s)

    defp json(conn, status, body),
      do:
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(status, Jason.encode!(body))
  end

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    start_supervised!(FakeGrafana)

    bandit =
      start_supervised!({Bandit, plug: FakeGrafana, port: 0, ip: :loopback, startup_log: false})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    Application.put_env(:ket, Grafana, allow_hosts: ["127.0.0.1"])
    on_exit(fn -> Application.delete_env(:ket, Grafana) end)
    Integrations.Annotations.attach()
    Map.put(c, :base, "http://127.0.0.1:#{port}")
  end

  defp run(c, op, input), do: Ops.run(op, c.admin, input)
  defp prj(c, extra), do: Map.merge(%{org_id: c.org, project_id: c.project}, extra)

  defp install(c, config, scope \\ %{}) do
    {:ok, %{id: id}} =
      run(
        c,
        "integrations.create",
        prj(
          c,
          Map.merge(scope, %{
            kind: "grafana",
            name: "grafana",
            config: Map.put(config, "url", c.base),
            credentials: %{"token" => "glsa_good"}
          })
        )
      )

    id
  end

  defp write(c, op, input),
    do: run(c, "annotations." <> op, Map.put(input, :project_id, c.project))

  defp note(c, text, extra \\ %{}) do
    {:ok, a} =
      write(c, "create", Map.merge(%{text: text, starts_at: ago(1), env_id: c.env}, extra))

    a
  end

  defp ago(hours),
    do: DateTime.utc_now() |> DateTime.add(-hours, :hour) |> DateTime.truncate(:millisecond)

  defp ms(t), do: DateTime.to_unix(t, :millisecond)
  defp row(id), do: Repo.get(Annotation, id)

  # runs the queued pushes
  defp push do
    for job <- Oban.Testing.all_enqueued(repo: Repo.impl(), worker: Annotate) do
      result = Oban.Testing.perform_job(Annotate, job.args, repo: Repo.impl())
      Repo.delete_all(from j in Oban.Job, where: j.id == ^job.id)
      result
    end
  end

  # one live poll
  defp poll(id) do
    i = Repo.get!(Integration, id)
    target = %{org_id: i.org_id, project_id: i.project_id, env_id: i.env_id}
    sync(target, id, :sync, %{"pull" => true})
  end

  # a member's "Sync now"
  defp sync_now(c, id), do: sync(prj(c, %{}), id, :sync, %{})

  # one job as its last attempt
  defp last_try(job),
    do: Oban.Testing.perform_job(Annotate, job.args, repo: Repo.impl(), attempt: 8)

  defp waiting, do: Oban.Testing.all_enqueued(repo: Repo.impl(), worker: Annotate)

  defp set_jobs(changes),
    do: Repo.update_all(from(j in Oban.Job, where: j.state != "completed"), set: changes)

  defp sync(target, id, kind, params) do
    {:ok, run} = Integrations.start_run(target, id, kind, params, "test")
    :ok = Oban.Testing.perform_job(Run, %{run_id: run.id}, repo: Repo.impl())
    {:ok, run} = Integrations.get_run(target, run.id)
    run
  end

  describe "push" do
    test "creates, updates and deletes with the managed tags, only what changed", c do
      int = install(c, %{"dashboard_uid" => "ops", "tags" => ["prod-cluster"]})
      env = Tenancy.get_environment(c.env)
      a = note(c, "Launched checkout", %{tags: ["launch"]})
      assert push() == [:ok]

      assert [%{"id" => gid, "text" => "Launched checkout", "dashboardUID" => "ops"} = g] =
               FakeGrafana.rows()

      assert Enum.sort(g["tags"]) ==
               Enum.sort([
                 "ket",
                 "ket:#{env.slug}",
                 "ket:manual",
                 "ket:id:#{a.id}",
                 "launch",
                 "prod-cluster"
               ])

      assert g["time"] == ms(a.starts_at)
      assert g["timeEnd"] == g["time"]

      assert {:ok, %{grafana: [%{integration_id: ^int, deleted: false, url: url}]}} =
               write(c, "get", %{id: a.id})

      assert url =~ "/d/ops?from="
      FakeGrafana.calls()

      {:ok, _} = write(c, "update", %{id: a.id, ends_at: ago(0)})
      assert push() == [:ok]
      assert [{"PATCH", patch}] = FakeGrafana.calls()
      assert Map.keys(patch) == ["time", "timeEnd"]

      # the same job again changes nothing
      row = row(a.id)
      Integrations.Annotations.queue(int, row, %{})
      assert push() == [:ok]
      assert FakeGrafana.calls() == []

      # hidden: gone from Grafana; shown again: back
      {:ok, _} = write(c, "hide", %{id: a.id})
      push()
      assert FakeGrafana.rows() == []
      {:ok, _} = write(c, "unhide", %{id: a.id})
      push()
      assert [%{"id" => gid2}] = FakeGrafana.rows()
      assert gid2 != gid

      {:ok, _} = write(c, "delete", %{id: a.id})
      assert push() == [:ok]
      assert FakeGrafana.rows() == []
    end

    test "automatic kinds by the install's filter; an incident is one annotation that gets its end",
         c do
      install(c, %{"annotation_kinds" => ["incident", "script_deploy"]})
      note(c, "not selected")

      ev = fn type, o ->
        Auto.on_event(%{
          type: type,
          org_id: c.org,
          project_id: c.project,
          env_id: c.env,
          object: o,
          event_id: type
        })
      end

      # one start for both events, as the incident has
      {from, to} = {iso(ago(2)), iso(ago(1))}
      ev.("script.deployed", %{"slug" => "welcome", "version" => 2, "track" => "stable"})
      ev.("incident.firing", %{"id" => "inc_1", "title" => "Errors", "started_at" => from})
      assert Enum.all?(push(), &(&1 == :ok))
      assert [deploy, inc] = Enum.sort_by(FakeGrafana.rows(), & &1["text"])
      assert "script:welcome" in deploy["tags"]
      assert inc["timeEnd"] == inc["time"]

      ev.("incident.resolved", %{
        "id" => "inc_1",
        "title" => "Errors",
        "started_at" => from,
        "resolved_at" => to
      })

      push()
      assert [_, inc] = Enum.sort_by(FakeGrafana.rows(), & &1["text"])
      assert (inc["timeEnd"] - inc["time"]) in 3_599_000..3_601_000
    end

    test "a lost answer never duplicates; a failure keeps the job; notes on one dashboard stay in Ket",
         c do
      int = install(c, %{})
      a = note(c, "x")
      # the create reached Grafana but its answer did not reach Ket
      gid =
        FakeGrafana.add(%{
          "time" => ms(a.starts_at),
          "text" => "x",
          "tags" => ["ket", "ket:id:" <> a.id]
        })

      assert push() == [:ok]
      assert [%{"id" => ^gid}] = FakeGrafana.rows()
      assert %{"grafana_id" => ^gid} = row(a.id).grafana[int]

      FakeGrafana.down(true)
      note(c, "y")
      assert [{:error, "Grafana answered HTTP 500: down"}] = push()
      FakeGrafana.down(false)

      {:ok, dsh} = run(c, "dashboards.create", %{project_id: c.project, name: "D"})
      note(c, "z", %{scope: "dashboard", scope_id: dsh.id})
      push()
      assert length(FakeGrafana.rows()) == 1
    end
  end

  describe "an outage longer than the retries" do
    setup c do
      int = install(c, %{})
      [edited, hidden, deleted] = for t <- ~w(edited hidden deleted), do: note(c, t)
      push()
      assert length(FakeGrafana.rows()) == 3
      %{int: int, edited: edited, hidden: hidden, deleted: deleted}
    end

    defp change_all(c) do
      {:ok, _} = write(c, "update", %{id: c.edited.id, text: "edited later", ends_at: ago(0)})
      {:ok, _} = write(c, "hide", %{id: c.hidden.id})
      {:ok, _} = write(c, "delete", %{id: c.deleted.id})
    end

    test "the jobs wait instead of giving up; Sync now runs them", c do
      FakeGrafana.down(true)
      change_all(c)
      jobs = waiting()
      assert length(jobs) == 3
      for j <- jobs, do: assert({:snooze, 3_600} = last_try(j))

      # as Oban leaves a snoozed job
      later = DateTime.add(DateTime.utc_now(), 3_600)
      set_jobs(state: "scheduled", scheduled_at: later)
      # a poll or a new change adds no second one; the change runs its own now
      {:ok, _} = write(c, "update", %{id: c.edited.id, text: "edited again"})
      assert ["available", "scheduled", "scheduled"] = Enum.sort(for j <- waiting(), do: j.state)

      FakeGrafana.down(false)
      assert %{status: :ok} = sync_now(c, c.int)
      assert Enum.all?(waiting(), &(&1.state == "available"))
      assert push() == [:ok, :ok, :ok]
      assert [%{"text" => "edited again"} = g] = FakeGrafana.rows()
      assert g["timeEnd"] > g["time"]
    end

    test "edits and hidden rows whose jobs are lost are queued by the next run, the live poll too",
         c do
      {:ok, _} =
        run(c, "integrations.update", prj(c, %{id: c.int, config: %{"annotations" => "both"}}))

      change_all(c)
      Repo.delete_all(from j in Oban.Job, where: j.worker == ^inspect(Annotate))
      # a deletion is only in its job: not repaired here, and never dropped by the job
      assert %{status: :ok, stats: %{"queued" => 2}} = poll(c.int)
      push()

      assert Enum.sort(for r <- FakeGrafana.rows(), do: r["text"]) == ["deleted", "edited later"]
      assert %{stats: %{"queued" => 0}} = poll(c.int)
    end

    test "a disabled integration keeps the jobs of what Grafana has", c do
      {:ok, _} = run(c, "integrations.update", prj(c, %{id: c.int, enabled: false}))
      change_all(c)
      assert push() == List.duplicate({:snooze, 3_600}, 3)
      # nothing in Grafana to change
      Integrations.Annotations.queue(c.int, note(c, "new"), %{})
      assert push() == [:ok]
    end
  end

  describe "both ways" do
    test "Grafana's annotations come in, edits go both ways, and nothing echoes", c do
      int = install(c, %{"annotations" => "both", "dashboard_uid" => "ops"})
      t = ms(ago(3))

      gid =
        FakeGrafana.add(%{
          "time" => t,
          "timeEnd" => t + 60_000,
          "text" => "DB failover",
          "tags" => ["db", ~s(we"ird)],
          "dashboardUID" => "ops",
          "panelId" => 4
        })

      # an alert's state change and another Ket's push are not imported
      FakeGrafana.add(%{"time" => t, "text" => "alert", "alertId" => 9, "dashboardUID" => "ops"})

      FakeGrafana.add(%{
        "time" => t,
        "text" => "z",
        "tags" => ["ket:id:ann_x"],
        "dashboardUID" => "ops"
      })

      ours = note(c, "Ours")
      push()

      assert %{status: :ok, stats: %{"created" => 1, "skipped" => 1}} = poll(int)

      assert {:ok, %{annotations: [%{kind: "grafana"} = a]}} =
               write(c, "list", %{kinds: ["grafana"]})

      assert %{
               text: "DB failover",
               source: "grafana",
               tags: ["db", "weird"],
               env_id: nil,
               created_by: "ops"
             } = a

      assert ms(a.ends_at) - ms(a.starts_at) == 60_000
      assert [%{url: url}] = a.grafana
      assert url =~ "viewPanel=4"

      # no echo: polls and their writes queue no push
      FakeGrafana.calls()
      assert %{stats: %{"created" => 0, "updated" => 0}} = poll(int)
      assert push() == []
      assert FakeGrafana.calls() == []

      # edited in Grafana: both kinds of rows follow; managed tags are not taken
      [our_gid] = for %{"text" => "Ours"} = r <- FakeGrafana.rows(), do: r["id"]
      FakeGrafana.edit(gid, %{"text" => "DB failover (planned)", "updated" => FakeGrafana.now()})
      tags = Enum.find(FakeGrafana.rows(), &(&1["id"] == our_gid))["tags"]
      FakeGrafana.edit(our_gid, %{"tags" => ["reviewed" | tags], "updated" => FakeGrafana.now()})
      assert %{stats: %{"updated" => 2}} = poll(int)
      assert row(a.id).text == "DB failover (planned)"
      assert row(ours.id).tags == ["reviewed"]
      assert row(ours.id).text == "Ours"
      assert push() == []
      assert %{stats: %{"updated" => 0}} = poll(int)

      # edited in Ket: Grafana's own follows too
      {:ok, _} = write(c, "update", %{id: a.id, text: "Failover, done"})
      assert push() == [:ok]
      assert [{"PATCH", %{"text" => "Failover, done"}}] = FakeGrafana.calls()
      assert %{stats: %{"updated" => 0}} = poll(int)
    end

    test "edited on both sides: other fields merge, the same field keeps the later edit", c do
      int = install(c, %{"annotations" => "both"})
      a = note(c, "one")
      push()
      [%{"id" => gid}] = FakeGrafana.rows()

      # Ket changed the text (not pushed yet), Grafana the text earlier and the end
      {:ok, _} = write(c, "update", %{id: a.id, text: "Ket's"})

      FakeGrafana.edit(gid, %{
        "text" => "Grafana's, older",
        "timeEnd" => ms(ago(0)),
        "updated" => ms(ago(1))
      })

      assert %{stats: %{"updated" => 1}} = poll(int)
      assert %{text: "Ket's", ends_at: %DateTime{}} = row(a.id)
      assert Enum.uniq(push()) == [:ok]
      assert [%{"text" => "Ket's"}] = FakeGrafana.rows()

      {:ok, _} = write(c, "update", %{id: a.id, text: "Ket's again"})
      FakeGrafana.edit(gid, %{"text" => "Grafana's, newer", "updated" => FakeGrafana.now()})
      poll(int)
      assert row(a.id).text == "Grafana's, newer"
    end

    test "deletes follow the owner", c do
      int = install(c, %{"annotations" => "both"})
      ours = note(c, "ours")
      push()
      gid = FakeGrafana.add(%{"time" => ms(ago(2)), "text" => "theirs"})
      other = FakeGrafana.add(%{"time" => ms(ago(2)), "text" => "stays"})
      poll(int)
      [theirs] = Repo.all(from a in Annotation, where: a.text == "theirs")

      # Grafana's: refused in Ket while the integration exists, hidden here leaves Grafana's alone
      assert {:error, %{code: :conflict, message: m}} = write(c, "delete", %{id: theirs.id})
      assert m =~ "delete it in Grafana"
      {:ok, _} = write(c, "hide", %{id: theirs.id})
      push()
      assert Enum.any?(FakeGrafana.rows(), &(&1["id"] == gid))
      poll(int)
      assert row(theirs.id).hidden_at

      # deleted in Grafana: its own is deleted, Ket's is hidden and says so
      for r <- FakeGrafana.rows(), r["id"] != other, do: FakeGrafana.remove(r["id"])
      assert %{stats: %{"deleted" => 1, "hidden" => 1}} = poll(int)
      assert row(theirs.id) == nil
      assert %{hidden_by: "grafana"} = row(ours.id)
      assert {:ok, %{hidden: true, grafana: [%{deleted: true}]}} = write(c, "get", %{id: ours.id})
      assert push() == []
      poll(int)

      # shown again: created again
      {:ok, _} = write(c, "unhide", %{id: ours.id})
      push()
      assert [%{"text" => "stays"}, %{"text" => "ours"}] = FakeGrafana.rows()
      assert {:ok, %{grafana: [%{deleted: false}]}} = write(c, "get", %{id: ours.id})
    end

    test "several gone and nothing left to read: held back with the permission to check, until a member syncs",
         c do
      int = install(c, %{"annotations" => "both"})
      ours = note(c, "ours")
      push()
      FakeGrafana.add(%{"time" => ms(ago(2)), "text" => "theirs"})
      poll(int)
      theirs = Repo.one(from a in Annotation, where: a.source == "grafana")

      for r <- FakeGrafana.rows(), do: FakeGrafana.remove(r["id"])
      # another dashboard's annotation proves nothing about these
      FakeGrafana.add(%{
        "time" => ms(ago(2)),
        "text" => "z",
        "tags" => ["ket:id:ann_x"],
        "dashboardUID" => "other"
      })

      assert %{status: :error, error: e} = poll(int)
      assert e =~ "annotations:read"
      assert e =~ "Sync now"
      assert row(theirs.id)
      refute row(ours.id).hidden_at

      assert %{status: :ok, stats: %{"deleted" => 1, "hidden" => 1}} = sync_now(c, int)
      assert row(theirs.id) == nil
      assert %{hidden_by: "grafana"} = row(ours.id)
    end

    test "a claim left by a job that died does not stop the pull", c do
      int = install(c, %{"annotations" => "both"})
      a = note(c, "one")
      push()
      [%{"id" => gid}] = FakeGrafana.rows()
      now = System.system_time(:millisecond)

      claim = fn at ->
        {:ok, _} =
          Ket.Annotations.sync(a.id, int, fn _a, st -> {:ok, Map.put(st, "claim", at), %{}} end)
      end

      FakeGrafana.edit(gid, %{"text" => "two", "updated" => FakeGrafana.now()})
      claim.(now)
      poll(int)
      assert row(a.id).text == "one"
      claim.(now - 120_000)
      assert %{stats: %{"updated" => 1}} = poll(int)
      assert row(a.id).text == "two"
    end

    test "a proxy's 404 or a changed filter is not a deletion; the tag filter selects", c do
      int = install(c, %{"annotations" => "both", "annotation_tags" => ["db"]})
      gid = FakeGrafana.add(%{"time" => ms(ago(2)), "text" => "db", "tags" => ["db"]})
      FakeGrafana.add(%{"time" => ms(ago(2)), "text" => "web", "tags" => ["web"]})
      ours = note(c, "ours")
      push()
      assert %{stats: %{"created" => 1}} = poll(int)

      {:ok, _} =
        run(c, "integrations.update", prj(c, %{id: int, config: %{"dashboard_uid" => "new"}}))

      assert %{stats: %{"deleted" => 0, "hidden" => 0}} = poll(int)
      refute row(ours.id).hidden_at

      {:ok, _} =
        run(c, "integrations.update", prj(c, %{id: int, config: %{"dashboard_uid" => nil}}))

      # no longer selected: the import goes, Grafana's stays
      FakeGrafana.edit(gid, %{"tags" => ["other"], "updated" => FakeGrafana.now()})
      assert %{stats: %{"deleted" => 1}} = poll(int)
      assert length(FakeGrafana.rows()) == 3
    end
  end

  describe "runs" do
    test "the poll is due every poll_interval_s, only when pulling; the tick comes back within the minute",
         c do
      int = install(c, %{})
      now = System.system_time(:millisecond)
      assert Integrations.start_due_pulls(now) == 0

      {:ok, _} =
        run(
          c,
          "integrations.update",
          prj(c, %{id: int, config: %{"annotations" => "pull", "poll_interval_s" => 15}})
        )

      assert Integrations.fast_pulls?()
      assert {:snooze, 15} = Oban.Testing.perform_job(Pull, %{}, repo: Repo.impl())
      [job] = Oban.Testing.all_enqueued(repo: Repo.impl(), worker: Run)
      :ok = Oban.Testing.perform_job(Run, job.args, repo: Repo.impl())
      at = Repo.get!(Integration, int).cursor["pulled_at"]
      assert Integrations.start_due_pulls(at + 5_000) == 0
      assert Integrations.start_due_pulls(at + 15_000) == 1
      # pull only: Ket's own stay here
      note(c, "x")
      assert push() == [:ok]
      assert FakeGrafana.rows() == []
    end

    test "a backfill pulls the asked range and pushes what Grafana lacks", c do
      old = note(c, "before the install", %{starts_at: ago(24 * 100)})
      FakeGrafana.add(%{"time" => ms(ago(24 * 90)), "text" => "old"})
      int = install(c, %{"annotations" => "both"})
      assert %{stats: %{"read" => 0}} = poll(int)

      run =
        sync(prj(c, %{}), int, :backfill, %{"from" => iso(ago(24 * 200)), "to" => nil})

      assert %{status: :ok, stats: %{"created" => 1, "queued" => 1}} = run
      assert push() == [:ok]
      assert Enum.any?(FakeGrafana.rows(), &("ket:id:#{old.id}" in &1["tags"]))
    end

    test "pulling needs a project and Grafana's API", c do
      create = fn scope, config, creds ->
        run(
          c,
          "integrations.create",
          Map.merge(scope, %{kind: "grafana", name: "g2", config: config, credentials: creds})
        )
      end

      assert {:error, %{message: m}} =
               create.(
                 %{org_id: c.org},
                 %{"annotations" => "pull", "url" => c.base},
                 %{"token" => "glsa_good"}
               )

      assert m =~ "organization integration cannot pull"

      assert {:error, %{message: m}} = create.(prj(c, %{}), %{"annotations" => "both"}, %{})
      assert m =~ "set the Grafana URL and a service account token"
    end

    test "an environment install imports into its environment and takes every-environment notes",
         c do
      int = install(c, %{"annotations" => "both"}, %{env_id: c.env})
      FakeGrafana.add(%{"time" => ms(ago(2)), "text" => "theirs"})
      poll(int)
      assert [%{env_id: env}] = Repo.all(from a in Annotation, where: a.source == "grafana")
      assert env == c.env
      note(c, "everywhere", %{env_id: nil})
      push()
      assert [_, %{"text" => "everywhere"}] = FakeGrafana.rows()
    end
  end

  test "a full answer is split until it fits", c do
    install = %{
      id: Ket.ID.generate("int"),
      project_id: c.project,
      env_id: nil,
      provides: ["annotation_source"],
      config: %{"url" => c.base, "annotations" => "pull"},
      credentials: %{"token" => "glsa_good"}
    }

    for i <- 1..12, do: FakeGrafana.add(%{"time" => ms(ago(i)), "text" => "n#{i}"})
    assert {:ok, %{created: 12}} = AnnotationPull.pull(install, ago(24), ago(0), page: 5)
  end

  defp iso(t), do: DateTime.to_iso8601(t)
end
