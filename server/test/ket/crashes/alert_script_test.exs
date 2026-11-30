defmodule Ket.Crashes.AlertScriptTest do
  # The crash alert "Run a script" action (12 §4.3 script_job): Op validation, a fired rule's Notify job running the
  # deployed script's jobs.run:<job> handler with the alert as the job args, and a missing handler showing as a
  # failed delivery in crash_alert_rules.deliveries. The hook registry and Oban are singletons: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.Crashes.{Alerts, Grouping, IssueWriter}
  alias Ket.Crashes.Jobs.Notify
  alias Ket.Scripts.Bridge.Registry, as: BridgeRegistry
  alias Ket.Scripts.{Dispatch, ElixirHooks}
  alias Ket.Tenancy.{Member, Membership}
  alias Oban.Job

  @hooks """
  defmodule Hooks do
    use Ket.Hooks

    @impl true
    def hooks, do: [{"jobs.run:crash-alert", []}]

    @impl true
    def handle("jobs.run:crash-alert", ctx, _api) do
      send(:ket_alert_script_test, {:job, ctx})
      {:ok, nil, []}
    end
  end
  """

  setup do
    Process.register(self(), :ket_alert_script_test)
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    if :ets.whereis(:ket_bridge_calls) == :undefined, do: start_supervised!(BridgeRegistry)
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 4})

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "web", name: "Web"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: p.id,
        slug: "prod",
        name: "P",
        kind: :custom,
        settings: %{"consent" => %{"enforcement" => "trust_sdk"}}
      })

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})

    {:ok, v} =
      ElixirHooks.create(
        %{org_id: org.id, project_id: p.id},
        %{slug: "crash-alert", files: %{"hooks.ex" => @hooks}},
        "mem_t"
      )

    {:ok, _} = ElixirHooks.load(p.id, v.id)

    {:ok, hooks} =
      ElixirHooks.handlers(v.id, %{deployment_id: "dpl_alertscript"}, script: "crash-alert")

    :ok = Dispatch.install(env.id, %{version: 1, project_id: p.id, org_id: org.id, hooks: hooks})
    IssueWriter.flush()

    %{
      env: env,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"}
    }
  end

  defp op(c, name, params), do: Ops.run(name, c.owner, Map.put(params, "env_id", c.env.id))

  defp rule!(c, actions) do
    {:ok, r} =
      op(c, "crash_alert_rules.create", %{
        "name" => "to a script",
        "conditions" => [%{"type" => "new_issue"}],
        "actions" => actions
      })

    r
  end

  defp jobs, do: Repo.all(from(j in Job, where: j.worker == ^inspect(Notify), order_by: j.id))

  test "the script action is validated and normalized", c do
    r =
      rule!(c, [
        %{"type" => "script", "script" => "crash-alert", "job" => "crash-alert", "x" => 1}
      ])

    assert [%{"type" => "script", "script" => "crash-alert", "job" => "crash-alert"} = a] =
             r.actions

    refute Map.has_key?(a, "x")

    for {bad, msg} <- [
          {%{"type" => "script", "job" => "crash-alert"}, "script must be a script slug"},
          {%{"type" => "script", "script" => "Not A Slug", "job" => "j"}, "script slug"},
          {%{"type" => "script", "script" => "crash-alert"}, "jobs.run:<job>"},
          {%{"type" => "script", "script" => "crash-alert", "job" => "has space"},
           "jobs.run:<job>"}
        ] do
      assert {:error, %Error{code: :invalid_input, message: m}} =
               op(c, "crash_alert_rules.create", %{
                 "name" => "x",
                 "conditions" => [%{"type" => "new_issue"}],
                 "actions" => [bad]
               })

      assert m =~ msg
    end
  end

  test "a fired rule runs the script's jobs.run handler with the alert; a missing handler fails the delivery",
       c do
    r =
      rule!(c, [
        %{"type" => "script", "script" => "crash-alert", "job" => "crash-alert"},
        %{"type" => "script", "script" => "crash-alert", "job" => "not-registered"}
      ])

    {id, report} = issue!(c)

    Alerts.process(%{created: [id], regressed: [], reports: %{id => [report]}},
      counts: fn _env, _ids, _windows, _rels -> {:ok, %{}, %{}} end
    )

    assert [ok, missing] = jobs()
    assert %{success: 1, failure: 1} = Oban.drain_queue(queue: :webhooks)

    assert_received {:job, ctx}
    assert %{"job" => %{"name" => "crash-alert", "id" => trigger, "args" => args}} = ctx
    assert trigger == "alert:#{ok.id}"
    assert ctx["invocation"]["attempt"] == 1

    assert %{
             "type" => "crash.alert",
             "env_id" => env_id,
             "rule" => %{"id" => rule_id, "name" => "to a script"},
             "issue" => %{"id" => ^id, "title" => "TypeError: boom"},
             "crash" => %{"id" => crash_id},
             "reasons" => ["new_issue"]
           } = args

    assert env_id == c.env.id and rule_id == r.id and crash_id == report.crash_id
    refute_received {:job, _}

    assert {:ok, %{deliveries: [failed, sent], next: nil}} =
             op(c, "crash_alert_rules.deliveries", %{"id" => r.id})

    assert sent.id == Integer.to_string(ok.id) and sent.state == "sent" and sent.action == 0
    assert sent.error == nil and sent.short_id =~ "WEB-"
    assert failed.id == Integer.to_string(missing.id) and failed.state == "retrying"

    assert failed.error ==
             "script crash-alert has no live jobs.run:not-registered handler in this environment"

    # paged
    assert {:ok, %{deliveries: [^failed], next: next}} =
             op(c, "crash_alert_rules.deliveries", %{"id" => r.id, "limit" => 1})

    assert {:ok, %{deliveries: [^sent], next: nil}} =
             op(c, "crash_alert_rules.deliveries", %{"id" => r.id, "limit" => 1, "after" => next})
  end

  test "the test Op runs the script with a sample alert", c do
    r = rule!(c, [%{"type" => "script", "script" => "crash-alert", "job" => "crash-alert"}])

    assert {:ok, %{results: [%{action: 0, type: "script", ok: true, error: nil}]}} =
             op(c, "crash_alert_rules.test", %{"id" => r.id})

    assert_received {:job,
                     %{"job" => %{"args" => %{"issue" => %{"title" => "Test alert from Ket"}}}}}
  end

  # an issue row through the writer, and a report of one occurrence of it
  defp issue!(c) do
    f = Grouping.hash(["alert-script", "1"])
    id = Ket.ID.derive_issue(c.env.id, f)
    ts = DateTime.utc_now()

    IssueWriter.seen(%{
      env_id: c.env.id,
      issue_id: id,
      fingerprint: Base.encode16(f, case: :lower),
      title: "TypeError: boom",
      culprit: "f (a.js)",
      platform: "javascript",
      level: "error",
      priority: 2,
      ts: ts,
      release: "",
      assignee: nil,
      event: nil
    })

    %{created: [^id]} = IssueWriter.flush()

    {id,
     %{
       env_id: c.env.id,
       issue_id: id,
       crash_id: Ket.ID.generate("crs"),
       ts: DateTime.to_unix(ts, :millisecond),
       release: "",
       level: "error",
       handled: false,
       client: nil,
       tags: %{},
       priority: 2,
       app_user_id: "u1",
       anonymous_id: nil,
       verified: true,
       event: %{"platform" => "javascript", "exception" => [], "breadcrumbs" => []}
     }}
  end
end
