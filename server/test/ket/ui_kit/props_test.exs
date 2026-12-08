defmodule Ket.UiKit.PropsTest do
  # Script-driven props of custom UIs (roadmap #377, 19 §8): `ui.props:<item path>` through the real dispatch and
  # runtime against a stand-in workerd on a unix socket (a handler's behaviour comes from its version key
  # `scv_<mode>:<tag>`), on POST /f/v1/ui/props and the ui_kit.props Op: merge over the static props, props_schema,
  # fail-open on errors, undefined and invalid results, static items, unbound slots; the push checks of
  # props_schema. UI rows are inserted directly (no compiler). Shares the node's dispatch: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.Ingest.RateLimit
  alias Ket.{Keys, Ops}
  alias Ket.Scripts.{Bridge, Dispatch, HookCatalog, Runtime}
  alias Ket.Scripts.Dispatch.Result
  alias Ket.Test.ConnectorsFixture
  alias Ket.UiKit.{Binding, EnvVersion, Item, Manifest, Version}

  defmodule Standin do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    def init(o), do: o

    def call(%{method: "GET"} = conn, _), do: send_resp(conn, 200, ~s({"boot":"boot"}))

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn)
      [key] = get_req_header(conn, "ket-version-key")
      [hook] = get_req_header(conn, "ket-hook")

      send(
        Application.fetch_env!(:ket, :ui_props_test_pid),
        {:invoked, hook, Jason.decode!(body)["ctx"]}
      )

      [mode | _] = key |> String.trim_leading("scv_") |> String.split(":")
      reply(conn, mode)
    end

    defp reply(conn, "seats"), do: json(conn, %{result: %{seats: 3, headline: "3 unused seats"}})
    defp reply(conn, "bad"), do: json(conn, %{result: %{seats: "three"}})
    defp reply(conn, "big"), do: json(conn, %{result: %{blob: String.duplicate("x", 70_000)}})
    defp reply(conn, "nil"), do: json(conn, %{result: nil})
    defp reply(conn, "throw"), do: json(conn, %{error: %{name: "Error", message: "boom"}})

    defp json(conn, map),
      do: send_resp(conn, 200, Jason.encode!(Map.merge(%{effects: [], logs: []}, map)))
  end

  @schema %{
    "type" => "object",
    "properties" => %{"seats" => %{"type" => "integer"}, "headline" => %{"type" => "string"}}
  }

  setup do
    start_supervised!(Runtime.Watchdog)
    dir = Path.join(System.tmp_dir!(), "ket-uip-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    start_supervised!({Bridge, sock: Path.join(dir, "bridge.sock")})
    wd = Path.join(dir, "wd.sock")
    start_supervised!({Bandit, plug: Standin, ip: {:local, wd}, port: 0, startup_log: false})
    start_supervised!({Finch, name: Runtime.Finch})
    :persistent_term.put({Runtime, :max_inflight}, 64)
    :ets.insert(:ket_wd_procs, {{:default, 0}, self(), wd, "boot", :ready, 0})
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 1})
    Application.put_env(:ket, :ui_props_test_pid, self())
    :ets.delete_all_objects(RateLimit.table())

    on_exit(fn ->
      File.rm_rf(dir)
      Application.delete_env(:ket, :ui_props_test_pid)
    end)

    c = ConnectorsFixture.tenancy()
    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: c.org, env_id: c.env, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: c.org, env_id: c.env, name: "sk"})
    c = Map.merge(c, %{pk: pk, sk: sk})

    promo =
      bind!(c, "in_app", "ui/in_app/promo", %{"props" => "script", "props_schema" => @schema})

    bind!(c, "crash_dialog", "ui/crash_dialog/calm", %{})
    Map.merge(c, %{promo: promo})
  end

  # an item with a compiled version deployed and bound in the env (what a push, a deploy and ui_kit.bind make)
  defp bind!(c, slot, path, manifest) do
    item = Repo.insert!(%Item{project_id: c.project, kind: slot, path: path, title: path})

    v =
      Repo.insert!(%Version{
        item_id: item.id,
        tree_sha: String.duplicate("a", 40),
        commit_sha: String.duplicate("b", 40),
        status: "ok",
        runtime: "preact@11.2.0",
        output: %{"manifest" => manifest, "build" => %{"entry" => "e.js", "integrity" => %{}}},
        inserted_at: DateTime.utc_now()
      })

    now = DateTime.utc_now()

    Repo.insert!(%EnvVersion{
      env_id: c.env,
      item_id: item.id,
      version_id: v.id,
      commit_sha: v.commit_sha,
      updated_at: now
    })

    Repo.insert!(%Binding{
      env_id: c.env,
      slot: slot,
      item_id: item.id,
      updated_by: "t",
      updated_at: now
    })

    %{item: item, version: v}
  end

  defp install!(c, mode) do
    h = %{
      script: "props",
      script_id: "scr_props",
      priority: 0,
      timeout_ms: 1_000,
      stable: %{
        deployment_id: "dpl_props_" <> mode,
        version_key: "scv_#{mode}:#{System.unique_integer([:positive])}",
        scv_id: "scv_props",
        capabilities: []
      }
    }

    :ok =
      Dispatch.install(c.env, %{
        version: System.unique_integer([:positive, :monotonic]),
        project_id: c.project,
        org_id: c.org,
        hooks: if(mode == "none", do: %{}, else: %{"ui.props:ui/in_app/promo" => [h]})
      })
  end

  defp props(key, body) do
    conn(:post, "/f/v1/ui/props", Jason.encode!(body))
    |> put_req_header("authorization", "Bearer " <> key)
    |> put_req_header("content-type", "application/json")
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp ok!(key, body) do
    conn = props(key, body)
    assert conn.status == 200, conn.resp_body
    Jason.decode!(conn.resp_body)
  end

  @body %{
    slot: "in_app:spring-sale",
    context: %{"user" => %{"appId" => "u_42"}, "locale" => "de-AT"}
  }

  test "the hook's result is merged over the static props; the ctx holds only the requesting user",
       c do
    install!(c, "seats")

    assert ok!(c.sk, @body) == %{
             "props" => %{"seats" => 3, "headline" => "3 unused seats"},
             "source" => "script"
           }

    assert_received {:invoked, "ui.props:ui/in_app/promo", ctx}

    assert %{
             "slot" => "in_app:spring-sale",
             "props" => %{},
             "item" => %{"path" => "ui/in_app/promo", "kind" => "in_app", "variant" => nil},
             "user" => %{"appId" => "u_42"}
           } = ctx

    assert ctx["item"]["id"] == c.promo.item.id and ctx["item"]["version"] == c.promo.version.id
    refute Map.has_key?(ctx["context"], "user")

    # a publishable key works the same (the user unverified)
    assert %{"source" => "script"} = ok!(c.pk, @body)
  end

  test "fail-open: invalid, too large, undefined, failing or missing handlers keep the static props",
       c do
    for {mode, reason} <- [
          {"bad", "invalid_props"},
          {"big", "too_large"},
          {"nil", "undefined"},
          {"throw", "failed"},
          {"none", "no_handler"}
        ] do
      install!(c, mode)
      out = ok!(c.sk, @body)
      assert %{"props" => %{}, "source" => "static", "reason" => ^reason} = out, mode
      refute Map.has_key?(out, "error")
    end
  end

  test "a static item answers its props without a hook; an unbound slot is 404; bad bodies are 400",
       c do
    install!(c, "seats")
    assert ok!(c.pk, %{slot: "crash_dialog"}) == %{"props" => %{}, "source" => "static"}
    refute_received {:invoked, _, _}

    assert props(c.pk, %{slot: "feedback_widget"}).status == 404
    assert props(c.pk, %{slot: 7}).status == 400
    assert props(c.pk, %{slot: "in_app", context: []}).status == 400
    assert props("nope", %{slot: "in_app"}).status == 401
  end

  test "ui_kit.props: the member's run for a context, with the item, version and the schema error",
       c do
    install!(c, "seats")

    assert {:ok, out} =
             Ops.run("ui_kit.props", c.admin, %{
               env_id: c.env,
               slot: "in_app",
               context: %{"user" => %{"appId" => "u_7"}}
             })

    assert %{
             slot: "in_app",
             source: "script",
             props: %{"seats" => 3},
             item_id: item_id,
             version_id: version_id
           } = out

    assert item_id == c.promo.item.id and version_id == c.promo.version.id

    install!(c, "bad")

    assert {:ok, %{source: "static", reason: "invalid_props", error: "/seats" <> _}} =
             Ops.run("ui_kit.props", c.admin, %{env_id: c.env, slot: "in_app"})

    assert {:error, %{code: :not_found}} =
             Ops.run("ui_kit.props", c.admin, %{env_id: c.env, slot: "survey"})
  end

  test "the catalog row, the result check and the push checks of props_schema" do
    assert {:ok, %{request_path?: true, keyed?: true, test: %{kind: "user_context"}} = f} =
             HookCatalog.family("ui.props")

    assert %{fanout: :pick, fail_mode: :open, default_timeout_ms: 200, max_timeout_ms: 1_000} =
             f.sync

    assert {:ok, %{key: "ui/in_app/promo"}} = HookCatalog.parse_id("ui.props:ui/in_app/promo")
    assert Result.valid?("UiPropsResult | undefined", %{"a" => 1})
    refute Result.valid?("UiPropsResult | undefined", "a")

    ctx = %{components: MapSet.new(), kits: MapSet.new()}
    html = %{"index.html" => "<p>{{ headline }}</p>"}

    assert {:error, [%{"code" => "ui_manifest_invalid", "message" => msg} | _]} =
             Manifest.check(
               "in_app",
               "ui/in_app/x",
               Map.put(html, "ui.json", ~s({"props": "script", "props_schema": {"type": "obj"}})),
               ctx
             )

    assert msg =~ "props_schema"

    assert {:ok, _, warnings} =
             Manifest.check(
               "in_app",
               "ui/in_app/x",
               Map.put(html, "ui.json", ~s({"props": "script"})),
               ctx
             )

    assert "ui_props_schema_missing" in Enum.map(warnings, & &1["code"])

    assert {:ok, _, []} =
             Manifest.check(
               "in_app",
               "ui/in_app/x",
               Map.put(html, "ui.json", Jason.encode!(%{props: "script", props_schema: @schema})),
               ctx
             )
  end
end
