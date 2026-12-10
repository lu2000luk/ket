defmodule Ket.Crashes.OwnerExample3Test do
  # Owner example 3 (03 §8, #88) end to end as a deployed Elixir hook: a server-key crash claiming the `server`
  # client goes through the envelope ingest (client resolution), the WAL, the crash pipeline and the issue writer;
  # after the commit `crash.report` runs, sets priority 5 and sends one multipart Discord request (payload_json
  # content and files[0] = crash.txt with the fullContent) to a mock Discord whose URL is a project secret. A
  # publishable-key crash claiming `server` resolves to no client and sends nothing. The writer, the hook registry
  # and the WAL are singletons: not async.
  use Ket.RepoCase, async: false

  alias Ket.Crashes.{Ingest, Issue, IssueWriter, Pipeline}
  alias Ket.{Keys, Secrets, Tenancy}
  alias Ket.Scripts.Bridge.NetFetch
  alias Ket.Scripts.Bridge.Registry, as: BridgeRegistry
  alias Ket.Scripts.{Dispatch, ElixirHooks}

  defmodule Discord do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, body, conn} = read_body(conn, length: 10_000_000)
      [type] = get_req_header(conn, "content-type")
      send(:ket_example3_test, {:discord, conn.request_path, type, body})
      send_resp(conn, 204, "")
    end
  end

  @example """
  defmodule Hooks do
    use Ket.Hooks

    @impl true
    def hooks, do: [{"crash.report", []}]

    # 03 §8 example 3: utils.discordWebhook is API.discord_webhook, utils.file a {name, content} pair
    @impl true
    def handle("crash.report", ctx, api) do
      fx =
        if ctx["client"] == "server" do
          {:ok, _} =
            API.discord_webhook(
              api,
              "https://ket-secret.invalid/alertsWebhook",
              %{"content" => "@everyone SERVER CRASHED!", "allowed_mentions" => %{"parse" => ["everyone"]}},
              [{"crash.txt", ctx["crash"]["fullContent"]}]
            )

          [%{"t" => "crash.set_priority", "v" => 5}]
        else
          []
        end

      send(:ket_example3_test, {:invoked, ctx["client"]})
      {:ok, nil, fx}
    end
  end
  """

  setup do
    Process.register(self(), :ket_example3_test)

    bandit =
      start_supervised!({Bandit, plug: Discord, port: 0, ip: :loopback, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :scripts_allow_http, true))
    Application.put_env(:ket, NetFetch, allow_hosts: ["127.0.0.1"])

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      Application.delete_env(:ket, NetFetch)
    end)

    if :ets.whereis(:ket_bridge_calls) == :undefined, do: start_supervised!(BridgeRegistry)
    if Process.whereis(Ket.Crashes.Alerts.Tasks) == nil, do: start_supervised!(Ket.Crashes.Alerts)
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 4})

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "api", name: "API"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production,
        settings: %{"consent" => %{"enforcement" => "trust_sdk"}}
      })

    {:ok, _} = Tenancy.create_client(%{project_id: prj.id, slug: "server", platform: "server"})

    {:ok, _} =
      Secrets.create(
        %{org_id: org.id, project_id: prj.id},
        %{
          name: "alertsWebhook",
          values: %{env.id => "http://127.0.0.1:#{port}/api/webhooks/1/abc"}
        },
        "test"
      )

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})
    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})

    {:ok, v} =
      ElixirHooks.create(
        %{org_id: org.id, project_id: prj.id},
        %{slug: "crash-alert", files: %{"hooks.ex" => @example}},
        "mem_t"
      )

    {:ok, _} = ElixirHooks.load(prj.id, v.id)
    {:ok, hooks} = ElixirHooks.handlers(v.id, %{deployment_id: "dpl_example3"})

    :ok =
      Dispatch.install(env.id, %{version: 1, project_id: prj.id, org_id: org.id, hooks: hooks})

    test_pid = self()
    handler = "example3-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ket, :crashes, :alerts, :issue],
      fn _, _, meta, _ -> send(test_pid, {:alerted, meta.issue_id}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    Ket.IngestWALMemory.reset()
    IssueWriter.flush()
    %{env: env, sk: sk, pk: pk}
  end

  # CI job owner-examples (01 §3.4) runs the tests with this tag
  @tag :owner_example
  test "a server crash pages Discord with crash.txt and gets priority 5; a pk claiming server does not",
       c do
    issue_id = crash!(c.env, c.sk, "ConnectionError", "db down")
    assert_receive {:invoked, "server"}, 10_000

    assert_receive {:discord, "/api/webhooks/1/abc", "multipart/form-data; boundary=" <> boundary,
                    body}

    # payload_json carries Discord's field names; files[0] is crash.txt with the fullContent
    [_, payload | _] = String.split(body, ~s(name="payload_json"))

    [json | _] =
      payload
      |> String.split("\r\n\r\n", parts: 2)
      |> List.last()
      |> String.split("\r\n--" <> boundary)

    assert %{
             "content" => "@everyone SERVER CRASHED!",
             "allowed_mentions" => %{"parse" => ["everyone"]}
           } =
             Jason.decode!(json)

    assert body =~ ~s(name="files[0]"; filename="crash.txt")
    assert body =~ "ConnectionError: db down\n  at query (db.js:12:3)"
    assert body =~ "Client: server\nUser: u1"

    assert_receive {:alerted, ^issue_id}, 10_000
    assert Repo.get!(Issue, issue_id).priority == 5

    # an end user's key cannot claim the server client: the hook sees no client and sends nothing
    other = crash!(c.env, c.pk, "TypeError", "spoofed")
    assert_receive {:invoked, nil}, 10_000
    assert_receive {:alerted, ^other}, 10_000
    refute_received {:discord, _, _, _}
    assert Repo.get!(Issue, other).priority < 5
  end

  # one ket.crash envelope through ingest → the memory WAL → the pipeline → the issue writer; the issue id
  defp crash!(env, token, type, value) do
    {:ok, auth} = Keys.authenticate_public(token, "1.2.3.4")
    id = Ecto.UUID.generate()

    item =
      Jason.encode!(%{
        "event_id" => id,
        "timestamp" => System.os_time(:millisecond),
        "platform" => "node",
        "level" => "fatal",
        "client" => "server",
        "release" => "api@1.0.0",
        "user" => %{"app_user_id" => "u1"},
        "exception" => [
          %{
            "type" => type,
            "value" => value,
            "stacktrace" => %{
              "frames" => [
                %{"function" => "query", "filename" => "db.js", "lineno" => 12, "colno" => 3}
              ]
            }
          }
        ]
      })

    body =
      ~s({"event_id":"#{id}"}\n) <>
        Jason.encode!(%{"type" => "ket.crash", "length" => byte_size(item)}) <>
        "\n" <> item <> "\n"

    req = %{kind: :ket, auth: auth, ip: "1.2.3.4", encoding: nil}
    {{:ok, received}, _} = Ingest.read(req, fn acc -> {:done, body, acc} end, nil)
    {:ok, %{accepted: 1}} = Ingest.accept(received)

    [rec] =
      for {_env, entries} <- Ket.IngestWALMemory.appended(),
          {:crash_raw, rec} <- entries,
          Ecto.UUID.load!(rec.columns.uuid) == id,
          do: rec

    processed = Pipeline.process(env.id, rec)
    issue_id = Ket.ID.encode("iss", processed.columns.issue_id)
    assert %{created: [^issue_id]} = IssueWriter.flush()
    issue_id
  end
end
