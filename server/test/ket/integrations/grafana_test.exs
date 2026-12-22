defmodule Ket.Integrations.GrafanaTest do
  # The `grafana` kind (12 §7.3, §7.4, roadmap #239): Grafana Alerting webhook fixtures, signed with and without
  # the timestamp header, pass the edge and become `grafana` incidents (resolved by the resolved fixture, forwarded
  # through the default routes when asked); deploys, flag changes, release deploys and incidents reach a fake
  # Grafana annotations API with the right tags. App env and Oban are node-global: not async.
  use Ket.RepoCase, async: false

  import Ecto.Query, only: [from: 2]
  import Plug.Conn
  import Plug.Test

  alias Ket.{AlertRules, Integrations, Ops}
  alias Ket.AlertRules.{Delivery, Incident}
  alias Ket.Crashes.Releases
  alias Ket.Ingest.RateLimit
  alias Ket.Integrations.{Annotations, Integration}
  alias Ket.Integrations.Jobs.{Annotate, Receive}
  alias Ket.Integrations.Kinds.Grafana
  alias Ket.Test.ConnectorsFixture
  alias Ket.Webhooks.Incoming
  alias KetWeb.PathDispatch

  @fixtures Path.expand("../../fixtures/grafana", __DIR__)

  defmodule FakeGrafana do
    @moduledoc false
    import Plug.Conn

    def init(o), do: o

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn)
      auth = conn |> get_req_header("authorization") |> List.first()

      send(
        :persistent_term.get({__MODULE__, :pid}),
        {:grafana, conn.method, conn.request_path, auth, body}
      )

      case auth do
        "Bearer glsa_good" ->
          conn |> put_resp_content_type("application/json") |> send_resp(200, "[]")

        _ ->
          send_resp(conn, 401, "")
      end
    end
  end

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    bandit =
      start_supervised!({Bandit, plug: FakeGrafana, port: 0, ip: :loopback, startup_log: false})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    :persistent_term.put({FakeGrafana, :pid}, self())
    Application.put_env(:ket, Grafana, allow_hosts: ["127.0.0.1"])
    Application.put_env(:ket, Ket.Alerts, allow_hosts: ["127.0.0.1"])
    :ets.delete_all_objects(RateLimit.table())

    on_exit(fn ->
      Application.delete_env(:ket, Grafana)
      Application.delete_env(:ket, Ket.Alerts)
      :persistent_term.erase({FakeGrafana, :pid})
    end)

    Map.put(c, :base, "http://127.0.0.1:#{port}")
  end

  defp run(c, op, input), do: Ops.run(op, c.admin, input)
  defp prj(c, extra \\ %{}), do: Map.merge(%{org_id: c.org, project_id: c.project}, extra)
  defp env(c, extra \\ %{}), do: Map.merge(prj(c), Map.put(extra, :env_id, c.env))
  defp fixture(name), do: @fixtures |> Path.join(name) |> File.read!()

  defp grafana(c, scope, name, config, creds \\ %{}),
    do:
      run(
        c,
        "integrations.create",
        Map.merge(scope, %{kind: "grafana", name: name, config: config, credentials: creds})
      )

  defp hmac(secret, data),
    do: Base.encode16(:crypto.mac(:hmac, :sha256, secret, data), case: :lower)

  defp post(url, body, headers) do
    [_, path] = String.split(url, "/i/v1/hooks/", parts: 2)

    headers
    |> Enum.reduce(conn(:post, "/i/v1/hooks/" <> path, body), fn {k, v}, conn ->
      put_req_header(conn, k, v)
    end)
    |> put_req_header("content-type", "application/json")
    |> PathDispatch.call(PathDispatch.init([]))
  end

  defp received do
    for job <- all_enqueued(worker: Receive) do
      assert :ok = perform_job(Receive, job.args)
      Repo.delete_all(from j in Oban.Job, where: j.id == ^job.id)
    end
  end

  defp annotations do
    for job <- all_enqueued(worker: Annotate) do
      result = perform_job(Annotate, job.args)
      Repo.delete_all(from j in Oban.Job, where: j.id == ^job.id)
      result
    end
  end

  defp perform_job(worker, args), do: Oban.Testing.perform_job(worker, args, repo: Repo.impl())
  defp all_enqueued(opts), do: Oban.Testing.all_enqueued([repo: Repo.impl()] ++ opts)

  defp grafana_incidents(org),
    do:
      Repo.all(
        from i in Incident, where: i.org_id == ^org and i.source == "grafana", order_by: i.title
      )

  describe "alerts in" do
    test "the fixtures, signed without a timestamp header, open and resolve incidents", c do
      assert {:ok, %{id: id, inbound: %{scheme: "grafana", url: url}, inbound_secret: secret}} =
               grafana(c, prj(c), "grafana", %{})

      firing = fixture("alert-firing.json")
      sig = [{"x-grafana-alerting-signature", hmac(secret, firing)}]
      assert post(url, firing, sig).status == 202
      assert post(url, firing <> " ", sig).status == 401
      received()

      assert [burn, latency] = grafana_incidents(c.org)
      assert {burn.state, burn.severity} == {:firing, "warning"}
      assert {latency.state, latency.severity} == {:firing, "critical"}
      assert latency.dedup_key == "grafana:#{id}:57c6d9296de2ad39"
      assert latency.project_id == c.project
      assert latency.summary == "p95 above 1 s for 5 minutes"

      assert %{
               "service" => "checkout",
               "annotation.description" => "checkout p95 is 1.42 s",
               "url.generator" =>
                 "https://grafana.example.com/alerting/grafana/ae1x9/view?orgId=1",
               "url.dashboard" => "https://grafana.example.com/d/checkout?orgId=1",
               "grafana" => "grafana"
             } = latency.labels

      refute Map.has_key?(burn.labels, "url.silence")

      # Grafana repeats a firing group: the open incident counts it
      assert post(url, firing, sig).status == 202
      received()
      assert [%{value: 2.0}, %{value: 2.0}] = grafana_incidents(c.org)

      resolved = fixture("alert-resolved.json")

      assert post(url, resolved, [{"x-grafana-alerting-signature", hmac(secret, resolved)}]).status ==
               202

      received()

      assert [%{state: :firing}, %{state: :resolved, resolved_at: %DateTime{}}] =
               grafana_incidents(c.org)
    end

    test "a timestamp header signs <ts>:<body>; the setting follows updates", c do
      assert {:ok, %{id: id, inbound: %{url: url}, inbound_secret: secret}} =
               grafana(c, env(c), "grafana-prod", %{
                 "timestamp_header" => "X-Grafana-Alerting-Timestamp"
               })

      assert %Incoming{timestamp_header: "x-grafana-alerting-timestamp"} =
               Repo.get!(Incoming, Repo.get!(Integration, id).whk_id)

      body = fixture("alert-firing.json")
      ts = Integer.to_string(System.os_time(:second))

      signed = [
        {"x-grafana-alerting-signature", hmac(secret, ts <> ":" <> body)},
        {"x-grafana-alerting-timestamp", ts}
      ]

      assert post(url, body, signed).status == 202
      # the body alone no longer verifies, nor a request without the timestamp
      assert post(url, body, [{"x-grafana-alerting-signature", hmac(secret, body)}]).status == 401
      received()
      assert [%{env_id: env_id}, _] = grafana_incidents(c.org)
      assert env_id == c.env

      assert {:ok, _} =
               run(
                 c,
                 "integrations.update",
                 env(c, %{id: id, config: %{"timestamp_header" => nil}})
               )

      assert %Incoming{timestamp_header: nil} =
               Repo.get!(Incoming, Repo.get!(Integration, id).whk_id)

      assert post(url, body, [{"x-grafana-alerting-signature", hmac(secret, body)}]).status == 202
    end

    test "forward: new and resolved incidents go through the default routes", c do
      {:ok, _} =
        run(
          c,
          "integrations.create",
          prj(c, %{kind: "webhook", name: "hook", config: %{"url" => c.base <> "/hook"}})
        )

      assert {:ok, _} =
               run(
                 c,
                 "alert_settings.update",
                 prj(c, %{default_routes: [%{integration: "hook"}]})
               )

      {:ok, %{inbound: %{url: url}, inbound_secret: secret}} =
        grafana(c, prj(c), "grafana", %{"forward" => true})

      firing = fixture("alert-firing.json")

      assert post(url, firing, [{"x-grafana-alerting-signature", hmac(secret, firing)}]).status ==
               202

      received()
      # a repeat of an open incident is not sent again
      assert post(url, firing, [{"x-grafana-alerting-signature", hmac(secret, firing)}]).status ==
               202

      received()

      resolved = fixture("alert-resolved.json")

      assert post(url, resolved, [{"x-grafana-alerting-signature", hmac(secret, resolved)}]).status ==
               202

      received()

      ds = Repo.all(from d in Delivery, where: d.org_id == ^c.org)
      assert ds |> Enum.map(& &1.transition) |> Enum.frequencies() == %{firing: 2, resolved: 1}
      assert Enum.all?(ds, &(&1.integration == "hook"))
    end

    test "the payload maps to incident fields" do
      install = %{id: "int_x", name: "g", org_id: "o", project_id: nil, env_id: nil}

      attrs =
        Grafana.incident_attrs(install, %{
          "status" => "firing",
          "labels" => %{"severity" => "page", "n" => 3},
          "annotations" => %{"description" => "d"}
        })

      assert attrs.severity == "critical"
      assert attrs.title == "Grafana alert"
      assert attrs.summary == "d"
      assert attrs.labels["n"] == "3"
      # no fingerprint: a stable hash of the labels
      assert "grafana:int_x:" <> key = attrs.dedup_key
      assert byte_size(key) == 16

      assert attrs.dedup_key ==
               Grafana.incident_attrs(install, %{"labels" => %{"n" => 3, "severity" => "page"}}).dedup_key
    end
  end

  describe "annotations out" do
    setup c do
      {:ok, sink} =
        grafana(
          c,
          prj(c),
          "grafana",
          %{"url" => c.base, "dashboard_uid" => "ket-ops", "tags" => ["prod-cluster"]},
          %{"token" => "glsa_good"}
        )

      # a second install that only wants incidents
      {:ok, _} =
        grafana(c, prj(c), "grafana-incidents", %{"url" => c.base, "events" => ["incidents"]}, %{
          "token" => "glsa_good"
        })

      %{sink: sink}
    end

    test "test and health reach the annotations API with the token", c do
      assert {:ok, %{ok: true}} = run(c, "integrations.test", prj(c, %{id: "grafana"}))
      assert_received {:grafana, "GET", "/api/annotations", "Bearer glsa_good", ""}

      assert {:ok, %{ok: false, error: "Grafana refused the token (HTTP 401)"}} =
               run(
                 c,
                 "integrations.test",
                 prj(c, %{id: "grafana", credentials: %{"token" => "glsa_bad"}})
               )

      assert {:error, "annotations need the Grafana URL and a service account token"} =
               Grafana.test(
                 %{config: %{}, credentials: %{}, provides: ["annotation_sink"]},
                 []
               )
    end

    test "deploys, flag changes and release deploys carry the env and kind tags", c do
      :ok =
        Integrations.annotate(%{env_id: c.env}, "deploys", %{
          text: "Deployed checkout v3",
          tags: ["script:checkout"]
        })

      :ok =
        Annotations.on_event(%{
          type: "flags.rules_changed",
          org_id: c.org,
          project_id: c.project,
          env_id: c.env,
          object: %{"key" => "new-checkout"}
        })

      # not an annotated type
      :ok =
        Annotations.on_event(%{
          type: "feedback.created",
          org_id: c.org,
          env_id: c.env,
          object: %{}
        })

      assert {:ok, _} = Releases.deploy(c.project, c.env, "web@1.4.0", %{})

      assert [:ok, :ok, :ok] = annotations()

      bodies =
        for _ <- 1..3 do
          assert_received {:grafana, "POST", "/api/annotations", "Bearer glsa_good", body}
          Jason.decode!(body)
        end

      by_kind = Map.new(bodies, fn b -> {Enum.at(b["tags"], 2), b} end)

      assert %{
               "text" => "Deployed checkout v3",
               "tags" => ["ket", "prod", "deploys", "script:checkout", "prod-cluster"],
               "dashboardUID" => "ket-ops",
               "time" => t
             } = by_kind["deploys"]

      assert is_integer(t)
      refute Map.has_key?(by_kind["deploys"], "timeEnd")

      assert %{
               "text" => "Flag rules changed: new-checkout",
               "tags" => ["ket", "prod", "flags", "flags.rules_changed" | _]
             } =
               by_kind["flags"]

      assert %{
               "text" => "Release web@1.4.0 deployed",
               "tags" => ["ket", "prod", "releases", "release:web@1.4.0" | _]
             } =
               by_kind["releases"]

      refute_received {:grafana, _, _, _, _}
    end

    test "an incident is a point when it fires and a region when it resolves, on every sink", c do
      {:ok, inc} =
        AlertRules.open_external(%{
          source: "grafana",
          org_id: c.org,
          project_id: c.project,
          env_id: c.env,
          dedup_key: "k1",
          title: "Disk low",
          severity: "warning"
        })

      assert [:ok, :ok] = annotations()
      assert_received {:grafana, "POST", "/api/annotations", _, firing}
      assert_received {:grafana, "POST", "/api/annotations", _, _}

      assert %{
               "text" => "Firing: Disk low",
               "tags" => ["ket", "prod", "incidents", "grafana", "warning" | _]
             } =
               Jason.decode!(firing)

      assert [%Incident{id: id}] = AlertRules.close_external(c.org, "grafana", "k1")
      assert id == inc.id
      assert [:ok, :ok] = annotations()
      assert_received {:grafana, "POST", "/api/annotations", _, region}
      region = Jason.decode!(region)
      assert region["text"] == "Resolved: Disk low"
      assert region["timeEnd"] >= region["time"]
    end

    test "a failed post retries; a disabled or deleted sink drops its annotation", c do
      {:ok, _} =
        run(
          c,
          "integrations.update",
          prj(c, %{id: "grafana", credentials: %{"token" => "glsa_bad"}})
        )

      :ok = Integrations.annotate(%{env_id: c.env}, "deploys", %{text: "x"})
      assert [{:error, "Grafana refused the token (HTTP 401)"}] = annotations()

      {:ok, _} = run(c, "integrations.update", prj(c, %{id: "grafana", enabled: false}))
      :ok = Integrations.annotate(%{env_id: c.env}, "deploys", %{text: "x"})
      assert [] = annotations()
    end
  end
end
