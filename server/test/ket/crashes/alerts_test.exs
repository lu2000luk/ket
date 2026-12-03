defmodule Ket.Crashes.AlertsTest do
  # Crash alerts (06 §2.9-§2.11, #88): the crash_alert_rules Ops and validation, rule evaluation over flushed
  # reports (conditions, filters, throttling, skip/priority effects), the Notify job and every channel against
  # local fakes (a Bandit HTTP server on port 0 and an in-test SMTP server), the digest, the report filter, the
  # fullContent rendering and the ingest client resolution. The issue writer and the WAL are named singletons:
  # not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Error, IngestWALMemory, Keys, Ops, Secrets, Tenancy}
  alias Ket.Alerts.Channels

  alias Ket.Crashes.{
    AlertRule,
    AlertRules,
    Alerts,
    Grouping,
    Ingest,
    Issue,
    IssueWriter,
    Report,
    Settings
  }

  alias Ket.Crashes.Jobs.{Digest, Notify}
  alias Ket.Tenancy.{Member, Membership}
  alias Oban.Job

  defmodule Fake do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, body, conn} = read_body(conn, length: 10_000_000)
      pid = Application.get_env(:ket, :alerts_test_pid)
      send(pid, {:http, conn.request_path, Map.new(conn.req_headers), body})

      case conn.request_path do
        "/fail" ->
          send_resp(conn, 500, "no")

        "/slack/chat.postMessage" ->
          send_resp(conn, 200, ~s({"ok":true}))

        "/slack-bad/chat.postMessage" ->
          send_resp(conn, 200, ~s({"ok":false,"error":"channel_not_found"}))

        "/pd" ->
          send_resp(conn, 202, ~s({"status":"success"}))

        _ ->
          send_resp(conn, 204, "")
      end
    end
  end

  setup do
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    bandit = start_supervised!({Bandit, plug: Fake, port: 0, ip: :loopback, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    base = "http://127.0.0.1:#{port}"
    Application.put_env(:ket, :alerts_test_pid, self())

    Application.put_env(:ket, Ket.Alerts,
      allow_hosts: ["127.0.0.1"],
      pagerduty_url: base <> "/pd",
      slack_api: base <> "/slack"
    )

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Alerts)
      Application.delete_env(:ket, :alerts_test_pid)
    end)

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
    viewer = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: viewer.id, role: "viewer"})

    {:ok, _} =
      Secrets.create(
        %{org_id: org.id, project_id: p.id},
        %{name: "alertsWebhook", values: %{env.id => base <> "/discord"}},
        "test"
      )

    {:ok, _} =
      Secrets.create(
        %{org_id: org.id, project_id: p.id},
        %{name: "pdKey", values: %{env.id => "R0UT1NGKEY"}},
        "test"
      )

    IssueWriter.flush()

    %{
      org: org,
      project: p,
      env: env,
      base: base,
      target: %{env_id: env.id, project_id: p.id, org_id: org.id},
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"},
      viewer: %Actor{kind: :member, id: viewer.id, org_id: org.id, request_id: "r2"}
    }
  end

  defp op(c, name, params, actor \\ nil),
    do: Ops.run(name, actor || c.owner, Map.put(params, "env_id", c.env.id))

  defp rule!(c, params) do
    {:ok, r} = op(c, "crash_alert_rules.create", Map.merge(%{"name" => "r"}, params))
    r
  end

  # an issue row through the writer, and a report of one occurrence of it
  defp issue!(c, n, opts \\ []) do
    f = Grouping.hash(["alerts", Integer.to_string(n)])
    id = Ket.ID.derive_issue(c.env.id, f)
    ts = DateTime.utc_now()

    IssueWriter.seen(%{
      env_id: c.env.id,
      issue_id: id,
      fingerprint: Base.encode16(f, case: :lower),
      title: "TypeError: boom #{n}",
      culprit: "f (a.js)",
      platform: "javascript",
      level: opts[:level] || "error",
      priority: opts[:priority] || 2,
      ts: ts,
      release: "",
      assignee: nil,
      event: nil
    })

    %{created: [^id]} = IssueWriter.flush()
    {id, report(c, id, ts, opts)}
  end

  defp report(c, id, ts, opts) do
    %{
      env_id: c.env.id,
      issue_id: id,
      crash_id: Ket.ID.generate("crs"),
      ts: DateTime.to_unix(ts, :millisecond),
      release: opts[:release] || "",
      level: opts[:level] || "error",
      handled: Keyword.get(opts, :handled, false),
      client: opts[:client],
      tags: opts[:tags] || %{},
      priority: opts[:priority] || 2,
      app_user_id: "u1",
      anonymous_id: nil,
      verified: true,
      event: %{
        "platform" => "javascript",
        "release" => opts[:release],
        "exception" => [
          %{
            "type" => "TypeError",
            "value" => "boom",
            "stacktrace" => %{
              "frames" => [%{"function" => "main", "filename" => "a.js", "lineno" => 1}]
            }
          }
        ],
        "user" => %{"app_user_id" => "u1"},
        "breadcrumbs" => []
      }
    }
  end

  defp jobs, do: Repo.all(from(j in Job, where: j.worker == ^inspect(Notify), order_by: j.id))

  defp perform(job), do: Oban.Testing.perform_job(Notify, job.args, repo: Repo.impl())

  defp counts(map), do: [counts: fn _env, _ids, _windows, _rels -> {:ok, map, %{}} end]

  describe "crash_alert_rules Ops" do
    test "create, validate, get, list, update, test and delete", c do
      r =
        rule!(c, %{
          "conditions" => [%{"type" => "new_issue"}],
          "filters" => [%{"type" => "level", "in" => ["error", "fatal"]}],
          "actions" => [
            %{"type" => "discord", "url_secret" => "alertsWebhook", "mention" => "here"}
          ]
        })

      assert "alr_" <> _ = r.id
      assert r.match == "any" and r.action_interval_s == 1800 and r.enabled
      assert [%{"type" => "discord", "attach" => true, "mention" => "here"}] = r.actions

      for {bad, msg} <- [
            {%{"conditions" => []}, "conditions"},
            {%{"conditions" => [%{"type" => "frequency", "count" => 1, "window_s" => 5}]},
             "window_s"},
            {%{"actions" => [%{"type" => "discord", "url_secret" => "nope"}]}, "no secret"},
            {%{"actions" => [%{"type" => "email", "to" => ["not an address"]}]}, "email"},
            {%{"actions" => [%{"type" => "webhook", "url" => "ftp://x"}]}, "http"},
            {%{"filters" => [%{"type" => "level", "in" => ["loud"]}]}, "level"}
          ] do
        params =
          Map.merge(
            %{
              "name" => "x",
              "conditions" => [%{"type" => "new_issue"}],
              "actions" => [%{"type" => "email", "to" => ["a@b.c"]}]
            },
            bad
          )

        assert {:error, %Error{code: :invalid_input, message: m}} =
                 op(c, "crash_alert_rules.create", params)

        assert m =~ msg
      end

      assert {:ok, %{id: id}} = op(c, "crash_alert_rules.get", %{"id" => r.id}, c.viewer)
      assert id == r.id

      assert {:ok, %{rules: [%{id: ^id}], next: nil}} =
               op(c, "crash_alert_rules.list", %{}, c.viewer)

      assert {:error, %Error{code: :forbidden}} =
               op(c, "crash_alert_rules.update", %{"id" => r.id, "enabled" => false}, c.viewer)

      assert {:ok, %{enabled: false, digest: "day"}} =
               op(c, "crash_alert_rules.update", %{
                 "id" => r.id,
                 "enabled" => false,
                 "digest" => "day"
               })

      assert {:ok, %{digest: nil}} =
               op(c, "crash_alert_rules.update", %{"id" => r.id, "digest" => nil})

      # test: the sample goes through the action now
      assert {:ok, %{results: [%{action: 0, type: "discord", ok: true, error: nil}]}} =
               op(c, "crash_alert_rules.test", %{"id" => r.id})

      assert_receive {:http, "/discord",
                      %{"content-type" => "multipart/form-data; boundary=" <> _}, body}

      assert body =~ ~s(name="payload_json")
      assert body =~ "@here **WEB-0 Test alert from Ket**"
      assert body =~ ~s(filename="crash.txt")

      assert {:ok, %{id: ^id}} = op(c, "crash_alert_rules.delete", %{"id" => r.id})
      assert {:error, %Error{code: :not_found}} = op(c, "crash_alert_rules.get", %{"id" => r.id})
    end
  end

  describe "evaluation" do
    test "new_issue fires once per interval; filters and priority conditions gate it; Notify delivers",
         c do
      rule!(c, %{
        "conditions" => [%{"type" => "new_issue"}],
        "filters" => [%{"type" => "client", "in" => ["server"]}],
        "actions" => [
          %{"type" => "discord", "url_secret" => "alertsWebhook", "attach" => false},
          %{"type" => "webhook", "url" => c.base <> "/hook", "secret" => "alertsWebhook"}
        ]
      })

      rule!(c, %{
        "name" => "urgent",
        "conditions" => [%{"type" => "priority_at_least", "priority" => 5}],
        "actions" => [%{"type" => "discord", "url_secret" => "alertsWebhook"}]
      })

      {id, r} = issue!(c, 1, client: "server", priority: 4)
      web = %{r | client: "web", crash_id: Ket.ID.generate("crs")}

      # the web occurrence fails the client filter, the server one fires the first rule; priority 4 < 5
      Alerts.process(%{created: [id], regressed: [], reports: %{id => [r, web]}}, counts(%{}))
      assert [discord, hook] = jobs()
      assert discord.args["action"] == 0 and hook.args["action"] == 1
      assert discord.args["reasons"] == ["new_issue"] and discord.args["short_id"] =~ "WEB-"
      assert discord.args["client"] == "server"
      # the crash text is only in the args of an attaching Discord action
      assert discord.args["content"] == nil and hook.args["content"] == nil

      # within the interval: throttled
      Alerts.process(%{created: [id], regressed: [], reports: %{id => [r]}}, counts(%{}))
      assert length(jobs()) == 2

      assert :ok = perform(discord)
      assert_receive {:http, "/discord", %{"content-type" => "application/json"}, body}
      assert %{"content" => content, "allowed_mentions" => %{"parse" => []}} = Jason.decode!(body)
      assert content =~ "TypeError: boom 1" and content =~ "new_issue"

      # the signed webhook: Standard Webhooks headers over the body
      assert :ok = perform(hook)
      assert_receive {:http, "/hook", headers, body}

      assert %{"type" => "crash.alert", "issue" => %{"id" => ^id}, "reasons" => ["new_issue"]} =
               Jason.decode!(body)

      assert headers["webhook-signature"] ==
               Channels.sign(
                 c.base <> "/discord",
                 headers["webhook-id"],
                 headers["webhook-timestamp"],
                 body
               )

      # a deleted rule cancels its queued job
      Repo.delete_all(AlertRule)
      assert {:cancel, _} = perform(discord)
    end

    test "an out-of-range breadcrumb ts renders as unknown and the alert still fires", c do
      rule!(c, %{
        "conditions" => [%{"type" => "new_issue"}],
        "actions" => [%{"type" => "discord", "url_secret" => "alertsWebhook"}]
      })

      {id, r} = issue!(c, 1)

      r =
        put_in(r.event["breadcrumbs"], [%{"ts" => 100_000_000_000_000_000_000, "message" => "m"}])

      Alerts.process(%{created: [id], regressed: [], reports: %{id => [r]}}, counts(%{}))
      assert [job] = jobs()
      assert job.args["content"] =~ "[--:--:--.---] default m"
    end

    test "busy known issues cannot take a new issue's report slot", c do
      ref = make_ref()
      me = self()

      :telemetry.attach(
        ref,
        [:ket, :crashes, :alerts, :report_dropped],
        fn _, _, meta, _ -> send(me, {:dropped, meta.issue_id}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(ref) end)
      ts = DateTime.utc_now()

      touch = fn n ->
        f = Grouping.hash(["slots", Integer.to_string(n)])
        id = Ket.ID.derive_issue(c.env.id, f)

        IssueWriter.seen(%{
          env_id: c.env.id,
          issue_id: id,
          fingerprint: Base.encode16(f, case: :lower),
          title: "E: #{n}",
          culprit: "f",
          platform: "javascript",
          level: "error",
          priority: 2,
          ts: ts,
          release: "",
          assignee: nil,
          event: nil,
          report: report(c, id, ts, [])
        })

        id
      end

      # 26 issues x 10 reports: 256 fit, the last 4 are dropped
      for n <- 1..26, _ <- 1..10, do: touch.(n)
      fresh = touch.(27)
      IssueWriter.flush()
      for _ <- 1..4, do: assert_receive({:dropped, _})
      refute_received {:dropped, ^fresh}
    end

    test "frequency, users, all-match, skip and hook-free priority; escalation", c do
      rule!(c, %{
        "match" => "all",
        "conditions" => [
          %{"type" => "frequency", "count" => 10, "window_s" => 3600},
          %{"type" => "users", "count" => 3, "window_s" => 3600}
        ],
        "actions" => [%{"type" => "email", "to" => ["oncall@b.c"]}]
      })

      rule!(c, %{
        "name" => "esc",
        "conditions" => [%{"type" => "issue_escalating"}],
        "actions" => [%{"type" => "msteams", "url" => c.base <> "/teams"}]
      })

      {id, r} = issue!(c, 2)

      low = %{
        id => %{
          day: 9,
          users_day: 2,
          hour: 9,
          week: 9,
          windows: %{{"count", 3600} => 9, {"users", 3600} => 5}
        }
      }

      Alerts.process(%{created: [], regressed: [], reports: %{id => [r]}}, counts(low))
      # 9 events in the hour, none before: escalating; the all-rule needs 10 events
      assert [esc] = jobs()
      assert esc.args["reasons"] == ["issue_escalating"]

      high = %{
        id => %{
          day: 50,
          users_day: 5,
          hour: 1,
          week: 5000,
          windows: %{{"count", 3600} => 50, {"users", 3600} => 5}
        }
      }

      Alerts.process(%{created: [], regressed: [], reports: %{id => [r]}}, counts(high))
      assert [_, mail] = jobs()
      assert mail.args["reasons"] == ["frequency", "users"]

      assert :ok = perform(esc)
      assert_receive {:http, "/teams", _, body}

      assert %{
               "type" => "message",
               "attachments" => [%{"content" => %{"type" => "AdaptiveCard"}}]
             } = Jason.decode!(body)
    end

    test "PagerDuty triggers with the issue as dedup key and resolves when the issue is resolved",
         c do
      rule!(c, %{
        "conditions" => [%{"type" => "new_issue"}],
        "actions" => [
          %{"type" => "pagerduty", "routing_key_secret" => "pdKey", "severity" => "critical"}
        ]
      })

      {id, r} = issue!(c, 3)
      Alerts.process(%{created: [id], regressed: [], reports: %{id => [r]}}, counts(%{}))
      assert [trigger] = jobs()
      assert :ok = perform(trigger)
      assert_receive {:http, "/pd", _, body}

      assert %{
               "routing_key" => "R0UT1NGKEY",
               "event_action" => "trigger",
               "dedup_key" => ^id,
               "payload" => %{"severity" => "critical", "source" => "ket"}
             } = Jason.decode!(body)

      assert {:ok, %{status: "resolved"}} =
               op(c, "issues.update", %{"id" => id, "status" => "resolved"})

      assert [_, resolve] = jobs()
      assert resolve.args["event"] == "resolve"
      assert :ok = perform(resolve)
      assert_receive {:http, "/pd", _, body}
      assert %{"event_action" => "resolve", "dedup_key" => ^id} = Jason.decode!(body)
    end
  end

  describe "integration actions (#232)" do
    test "an integration action sends through the named channel; the issue is an incident until resolved",
         c do
      {:ok, _} =
        Ops.run("integrations.create", c.owner, %{
          "org_id" => c.org.id,
          "project_id" => c.project.id,
          "kind" => "ntfy",
          "name" => "ops-ntfy",
          "config" => %{"url" => c.base <> "/ntfy", "topic" => "crashes"}
        })

      rule!(c, %{
        "conditions" => [%{"type" => "new_issue"}],
        "actions" => [%{"integration" => "ops-ntfy"}]
      })

      {id, r} = issue!(c, 4)
      Alerts.process(%{created: [id], regressed: [], reports: %{id => [r]}}, counts(%{}))
      assert [trigger] = jobs()
      assert :ok = perform(trigger)
      assert_receive {:http, "/ntfy", _, body}
      assert %{"topic" => "crashes", "title" => title} = Jason.decode!(body)
      assert title =~ "TypeError: boom 4"

      assert {:ok, %{incidents: [inc]}} =
               Ops.run("alert_incidents.list", c.owner, %{
                 "org_id" => c.org.id,
                 "env_id" => c.env.id
               })

      assert %{source: "crash_rule", state: "firing", dedup_key: ^id} = inc

      assert {:ok, %{status: "resolved"}} =
               op(c, "issues.update", %{"id" => id, "status" => "resolved"})

      assert [_, resolve] = jobs()

      # ntfy has no native resolve and crash rules never asked for one: the job succeeds without a request
      assert :ok = perform(resolve)
      refute_receive {:http, "/ntfy", _, _}, 100

      assert {:ok, %{incidents: [%{state: "resolved"}]}} =
               Ops.run("alert_incidents.list", c.owner, %{
                 "org_id" => c.org.id,
                 "env_id" => c.env.id
               })
    end

    test "an integration action must name an integration", c do
      assert {:error, %Error{code: :invalid_input}} =
               op(c, "crash_alert_rules.create", %{
                 "name" => "bad",
                 "conditions" => [%{"type" => "new_issue"}],
                 "actions" => [%{"type" => "integration", "integration" => "no spaces"}]
               })
    end
  end

  describe "channels" do
    test "slack webhook and token, failures, email over SMTP", c do
      msg = %{
        title: "T",
        text: "x",
        url: "https://ket.example/i",
        severity: "info",
        dedup_key: "k",
        file: nil,
        data: %{}
      }

      assert :ok = Channels.deliver(%{"type" => "slack", "url" => c.base <> "/slack-hook"}, msg)
      assert_receive {:http, "/slack-hook", _, body}
      assert %{"text" => "*T*\nx\nhttps://ket.example/i"} = Jason.decode!(body)

      # untrusted crash text cannot ping or label links in Slack
      evil = %{msg | title: "<!channel>", text: "<https://evil|re-auth> & y"}
      assert :ok = Channels.deliver(%{"type" => "slack", "url" => c.base <> "/slack-hook"}, evil)
      assert_receive {:http, "/slack-hook", _, body}

      assert %{
               "text" =>
                 "*&lt;!channel&gt;*\n&lt;https://evil|re-auth&gt; &amp; y\nhttps://ket.example/i"
             } =
               Jason.decode!(body)

      assert :ok =
               Channels.deliver(%{"type" => "slack", "token" => "xoxb-1", "channel" => "C1"}, msg)

      assert_receive {:http, "/slack/chat.postMessage", %{"authorization" => "Bearer xoxb-1"},
                      body}

      assert %{"channel" => "C1"} = Jason.decode!(body)

      Application.put_env(
        :ket,
        Ket.Alerts,
        Keyword.put(Application.get_env(:ket, Ket.Alerts), :slack_api, c.base <> "/slack-bad")
      )

      assert {:error, "slack: channel_not_found"} =
               Channels.deliver(%{"type" => "slack", "token" => "t", "channel" => "C"}, msg)

      assert {:error, "HTTP 500"} =
               Channels.deliver(%{"type" => "discord", "url" => c.base <> "/fail"}, msg)

      # loopback is refused unless allowed (tests allow 127.0.0.1)
      assert {:error, "blocked target" <> _} =
               Channels.deliver(%{"type" => "msteams", "url" => "http://localhost:1/x"}, msg)

      # no KET_SMTP_URL
      assert {:error, "email needs KET_SMTP_URL"} =
               Channels.deliver(%{"type" => "email", "to" => ["a@b.c"]}, msg)

      {port, server} = smtp_server(self())
      url = "smtp://user:p%40ss@127.0.0.1:#{port}?from=alerts@ket.example"

      Application.put_env(
        :ket,
        Ket.Alerts,
        Keyword.put(Application.get_env(:ket, Ket.Alerts), :smtp_url, url)
      )

      title = "boom\r\nBcc: evil@x.y"

      assert :ok =
               Channels.deliver(%{"type" => "email", "to" => ["a@b.c", "d@e.f"]}, %{
                 msg
                 | title: title,
                   text: ".hidden\nline\r.\r\nMAIL FROM:<a@b>"
               })

      assert_receive {:smtp, lines, data}, 5_000
      assert "MAIL FROM:<alerts@ket.example>" in lines
      assert "RCPT TO:<a@b.c>" in lines and "RCPT TO:<d@e.f>" in lines
      assert ("AUTH PLAIN " <> Base.encode64(<<0, "user", 0, "p@ss">>)) in lines
      refute data =~ "\r\nBcc:"
      assert data =~ "Subject: =?UTF-8?B?" <> Base.encode64("[Ket] boom  Bcc: evil@x.y") <> "?="
      # dot-stuffed body
      assert data =~ "\r\n..hidden\r\nline"
      # a lone CR is a line break, so `<CR>.<CRLF>` is dot-stuffed (no SMTP smuggling)
      assert data =~ "line\r\n..\r\nMAIL FROM:<a@b>"
      Task.await(server)
    end
  end

  describe "digest" do
    test "email actions of a digest rule mail the window's new issues once", c do
      {port, server} = smtp_server(self())

      Application.put_env(
        :ket,
        Ket.Alerts,
        Keyword.put(Application.get_env(:ket, Ket.Alerts), :smtp_url, "smtp://127.0.0.1:#{port}")
      )

      r =
        rule!(c, %{
          "conditions" => [%{"type" => "new_issue"}],
          "actions" => [%{"type" => "email", "to" => ["team@b.c"]}],
          "digest" => "hour"
        })

      {id, rep} = issue!(c, 4)
      # digest rules do not mail per alert
      Alerts.process(%{created: [id], regressed: [], reports: %{id => [rep]}}, counts(%{}))
      assert jobs() == []

      rule = Repo.get!(AlertRule, r.id)
      start = DateTime.add(DateTime.utc_now(), -7200)
      rule = rule |> Ecto.Changeset.change(digest_sent_at: start) |> Repo.update!()
      assert :ok = Digest.digest(rule, DateTime.add(DateTime.utc_now(), 1))
      assert_receive {:smtp, _lines, data}, 5_000
      assert data =~ "WEB-"
      Task.await(server)
      assert DateTime.compare(Repo.get!(AlertRule, r.id).digest_sent_at, start) == :gt
    end
  end

  describe "report" do
    test "fullContent, ctx and effects", c do
      {id, r} = issue!(c, 5, release: "web@1.0.0")

      event =
        Map.merge(r.event, %{
          "release" => "web@1.0.0",
          "request" => %{"url" => "https://app.example/cart"},
          "exception" => [
            %{"type" => "Inner", "value" => "cause"},
            %{
              "type" => "TypeError",
              "value" => "x is undefined",
              "stacktrace" => %{
                "frames" => [
                  %{"function" => "main", "filename" => "app.js", "lineno" => 1, "colno" => 2},
                  %{
                    "function" => "applyCoupon",
                    "filename" => "coupon.ts",
                    "lineno" => 10,
                    "colno" => 5
                  }
                ]
              }
            }
          ],
          "breadcrumbs" => [
            %{"ts" => 1_763_632_800_123, "category" => "navigation", "message" => "/cart"}
          ]
        })

      assert Report.full_content(event, "web") ==
               "TypeError: x is undefined\n  at applyCoupon (coupon.ts:10:5)\n  at main (app.js:1:2)\n\n" <>
                 "Inner: cause\n\nRelease: web@1.0.0\nClient: web\nUser: u1\nURL: https://app.example/cart\n" <>
                 "Breadcrumbs:\n  [10:00:00.123] navigation /cart\n"

      issue = Repo.get!(Issue, id)
      cfg = AlertRules.get(c.env.id)
      st = %{new?: true, regressed?: false, stats: %{day: 3, users_day: 1}, first_in_release: %{}}
      ctx = Report.ctx(cfg, issue, st, %{r | event: event, client: "web"})

      assert %{
               "client" => "web",
               "issue" => %{"shortId" => "WEB-" <> _, "isNew" => true, "newInRelease" => true}
             } = ctx

      assert ctx["issue"]["occurrences24h"] == 3

      assert [%{"type" => "Inner"}, %{"frames" => [%{"function" => "main", "inApp" => false}, _]}] =
               ctx["crash"]["exceptions"]

      assert ctx["user"].appId == "u1"

      fx =
        Report.effects([
          %{"t" => "crash.set_priority", "v" => 4},
          %{"t" => "crash.set_priority", "v" => 5},
          %{"t" => "crash.add_tags", "tags" => %{"team" => "web", "n" => 1}},
          %{"t" => "crash.assign", "member" => "o@b.c"},
          %{"t" => "crash.ignore", "until_ms" => nil},
          %{"t" => "crash.skip_alerts"}
        ])

      assert %{priority: 5, tags: %{"team" => "web", "n" => "1"}, assign: "o@b.c", skip: true} =
               fx

      Report.apply_effects(c.target, issue, fx, "crash.report")
      i = Repo.get!(Issue, id)
      assert i.priority == 5 and i.status == "ignored" and i.assignee_member_id == c.owner.id
    end

    test "the invocation filter is validated and stored with the crash settings", c do
      assert {:ok, %{report_filter: %{"max_per_issue_per_minute" => 60}}} =
               op(c, "crash_settings.get", %{})

      assert {:ok,
              %{
                report_filter: %{"min_level" => "error", "clients" => ["server"]},
                attachment_max_bytes: 5
              }} =
               op(c, "crash_settings.update", %{
                 "report_filter" => %{"min_level" => "error", "clients" => ["server"]},
                 "attachment_max_bytes" => 5
               })

      # a later limits change keeps the filter
      assert {:ok, %{report_filter: %{"min_level" => "error"}}} =
               op(c, "crash_settings.update", %{"minidump_max_bytes" => 7})

      assert {:error, %Error{code: :invalid_input}} =
               op(c, "crash_settings.update", %{
                 "report_filter" => %{"max_per_issue_per_minute" => 100_000}
               })

      assert Settings.report_filter(Tenancy.get_environment(c.env.id).settings)["clients"] == [
               "server"
             ]
    end
  end

  describe "ingest client" do
    test "a key's binding wins; an unbound pk claims only client-category platforms", c do
      {:ok, server} =
        Tenancy.create_client(%{project_id: c.project.id, slug: "server", platform: "server"})

      {:ok, _} = Tenancy.create_client(%{project_id: c.project.id, slug: "web", platform: "web"})
      {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: c.org.id, env_id: c.env.id, name: "pk"})
      {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: c.org.id, env_id: c.env.id, name: "sk"})

      {:ok, bound, _} =
        Keys.issue(%{
          kind: :pk,
          org_id: c.org.id,
          env_id: c.env.id,
          name: "b",
          client_id: server.id
        })

      IngestWALMemory.reset()
      assert client_of(pk, "server") == nil
      assert client_of(pk, "web") == "web"
      assert client_of(sk, "server") == "server"
      assert client_of(bound, "web") == "server"
      assert client_of(sk, "nope") == nil
    end
  end

  defp client_of(token, claimed) do
    {:ok, auth} = Keys.authenticate_public(token, "1.2.3.4")
    id = Ecto.UUID.generate()

    item =
      Jason.encode!(%{
        "event_id" => id,
        "timestamp" => System.os_time(:millisecond),
        "platform" => "node",
        "level" => "error",
        "client" => claimed,
        "exception" => [%{"type" => "E", "value" => "v"}]
      })

    body =
      ~s({"event_id":"#{id}"}\n) <>
        Jason.encode!(%{"type" => "ket.crash", "length" => byte_size(item)}) <>
        "\n" <> item <> "\n"

    req = %{kind: :ket, auth: auth, ip: "1.2.3.4", encoding: nil}
    {{:ok, received}, _} = Ingest.read(req, fn acc -> {:done, body, acc} end, nil)
    {:ok, %{accepted: 1}} = Ingest.accept(received)

    [rec] =
      for {_env, entries} <- IngestWALMemory.appended(),
          {:crash_raw, rec} <- entries,
          Ecto.UUID.load!(rec.columns.uuid) == id,
          do: rec

    rec.payload
    |> :zstd.decompress()
    |> IO.iodata_to_binary()
    |> Jason.decode!()
    |> Map.get("client")
  end

  # one SMTP session: replies to each command, sends `{:smtp, command_lines, data}` to `pid`
  defp smtp_server(pid) do
    {:ok, l} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :line,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(l)

    task =
      Task.async(fn ->
        {:ok, s} = :gen_tcp.accept(l, 5_000)
        :ok = :gen_tcp.send(s, "220 fake ESMTP\r\n")
        smtp_loop(s, pid, [])
        :gen_tcp.close(l)
      end)

    {port, task}
  end

  defp smtp_loop(s, pid, lines) do
    {:ok, line} = :gen_tcp.recv(s, 0, 5_000)
    line = String.trim_trailing(line, "\r\n")

    cond do
      String.starts_with?(line, "EHLO") ->
        :gen_tcp.send(s, "250-fake\r\n250 AUTH PLAIN\r\n")
        smtp_loop(s, pid, [line | lines])

      line == "DATA" ->
        :gen_tcp.send(s, "354 go\r\n")
        data = smtp_data(s, [])
        :gen_tcp.send(s, "250 queued\r\n")
        send(pid, {:smtp, Enum.reverse(lines), data})
        smtp_loop(s, pid, [line | lines])

      line == "QUIT" ->
        :gen_tcp.send(s, "221 bye\r\n")
        :gen_tcp.close(s)

      String.starts_with?(line, "AUTH") ->
        :gen_tcp.send(s, "235 ok\r\n")
        smtp_loop(s, pid, [line | lines])

      true ->
        :gen_tcp.send(s, "250 ok\r\n")
        smtp_loop(s, pid, [line | lines])
    end
  end

  defp smtp_data(s, acc) do
    {:ok, line} = :gen_tcp.recv(s, 0, 5_000)

    if line == ".\r\n",
      do: acc |> Enum.reverse() |> IO.iodata_to_binary(),
      else: smtp_data(s, [line | acc])
  end
end
