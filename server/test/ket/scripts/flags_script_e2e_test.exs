defmodule Ket.Scripts.FlagsScriptE2ETest do
  # #67 end to end: a script on real workerd with the vendored shim (`@ket/script-runtime`) calls
  # `flags.flag(k).setState` and the rest of the 03 §7 flags API through the real bridge socket; the change reaches
  # the open SDK streams (05 §6.4, server `patch` and client `changed`) within 1 s.
  use Ket.RepoCase, async: false
  @moduletag :workerd

  alias Ket.{Actor, Keys, Tenancy}
  alias Ket.Flags.Store
  alias Ket.Scripts.{Bridge, HookCatalog, Runtime}

  @runtime_js Path.expand("../../../priv/runtime/script-runtime/2026-11.js", __DIR__)
  @sys %Actor{kind: :system, id: "system"}

  @script """
  crash.report = async (ctx) => {
    const before = await flags.get("new-checkout", { appId: "alice" });
    await flags.flag("new-checkout").setState({ enabled: false, comment: "auto-kill: new server crash" });
    await ctx.user.flags.set("beta", "on", { ttlMs: 60000 });
    const override = await ctx.user.flags.get("beta");
    const evaluated = (await ctx.user.flags.evaluate("beta")).value;
    await ctx.user.flags.clear("beta");
    const cleared = await ctx.user.flags.get("beta");
    await flags.override({ appId: "bob" }, "beta", "on");
    let denied = null;
    try {
      await flags.flag("locked").setState({ enabled: false, comment: "x" });
    } catch (e) {
      denied = e.code;
    }
    return { before, variant: override.variant, evaluated, cleared, denied };
  };
  jobs.job("ramp").run = async () => {
    await flags.flag("new-checkout").setState({
      enabled: true,
      rollout: { ruleId: "r1", percent: 100 },
      comment: "ramp",
    });
    return "ramped";
  };
  """

  setup do
    on_exit(fn -> Application.delete_env(:ket, Ket.Flags.StreamHub) end)
    dir = Path.join(System.tmp_dir!(), "ket-flags-e2e-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, boot} =
      Ket.Config.from_env(
        Map.merge(
          %{
            "KET_WORKERD_PROCS" => "1",
            "KET_SCRIPTS_SANDBOX_PROCS" => "0",
            "KET_WORKERD_MODE" => "nocgroup"
          },
          Map.take(System.get_env(), ["KET_WORKERD_BIN"])
        )
      )

    start_supervised!({Runtime, Keyword.put(boot, :runtime_dir, dir)})

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "p", name: "P", kind: :production})

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    for key <- ~w(new-checkout beta locked) do
      {:ok, _} =
        Store.create(
          prj.id,
          %{key: key, name: key, value_type: "boolean", client_visible: true},
          @sys
        )

      {:ok, _} = Store.toggle(env.id, key, true, @sys)
    end

    {:ok, _} =
      Store.update(
        env.id,
        "new-checkout",
        %{
          allow_script_control: true,
          default_serve: %{"variant" => "on"},
          rules: [%{"id" => "r1", "expr" => "false", "serve" => "on"}]
        },
        @sys
      )

    {:ok, _} = Store.update(env.id, "beta", %{allow_user_overrides: true}, @sys)

    bandit =
      start_supervised!(
        {Bandit,
         plug: KetWeb.PathDispatch,
         port: 0,
         ip: :loopback,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    key = "scv_flags:000000000001:00000001"

    Bridge.put_bundle(key, %{
      mainModule: "__ket_main.js",
      modules: %{
        "__ket_main.js" =>
          ~s|import E from "./__ket_runtime.js";\nimport "./script.js";\nexport default E;\n|,
        "__ket_runtime.js" => File.read!(@runtime_js),
        "script.js" => @script
      },
      compatibilityDate: "2026-11-01"
    })

    :ok = wait_ready()
    %{key: key, org: org.id, prj: prj.id, env: env.id, pk: pk, sk: sk, port: port}
  end

  test "setState through workerd and the bridge reaches both SDK streams within 1 s; audited as the script",
       c do
    server = open!(request(c, "GET", "/f/v1/stream", c.sk, nil))
    {%{"event" => "put"}, server} = next(server)

    client =
      open!(
        request(
          c,
          "POST",
          "/f/v1/stream",
          c.pk,
          Jason.encode!(%{context: %{user: %{appId: "alice"}}})
        )
      )

    {%{"event" => "values", "data" => %{"flags" => f}}, client} = next(client)
    assert f["new-checkout"]["value"] == true

    member = Ket.ID.generate("mem")

    # the override Ops write through the user's shard owner inside their transaction; on Postgres the shared sandbox
    # has one connection, so an owner that still had to load the user from the DB would wait on that transaction
    for u <- ~w(alice bob),
        do:
          {:ok, _} = Ket.UserKV.get(c.env, Ket.ID.derive_user(c.env, :app_user, u), "$flags.beta")

    assert {:ok, %{"result" => r}} = invoke(c, "crash.report", member)

    sent = System.monotonic_time(:millisecond)

    assert r == %{
             "before" => true,
             "variant" => "on",
             "evaluated" => true,
             "cleared" => nil,
             "denied" => "forbidden_capability"
           }

    {changed, client} = until_flag(client, "changed", "new-checkout", sent)
    assert %{"value" => false, "reason" => "DISABLED"} = changed
    {patch, server} = until_flag(server, "patch", "new-checkout", sent)
    assert %{"enabled" => false} = patch

    bob = Ket.ID.derive_user(c.env, :app_user, "bob")
    assert {:ok, %{value: %{"variant" => "on"}}} = Ket.UserKV.get(c.env, bob, "$flags.beta")

    # the rollout half of setState: the serve rule becomes a 100 % rollout, the flag is back on
    assert {:ok, %{"result" => "ramped"}} = invoke(c, "jobs.run:ramp", member)
    sent = System.monotonic_time(:millisecond)
    {changed, _} = until_flag(client, "changed", "new-checkout", sent)
    assert changed["value"] == true
    {patch, _} = until_flag(server, "patch", "new-checkout", sent)

    assert [%{"rollout" => 100_000, "split" => [["on", 100_000]]}] =
             patch["rules"] |> Enum.map(&Map.take(&1, ["rollout", "split"]))

    entries =
      Repo.all(
        from e in Ket.Audit.Entry, where: e.op == "flags.set_state", order_by: e.inserted_at
      )

    assert length(entries) == 2
    assert Enum.all?(entries, &(&1.actor_kind == "script" and &1.on_behalf_of == member))

    assert Enum.sort(Enum.map(entries, & &1.changes["comment"])) ==
             ["auto-kill: new server crash", "ramp"]
  end

  test "a request-path sync hook may not toggle flags (03 §9.4)", c do
    assert {:ok, %{"error" => %{"code" => "forbidden_capability"}}} =
             invoke(c, "crash.report", nil, "ai.onRequest.beforeSend")

    assert {:ok, %{enabled: true}} = Store.get(c.env, "new-checkout")
  end

  # --- helpers -------------------------------------------------------------------------------------------------

  # `as`: the hook family whose op allowlist the invocation gets (default: the hook's own)
  defp invoke(c, hook, member, as \\ nil) do
    {:ok, fam} = HookCatalog.family(as || hook |> String.split(":") |> hd())

    Runtime.invoke(
      c.key,
      hook,
      %{
        v: 1,
        env: c.env,
        ctx: %{user: %{id: Ket.ID.derive_user(c.env, :app_user, "alice"), appId: "alice"}},
        config: %{v: 1, vars: %{}, models: [], clients: []}
      },
      deadline_ms: 10_000,
      bridge_ctx: %{
        env_id: c.env,
        project_id: c.prj,
        org_id: c.org,
        scv_id: Ket.ID.generate("scv"),
        on_behalf_of: member,
        app_user: "alice",
        hook: hook,
        capabilities: ["flags:write"],
        grants: %{"flags" => "write"},
        ops_allowed: HookCatalog.variant(fam, :sync).ops_allowed
      }
    )
  end

  # reads events until one of `event` carries `flag`; fails past 1 s after `since` (the < 1 s criterion)
  defp until_flag(s, event, flag, since) do
    left = since + 1_000 - System.monotonic_time(:millisecond)
    assert left > 0, "#{flag} not in a #{event} event within 1 s"

    case next(s, left) do
      {%{"event" => ^event, "data" => data}, s} ->
        case find_flag(event, data, flag) do
          nil -> until_flag(s, event, flag, since)
          found -> {found, s}
        end

      {_other, s} ->
        until_flag(s, event, flag, since)
    end
  end

  defp find_flag("changed", %{"flags" => flags}, flag), do: flags[flag]
  defp find_flag("patch", %{"upsert" => up}, flag), do: Enum.find(up, &(&1["key"] == flag))

  defp request(c, method, path, key, body) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, _} =
      Mint.HTTP.request(conn, method, path, [{"authorization", "Bearer " <> key}], body)

    %{conn: conn, buf: "", status: nil, done: false}
  end

  defp open!(s) do
    {:retry, s} = next(s)
    s
  end

  # the next SSE block (:retry | :ping | %{"event", "id", "data"}); skips the padding
  defp next(s, timeout \\ 5_000) do
    case String.split(s.buf, "\n\n", parts: 2) do
      [":" <> pad, rest] when pad != " ping" ->
        next(%{s | buf: rest}, timeout)

      [block, rest] ->
        {parse(block), %{s | buf: rest}}

      [_] ->
        s |> recv(timeout) |> next(timeout)
    end
  end

  defp recv(s, timeout) do
    case Mint.HTTP.recv(s.conn, 0, timeout) do
      {:ok, conn, responses} ->
        Enum.reduce(responses, %{s | conn: conn}, fn
          {:status, _, status}, s -> %{s | status: status}
          {:data, _, data}, s -> %{s | buf: s.buf <> data}
          _, s -> s
        end)

      {:error, _conn, reason, _} ->
        flunk("stream read failed: #{inspect(reason)}")
    end
  end

  defp parse(": ping"), do: :ping
  defp parse("retry: " <> _), do: :retry

  defp parse(block) do
    block
    |> String.split("\n")
    |> Map.new(fn line ->
      [k, v] = String.split(line, ": ", parts: 2)
      {k, if(k == "data", do: Jason.decode!(v), else: v)}
    end)
  end

  defp wait_ready(n \\ 100) do
    cond do
      Runtime.check() == :ok -> :ok
      n == 0 -> flunk("workerd not ready")
      true -> Process.sleep(100) && wait_ready(n - 1)
    end
  end
end
