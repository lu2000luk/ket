defmodule Ket.Scripts.ElixirHooksTest do
  # Elixir hook modules loaded dynamically (03 §13, roadmap #60): build, load into the running node, dispatch,
  # unload, reload, side-by-side versions, limits, the dry-run API, ext functions and compiled plugins. The loader
  # and the code server are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.Actor
  alias Ket.Scripts.Bridge.{Catalog, Grants}
  alias Ket.Scripts.Bridge.Registry, as: BridgeRegistry
  alias Ket.Scripts.{Deployments, Dispatch, ElixirHooks, Store, Version}
  alias Ket.Scripts.ElixirHooks.{Build, Loader, Runner}
  alias Ket.Tenancy

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    storage = Application.get_env(:ket, Ket.Storage)
    Application.put_env(:ket, Ket.Storage, root: Path.join(dir, "objects"))

    on_exit(fn ->
      if storage,
        do: Application.put_env(:ket, Ket.Storage, storage),
        else: Application.delete_env(:ket, Ket.Storage)

      for e <- Loader.entries(), e.kind == :version, do: Loader.unload(e.key)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "dev",
        kind: :development
      })

    %{
      target: %{org_id: org.id, project_id: prj.id, env_id: nil},
      env_target: %{org_id: org.id, project_id: prj.id, env_id: env.id},
      env: env.id
    }
  end

  @hooks """
  defmodule Hooks do
    use Ket.Hooks

    @impl true
    def hooks, do: [{"crash.report", priority: 5}, {"crash.issueCreated", []}]

    @impl true
    def handle("crash.report", ctx, api) do
      API.log(api, :info, "crash " <> to_string(ctx["n"]))
      {:ok, nil, [%{"t" => "crash.set_priority", "v" => Helpers.priority(ctx) + Lib.Deep.bonus()}]}
    end

    def handle("crash.issueCreated", ctx, _api) do
      case ctx["mode"] do
        "raise" -> raise "boom"
        "error" -> {:error, :nope}
        "sleep" -> Process.sleep(:infinity)
        "heap" -> {:ok, Enum.to_list(1..100_000_000), []}
        "bad" -> :what
        "block" ->
          send(ctx["pid"], {:running, self()})
          receive do
            :go -> {:ok, nil, [%{"t" => "crash.add_tags", "v" => ["late"]}]}
          end
        _ -> {:ok, nil, []}
      end
    end

    @impl true
    def ext_functions, do: [{"double", fn %{"n" => n} -> {:ok, %{"n" => n * 2}} end}]

    @impl true
    def capabilities, do: ["kv:write"]
  end
  """

  # compiled before hooks.ex, and referring forward to a module of a later file
  @helpers """
  defmodule Helpers do
    def priority(ctx), do: Util.base() + (ctx["n"] || 0)
  end

  defmodule Lib.Deep do
    def bonus, do: 100
  end
  """

  @util """
  defmodule Util do
    def base, do: 1
  end
  """

  defp files(hooks \\ @hooks),
    do: %{"hooks.ex" => hooks, "a_helpers.ex" => @helpers, "z_util.ex" => @util}

  defp create!(target, files, slug \\ "sync") do
    {:ok, v} = ElixirHooks.create(target, %{slug: slug, files: files}, "mem_test")
    v
  end

  defp invoke(key, hook, ctx, opts \\ []),
    do: Runner.invoke(key, hook, ctx, Keyword.merge([deadline_ms: 2_000], opts))

  describe "build" do
    test "a ready version: namespaced modules, manifest, archive in storage, nothing left loaded",
         c do
      v = create!(c.target, files())

      assert v.status == "ready"
      assert v.number == 1
      ns = Build.namespace(v.id)
      assert v.elixir_module == Atom.to_string(ns)
      assert v.diagnostics == []

      assert v.manifest == %{
               "hooks" => [
                 %{"id" => "crash.report", "options" => %{"priority" => 5}},
                 %{"id" => "crash.issueCreated", "options" => %{}}
               ],
               "ext_functions" => ["double"],
               "capabilities" => ["kv:write"]
             }

      assert {:ok, bin} = Ket.Storage.get("script-bundles/" <> v.bundle_sha256)
      assert byte_size(bin) == v.bundle_bytes
      # purged on the build node until loaded
      refute :code.is_loaded(Module.concat(ns, Hooks))
      refute ElixirHooks.loaded?(v.id)

      assert create!(c.target, files()).number == 2
    end

    test "failed builds keep their diagnostics", c do
      bad = create!(c.target, %{"hooks.ex" => "defmodule Hooks do\n  def x(, do: 1\nend\n"})
      assert bad.status == "failed"

      assert [%{"severity" => "error", "file" => "hooks.ex", "line" => line} | _] =
               bad.diagnostics

      assert is_integer(line)

      undefined =
        create!(c.target, %{"hooks.ex" => "defmodule Hooks do\n  def x, do: nope()\nend\n"})

      assert undefined.status == "failed"
      assert Enum.any?(undefined.diagnostics, &(&1["message"] =~ "nope"))

      unknown =
        create!(c.target, %{
          "hooks.ex" =>
            "defmodule Hooks do\n  def hooks, do: [{\"crash.nope\", []}]\n  def handle(_, _, _), do: {:ok, nil, []}\nend\n"
        })

      assert unknown.status == "failed"
      assert Enum.any?(unknown.diagnostics, &(&1["message"] =~ "unknown hook"))

      no_entry = create!(c.target, %{"other.ex" => "defmodule Other do\nend\n"})
      assert Enum.any?(no_entry.diagnostics, &(&1["message"] =~ "entry module Hooks"))

      shadow = create!(c.target, %{"hooks.ex" => "defmodule Ket.Evil do\nend\n"})
      assert Enum.any?(shadow.diagnostics, &(&1["message"] =~ "may not be named Ket"))

      durable =
        create!(c.target, %{
          "hooks.ex" =>
            "defmodule Hooks do\n  def hooks, do: [{\"crash.report\", durable: true}]\n  def handle(_, _, _), do: {:ok, nil, []}\nend\n"
        })

      assert Enum.any?(durable.diagnostics, &(&1["message"] =~ "durable"))

      for v <- [bad, undefined, unknown, no_entry, shadow, durable] do
        assert v.bundle_sha256 == nil
        refute :code.is_loaded(Module.concat(Build.namespace(v.id), Hooks))
        assert {:error, %{code: :conflict}} = ElixirHooks.load(c.target.project_id, v.id)
      end

      # option values get the JS manifest's checks (review b-b60 M4)
      for {opts, msg} <- [
            {~s|auth: :none|, "auth is sk, pk"},
            {~s|fail_mode: :whatever|, "onError"},
            {~s|rate_limit: %{per_second: 0}|, "rateLimit"},
            {~s|cors: %{credentials: true}|, "cors"}
          ] do
        bad_opt =
          create!(c.target, %{
            "hooks.ex" => """
            defmodule Hooks do
              def hooks, do: [{"http.route:GET /x", #{opts}}]
              def handle(_, _, _), do: {:ok, nil, []}
            end
            """
          })

        assert bad_opt.status == "failed"

        assert Enum.any?(bad_opt.diagnostics, &(&1["message"] =~ msg)),
               inspect(bad_opt.diagnostics)
      end

      # a module named by an atom escapes the namespace rewrite: rejected, not left global (L3)
      stray =
        create!(c.target, %{
          "hooks.ex" => """
          defmodule :"Elixir.KetEhStray" do
          end

          defmodule Hooks do
            def hooks, do: []
            def handle(_, _, _), do: {:ok, nil, []}
          end
          """
        })

      assert stray.status == "failed"
      assert Enum.any?(stray.diagnostics, &(&1["message"] =~ "not under the version's namespace"))
      refute :code.is_loaded(KetEhStray)

      assert {:error, %{code: :invalid_input}} =
               ElixirHooks.create(c.target, %{slug: "Bad Slug", files: files()}, "m")

      assert {:ok, %{status: "failed", diagnostics: [%{"message" => m}]}} =
               ElixirHooks.create(c.target, %{slug: "x", files: %{"../x.ex" => "1"}}, "m")

      assert m =~ "invalid file name"
    end
  end

  describe "load and unload without a restart" do
    test "load, dispatch, unload, load again", c do
      v = create!(c.target, files())
      mod = Module.concat(Build.namespace(v.id), Hooks)

      :telemetry.attach(
        "eh-atoms",
        [:ket, :scripts, :elixir, :atoms],
        fn _, m, _, pid -> send(pid, {:atoms, m}) end,
        self()
      )

      on_exit(fn -> :telemetry.detach("eh-atoms") end)

      assert {:ok, %{loaded: true}} = ElixirHooks.load(c.target.project_id, v.id)
      assert :code.is_loaded(mod)
      assert ElixirHooks.loaded?(v.id)
      assert_received {:atoms, %{count: n, ratio: r}} when n > 0 and r < 1

      start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 1})
      {:ok, hooks} = ElixirHooks.handlers(v.id, %{deployment_id: "dpl_eh"})

      assert %{"crash.report" => [%{priority: 5, stable: %{runtime: :elixir, version_key: key}}]} =
               hooks

      assert key == v.id

      :ok =
        Dispatch.install(c.env, %{
          version: 1,
          project_id: c.target.project_id,
          org_id: c.target.org_id,
          hooks: hooks
        })

      run = fn n ->
        Dispatch.run(c.env, "crash.report", fn -> %{"n" => n} end,
          trigger_id: "crs_#{n}",
          inline: true
        )
      end

      assert {:ok, %{effects: [%{"t" => "crash.set_priority", "v" => 103}]}} = run.(2)

      assert {:ok, %{loaded: false}} = ElixirHooks.unload(c.target.project_id, v.id)
      refute ElixirHooks.loaded?(v.id)
      refute :code.is_loaded(mod)
      assert Loader.pending_purges() == []
      # the handler is still installed: it now fails (shed) and contributes nothing
      assert {:ok, %{effects: []}} = run.(3)

      assert {:ok, _} = ElixirHooks.load(c.target.project_id, v.id)
      assert {:ok, %{effects: [%{"v" => 104}]}} = run.(3)
    end

    test "two versions of a script run side by side; a reload replaces the code", c do
      v1 = create!(c.target, files())

      v2 =
        create!(
          c.target,
          files(String.replace(@hooks, "Lib.Deep.bonus()", "Lib.Deep.bonus() * 2"))
        )

      {:ok, _} = ElixirHooks.load(c.target.project_id, v1.id)
      {:ok, _} = ElixirHooks.load(c.target.project_id, v2.id)

      assert {:ok, %{"effects" => [%{"v" => 101}]}} = invoke(v1.id, "crash.report", %{})
      assert {:ok, %{"effects" => [%{"v" => 201}]}} = invoke(v2.id, "crash.report", %{})

      # reloading a loaded version is fine
      assert {:ok, _} = ElixirHooks.load(c.target.project_id, v1.id)
      assert {:ok, %{"effects" => [%{"v" => 101}]}} = invoke(v1.id, "crash.report", %{})

      {:ok, _} = ElixirHooks.unload(c.target.project_id, v1.id)
      assert {:error, %{code: :script_unavailable}} = invoke(v1.id, "crash.report", %{})
      assert {:ok, %{"effects" => [%{"v" => 201}]}} = invoke(v2.id, "crash.report", %{})
    end

    test "an invocation in flight finishes on its code; the module is purged after it", c do
      v = create!(c.target, files())
      mod = Module.concat(Build.namespace(v.id), Hooks)
      {:ok, _} = ElixirHooks.load(c.target.project_id, v.id)

      me = self()

      task =
        Task.async(fn ->
          invoke(v.id, "crash.issueCreated", %{"mode" => "block", "pid" => me})
        end)

      assert_receive {:running, pid}, 2_000

      {:ok, _} = ElixirHooks.unload(c.target.project_id, v.id)
      assert mod in Loader.pending_purges()
      send(pid, :go)
      assert {:ok, %{"effects" => [%{"t" => "crash.add_tags"}]}} = Task.await(task)

      # the next purge tick finds no process on the old code
      send(Loader, :purge_tick)
      assert Loader.pending_purges() == []
      refute :code.is_loaded(mod)
    end

    test "a delayed unload keeps the version until then; loading cancels it", c do
      v = create!(c.target, files())
      {:ok, _} = ElixirHooks.load(c.target.project_id, v.id)
      {:ok, _} = ElixirHooks.unload(c.target.project_id, v.id, 60_000)
      assert ElixirHooks.loaded?(v.id)

      {:ok, _} = ElixirHooks.load(c.target.project_id, v.id)
      assert :sys.get_state(Loader).timers == %{}
      # the cancelled timer's message, should it still arrive, does nothing
      send(Loader, {:delayed_unload, v.id, make_ref()})
      assert ElixirHooks.loaded?(v.id)

      {:ok, _} = ElixirHooks.unload(c.target.project_id, v.id, 60_000)
      ref = :sys.get_state(Loader).timers[v.id]
      send(Loader, {:delayed_unload, v.id, ref})
      _ = :sys.get_state(Loader)
      refute ElixirHooks.loaded?(v.id)

      assert {:error, %{code: :invalid_input}} = ElixirHooks.unload(c.target.project_id, v.id, -1)
    end

    test "boot loads the versions marked loaded", c do
      v = create!(c.target, files())
      {:ok, _} = ElixirHooks.load(c.target.project_id, v.id)
      :ok = Loader.unload(v.id)
      refute ElixirHooks.loaded?(v.id)

      assert ElixirHooks.boot_load() == :ok
      assert ElixirHooks.loaded?(v.id)
    end

    test "delete: loaded versions conflict; the archive goes with the row", c do
      v = create!(c.target, files())
      {:ok, _} = ElixirHooks.load(c.target.project_id, v.id)
      assert {:error, %{code: :conflict}} = ElixirHooks.delete(c.target.project_id, v.id)
      {:ok, _} = ElixirHooks.unload(c.target.project_id, v.id)
      assert {:ok, _} = ElixirHooks.delete(c.target.project_id, v.id)
      assert {:error, :enoent} = Ket.Storage.get("script-bundles/" <> v.bundle_sha256)
      assert {:error, %{code: :not_found}} = ElixirHooks.get(c.target.project_id, v.id)
      assert {:error, %{code: :not_found}} = ElixirHooks.get(c.target.project_id, "nope")
    end

    test "a tampered archive does not load", c do
      v = create!(c.target, files())
      {:ok, _} = Ket.Storage.put("script-bundles/" <> v.bundle_sha256, "garbage")

      assert {:error, %{code: :script_load_error}} = ElixirHooks.load(c.target.project_id, v.id)
      refute ElixirHooks.loaded?(v.id)
    end

    test "KET_PLUGINS_ENABLED=false turns it off", c do
      :persistent_term.put({ElixirHooks, :enabled}, false)
      on_exit(fn -> :persistent_term.put({ElixirHooks, :enabled}, true) end)

      assert {:error, %{code: :unavailable}} =
               ElixirHooks.create(c.target, %{slug: "s", files: files()}, "m")
    end
  end

  describe "execution" do
    setup c do
      v = create!(c.target, files())
      {:ok, _} = ElixirHooks.load(c.target.project_id, v.id)
      %{v: v}
    end

    test "failures look like a JS throw; limits kill", %{v: v} do
      assert {:ok, %{"error" => %{"name" => "Exception", "message" => m}, "effects" => []}} =
               invoke(v.id, "crash.issueCreated", %{"mode" => "raise"})

      assert m =~ "boom"

      assert {:ok, %{"error" => %{"message" => ":nope"}}} =
               invoke(v.id, "crash.issueCreated", %{"mode" => "error"})

      assert {:ok, %{"error" => %{"message" => "handle/3 must return" <> _}}} =
               invoke(v.id, "crash.issueCreated", %{"mode" => "bad"})

      assert {:error, %{code: :script_timeout}} =
               invoke(v.id, "crash.issueCreated", %{"mode" => "sleep"}, deadline_ms: 50)

      assert {:error, %{code: :script_killed}} =
               invoke(v.id, "crash.issueCreated", %{"mode" => "heap"}, deadline_ms: 10_000)

      assert {:ok, %{"result" => nil, "effects" => [], "logs" => []}} =
               invoke(v.id, "crash.issueCreated", %{})

      assert {:error, %{code: :script_unavailable}} = invoke("scv_nope", "crash.report", %{})
    end

    test "the dry run captures writes and logs", %{v: v} = c do
      writer =
        String.replace(@hooks, ~s|API.log(api, :info, "crash " <> to_string(ctx["n"]))|, """
        API.log(api, :info, "crash " <> to_string(ctx["n"]))
            {:ok, nil} = API.call(api, "user.kv.cas", %{"user" => "usr_x", "key" => "k", "idem" => "i"})
            {:error, %Ket.Error{code: :unavailable}} = API.call(api, "users.get", %{"ref" => "usr_x"})
        """)

      w = create!(c.target, files(writer), "writer")

      assert {:ok, r} =
               ElixirHooks.test(c.env_target, w.id, hook: "crash.report", ctx: %{"n" => 1})

      assert r.status == "ok"
      assert r.effects == [%{"t" => "crash.set_priority", "v" => 102}]
      assert r.logs == [%{"lvl" => "info", "msg" => "crash 1"}]

      assert r.would_do == [
               %{
                 "op" => "user.kv.cas",
                 "args" => %{"user" => "usr_x", "key" => "k", "idem" => "i"}
               }
             ]

      # loaded for the test only
      refute ElixirHooks.loaded?(w.id)

      assert {:ok, %{status: "timeout"}} =
               ElixirHooks.test(c.env_target, v.id,
                 hook: "crash.issueCreated",
                 ctx: %{"mode" => "sleep"},
                 timeout_ms: 20
               )

      assert {:ok, %{status: "error", error: %{"name" => "Exception"}}} =
               ElixirHooks.test(c.env_target, v.id,
                 hook: "crash.issueCreated",
                 ctx: %{"mode" => "raise"}
               )

      assert {:error, %{code: :invalid_input}} =
               ElixirHooks.test(c.env_target, v.id, hook: "crash.regressed", ctx: %{})

      assert ElixirHooks.loaded?(v.id)
    end

    test "temporary test loads are counted and give way to a regular load (M2)", %{v: v} = c do
      other = create!(c.target, files(), "other")
      fetch = fn -> ElixirHooks.fetch_archive(%{sha256: other.bundle_sha256}) end
      meta = %{sha256: other.bundle_sha256}

      # two concurrent dry runs: the first release keeps the code for the second
      assert {:ok, true} = Loader.load_temp(other.id, fetch, meta)
      assert {:ok, true} = Loader.load_temp(other.id, fetch, meta)
      :ok = Loader.release_temp(other.id)
      assert ElixirHooks.loaded?(other.id)
      :ok = Loader.release_temp(other.id)
      refute ElixirHooks.loaded?(other.id)

      # an elixir_hooks.load during a dry run: the dry run's release leaves it loaded
      assert {:ok, true} = Loader.load_temp(other.id, fetch, meta)
      {:ok, _} = ElixirHooks.load(c.target.project_id, other.id)
      :ok = Loader.release_temp(other.id)
      assert ElixirHooks.loaded?(other.id)

      # already loaded for good: not temporary
      assert {:ok, false} = Loader.load_temp(v.id, fn -> flunk("no fetch") end, %{})
    end

    test "the dry run only has read grants: appdb.query cannot write (M1)" do
      caps = ElixirHooks.dry_run_grants(["connectors:write", "appdb:main:write", "kv:read"])
      assert caps == ["connectors:read", "appdb:main:read", "kv:read"]
      assert {:ok, :read} = Grants.connector(%{capabilities: caps}, "main")

      assert ElixirHooks.dry_run_grants(%{"connectors" => %{"main" => "write"}}) == [
               "connectors:read"
             ]
    end

    test "the invocation id is the caller's; logs and errors are scrubbed of its secrets (M3, L2)",
         c do
      if :ets.whereis(:ket_bridge_calls) == :undefined,
        do: start_supervised!(BridgeRegistry)

      src = """
      defmodule Hooks do
        use Ket.Hooks
        def hooks, do: [{"crash.report", []}]

        def handle("crash.report", ctx, api) do
          API.log(api, :info, "token " <> ctx["tok"])
          if ctx["raise"], do: raise("bad token " <> ctx["tok"])
          {:ok, nil, [%{"t" => "crash.add_tags", "v" => [api.invocation_id]}]}
        end
      end
      """

      s = create!(c.target, %{"hooks.ex" => src}, "secret")
      {:ok, _} = ElixirHooks.load(c.target.project_id, s.id)
      inv = Ket.ID.generate("inv")
      :ok = BridgeRegistry.track_secrets(inv, %{"tok" => "s3cr3t-token-value"})

      assert {:ok, %{"effects" => [%{"v" => [^inv]}], "logs" => [%{"msg" => msg}]}} =
               invoke(s.id, "crash.report", %{"tok" => "s3cr3t-token-value"}, inv: inv)

      assert msg == "token [secret:tok]"

      assert {:ok,
              %{"error" => %{"message" => err}, "logs" => [%{"msg" => "token [secret:tok]"}]}} =
               invoke(s.id, "crash.report", %{"tok" => "s3cr3t-token-value", "raise" => true},
                 inv: inv
               )

      refute err =~ "s3cr3t"
      assert err =~ "[secret:tok]"
    end

    test "dry-run write detection follows the op catalog" do
      assert Runner.write?("user.kv.cas")
      assert Runner.write?("events.trigger")
      assert Runner.write?("net.fetch")
      refute Runner.write?("users.get")
      refute Runner.write?("flags.evaluate")
    end

    test "ext functions answer ext.call for the environment's deployed versions", %{v: v} = c do
      call = %{env_id: c.env, deadline_mono_ms: System.monotonic_time(:millisecond) + 1_000}

      assert {:error, %{code: :not_found}} =
               Runner.ext_call(call, %{"name" => "double", "args" => %{"n" => 2}})

      {:ok, hooks} = ElixirHooks.handlers(v.id)
      start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 1})

      :ok =
        Dispatch.install(c.env, %{
          version: 1,
          project_id: c.target.project_id,
          org_id: c.target.org_id,
          hooks: hooks
        })

      assert {:ok, %{"n" => 4}} =
               Runner.ext_call(call, %{"name" => "double", "args" => %{"n" => 2}})

      assert {:error, %{code: :invalid_input}} = Runner.ext_call(call, %{})
      assert {:ok, {nil, {Runner, :ext_call}}} = Catalog.fetch("ext.call")
    end
  end

  describe "compiled plugins" do
    defp plugin!(dir, app, api, factor) do
      ebin = Path.join([dir, "#{app}-1.0.0", "ebin"])
      File.mkdir_p!(ebin)
      mod = Module.concat([Macro.camelize(Atom.to_string(app)), Hooks])

      # the previous build autoloads from the plugin's ebin when compile_string looks for a conflict
      Code.put_compiler_option(:ignore_module_conflict, true)
      on_exit(fn -> Code.put_compiler_option(:ignore_module_conflict, false) end)

      [{^mod, beam}] =
        Code.compile_string("""
        defmodule #{inspect(mod)} do
          use Ket.Hooks
          def hooks, do: [{"crash.report", []}]
          def handle("crash.report", ctx, _api), do: {:ok, nil, [%{"t" => "crash.set_priority", "v" => ctx["n"] * #{factor}}]}
          def ext_functions, do: [{"factor", fn _ -> {:ok, #{factor}} end}]
        end
        """)

      Build.unload_module(mod)
      File.write!(Path.join(ebin, "#{mod}.beam"), beam)

      File.write!(
        Path.join(ebin, "#{app}.app"),
        :io_lib.format("~p.~n", [
          {:application, app,
           [
             vsn: ~c"1.0.0",
             modules: [mod],
             applications: [:kernel, :stdlib],
             env: [ket_plugin_api: api]
           ]}
        ])
      )

      mod
    end

    setup %{tmp_dir: dir} do
      plugins = Path.join(dir, "plugins")
      empty = Path.join(dir, "empty")
      File.mkdir_p!(plugins)
      File.mkdir_p!(empty)
      ElixirHooks.put_plugins_dir(plugins)

      on_exit(fn ->
        ElixirHooks.put_plugins_dir(empty)
        {:ok, []} = ElixirHooks.reload_plugins()
        ElixirHooks.put_plugins_dir(nil)
      end)

      %{plugins: plugins}
    end

    test "load from the directory, reload a new build without a restart", %{plugins: dir} do
      mod = plugin!(dir, :ket_eh_plugin, 1, 3)
      plugin!(dir, :ket_eh_bad, 99, 1)

      assert {:ok, reports} = ElixirHooks.reload_plugins()

      assert [
               %{app: "ket_eh_bad", status: "error", error: "ket_plugin_api 99" <> _},
               %{
                 app: "ket_eh_plugin",
                 key: "plugin:ket_eh_plugin",
                 status: "loaded",
                 hooks: [%{"id" => "crash.report"}],
                 ext_functions: ["factor"]
               }
             ] = Enum.sort_by(reports, & &1.app)

      assert ElixirHooks.plugins() == reports

      assert {:ok, %{"effects" => [%{"v" => 6}]}} =
               invoke("plugin:ket_eh_plugin", "crash.report", %{"n" => 2})

      assert {:ok, %{"crash.report" => [%{script: "ket_eh_plugin"}]}} =
               ElixirHooks.handlers("plugin:ket_eh_plugin")

      # plugins answer ext.call from any environment
      call = %{env_id: nil, deadline_mono_ms: System.monotonic_time(:millisecond) + 1_000}
      assert {:ok, 3} = Runner.ext_call(call, %{"name" => "factor"})

      ^mod = plugin!(dir, :ket_eh_plugin, 1, 5)
      assert {:ok, _} = ElixirHooks.reload_plugins()

      assert {:ok, %{"effects" => [%{"v" => 10}]}} =
               invoke("plugin:ket_eh_plugin", "crash.report", %{"n" => 2})

      File.rm_rf!(Path.join(dir, "ket_eh_plugin-1.0.0"))
      assert {:ok, [%{status: "error"}]} = ElixirHooks.reload_plugins()

      assert {:error, %{code: :script_unavailable}} =
               invoke("plugin:ket_eh_plugin", "crash.report", %{"n" => 2})

      refute :code.is_loaded(mod)
    end

    test "an app without ket_plugin_api is a library on the code path (M5)", %{plugins: dir} do
      lib = plugin!(dir, :ket_eh_lib, nil, 1)

      assert {:ok, [%{app: "ket_eh_lib", status: "library", key: nil, error: nil}]} =
               ElixirHooks.reload_plugins()

      assert :code.is_loaded(lib)
      assert Enum.any?(:code.get_path(), &(to_string(&1) =~ "ket_eh_lib-1.0.0"))
      refute ElixirHooks.loaded?("plugin:ket_eh_lib")
    end

    test "a loaded plugin deploys as an elixir script's version, stable track only (H1)", %{
      plugins: dir
    } do
      plugin!(dir, :ket_eh_dep, 1, 3)
      assert {:ok, [%{status: "loaded"}]} = ElixirHooks.reload_plugins()

      {:ok, org} = Tenancy.create_org(%{slug: "plg", name: "Plg"})
      {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "plg", name: "Plg"})

      {:ok, s} =
        Store.create_script(%{
          project_id: prj.id,
          slug: "ldap",
          name: "LDAP",
          runtime: :elixir,
          origin: :cli,
          created_by: "mem_x"
        })

      assert {:error, %{code: :not_found}} =
               Store.create_version(s, %{plugin: "ket_eh_nope"}, "mem_x")

      assert {:ok, v} = Store.create_version(s, %{plugin: "ket_eh_dep"}, "mem_x")
      assert v.status == :ready
      assert v.elixir_module == "plugin:ket_eh_dep"
      assert Version.version_key(v, "env_x") == "plugin:ket_eh_dep"
      assert [%{hook_id: "crash.report"}] = Store.hooks(v.id)

      actor = %Actor{kind: :member, id: "mem_x", org_id: org.id}

      assert {:error, %{code: :invalid_input, message: m}} =
               Deployments.deploy_now(actor, %{project_id: prj.id, env_id: nil}, %{
                 script_id: s.id,
                 version_id: v.id,
                 track: :canary
               })

      assert m =~ "stable track only"
    end

    test "no directory configured is unavailable" do
      ElixirHooks.put_plugins_dir(nil)
      assert {:error, %{code: :unavailable}} = ElixirHooks.reload_plugins()
    end
  end
end
