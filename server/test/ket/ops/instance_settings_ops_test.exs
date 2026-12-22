defmodule Ket.Ops.InstanceSettingsOpsTest do
  # Instance settings (Ket.Config.Instance), the plugin_files.* Ops and instance.restart. Node-global app env and
  # OS env: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Config, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Config.Instance
  alias Ket.Messaging.AudienceLists
  alias Ket.Scripts.ElixirHooks
  alias Ket.Tenancy.{Member, Membership}

  @moduletag :tmp_dir

  setup do
    boot = Application.get_env(:ket, :boot)
    ingest = Application.get_env(:ket, :ingest)

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      Application.put_env(:ket, :ingest, ingest)
      System.delete_env("KET_WORKERD_PROCS")
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})

    member = fn email, role ->
      m = Repo.insert!(%Member{email: email})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: role})
      %Actor{kind: :member, id: m.id, org_id: org.id}
    end

    %{org: org.id, owner: member.("o@b.c", "owner"), plain: member.("p@b.c", "member")}
  end

  defp put_boot(kv),
    do: Application.put_env(:ket, :boot, Keyword.merge(Application.get_env(:ket, :boot, []), kv))

  defp setting(view, key), do: Enum.find(view.settings, &(&1.key == key))

  test "the dashboard gates: off by default, restart follows the upload flag unless set" do
    flags = fn env ->
      {:ok, c} = Config.from_env(env)
      {c[:allow_dashboard_upload_elixir_plugins], c[:allow_dashboard_restart]}
    end

    up = "KET_ALLOW_DASHBOARD_UPLOAD_ELIXIR_PLUGINS"
    re = "KET_ALLOW_DASHBOARD_RESTART"
    assert flags.(%{}) == {false, false}
    assert flags.(%{up => "true"}) == {true, true}
    assert flags.(%{up => "true", re => "false"}) == {true, false}
    assert flags.(%{re => "true"}) == {false, true}

    assert {:error, "KET_ALLOW_DASHBOARD_RESTART: expected true or false, got \"yes\""} =
             Config.from_env(%{re => "yes"})
  end

  test "stored values parse like their env var, with the same one-line errors" do
    assert {:ok, 4} = Config.parse_setting(:workerd_procs, "4")
    assert {:ok, :docs_only} = Config.parse_setting(:mcp_profile, "docs-only")

    assert {:ok, ["10.0.0.0/8", "::1"]} =
             Config.parse_setting(:ingest_trusted_proxies, "10.0.0.0/8, ::1")

    assert {:error, "KET_WORKERD_PROCS: expected a positive integer, got \"0\""} =
             Config.parse_setting(:workerd_procs, "0")

    assert {:error,
            "KET_PUBLIC_URL: expected a URL like scheme://host[:port]/path (value not shown)"} =
             Config.parse_setting(:public_url, "nope")
  end

  test "precedence: env, then the stored value, then the default; live in :boot and :ingest", c do
    put_boot(workerd_procs: 1, scripts_allow_http: false, ingest_trusted_proxies: [])

    assert {:ok, v} = Ops.run("instance_settings.get", c.owner, %{"org_id" => c.org})

    assert %{source: "default", value: 1, default: 1, restart: true, type: "integer"} =
             setting(v, "workerd_procs")

    assert %{restart: false, type: "bool"} = setting(v, "scripts_allow_http")

    assert {:ok, v} =
             Ops.run("instance_settings.update", c.owner, %{
               "org_id" => c.org,
               "workerd_procs" => 4,
               "scripts_allow_http" => true,
               "ingest_trusted_proxies" => ["10.0.0.0/8"],
               "mcp_profile" => "docs-only"
             })

    assert %{source: "instance", value: 4} = setting(v, "workerd_procs")
    assert %{value: "docs-only"} = setting(v, "mcp_profile")
    boot = Application.get_env(:ket, :boot)

    assert boot[:workerd_procs] == 4 and boot[:scripts_allow_http] and
             boot[:mcp_profile] == :docs_only

    assert Application.get_env(:ket, :ingest)[:trusted_proxies] == ["10.0.0.0/8"]
    assert Repo.exists?(from(e in Entry, where: e.op == "instance_settings.update"))

    # a boot load merges the stored values
    put_boot(workerd_procs: 1)
    assert :ignore = Instance.load()
    assert Application.get_env(:ket, :boot)[:workerd_procs] == 4

    # null clears back to the default
    assert {:ok, v} =
             Ops.run("instance_settings.update", c.owner, %{
               "org_id" => c.org,
               "workerd_procs" => nil
             })

    assert %{source: "default", value: 1} = setting(v, "workerd_procs")

    # a set env var wins: shown as env, updates refused, a boot load keeps it
    assert {:ok, _} = Instance.update(%{workerd_procs: 6})
    System.put_env("KET_WORKERD_PROCS", "3")
    put_boot(workerd_procs: 3)
    assert :ignore = Instance.load()
    assert Application.get_env(:ket, :boot)[:workerd_procs] == 3
    assert {:ok, v} = Ops.run("instance_settings.get", c.owner, %{"org_id" => c.org})
    assert %{source: "env", value: 3} = setting(v, "workerd_procs")

    assert {:error,
            %{code: :invalid_input, message: "KET_WORKERD_PROCS: set in the environment" <> _}} =
             Ops.run("instance_settings.update", c.owner, %{
               "org_id" => c.org,
               "workerd_procs" => 5
             })
  end

  test "updates are validated and instance-admin only", c do
    assert {:error, %{code: :invalid_input, message: "KET_ESM_URL: expected a URL" <> _}} =
             Ops.run("instance_settings.update", c.owner, %{
               "org_id" => c.org,
               "esm_url" => "nope"
             })

    assert {:error, %{code: :forbidden}} =
             Ops.run("instance_settings.update", c.plain, %{
               "org_id" => c.org,
               "workerd_procs" => 2
             })

    refute Repo.exists?(from(s in "instance_settings", select: s.key))
  end

  test "instance.restart: refused unless KET_ALLOW_DASHBOARD_RESTART", c do
    put_boot(allow_dashboard_restart: false)

    assert {:error,
            %{code: :unavailable, message: "restarting from the dashboard is turned off" <> _}} =
             Ops.run("instance.restart", c.owner, %{"org_id" => c.org},
               restart: fn _ -> flunk("restarted") end
             )

    put_boot(allow_dashboard_restart: true)
    me = self()

    assert {:ok, %{nodes: [_ | _]}} =
             Ops.run("instance.restart", c.owner, %{"org_id" => c.org},
               restart: &send(me, {:restart, &1})
             )

    assert_received {:restart, [n | _]} when n == node()

    assert {:ok, %{restart_allowed: true}} =
             Ops.run("instance_settings.get", c.owner, %{"org_id" => c.org})
  end

  test "a bounded number refuses values outside its range and is live once stored", c do
    assert {:error, "KET_SESSION_TTL_DAYS: expected an integer from 1 to 365, got \"0\""} =
             Config.parse_setting(:session_ttl_days, "0")

    assert {:error, _} = Config.from_env(%{"KET_QUERY_TIMEOUT_S" => "601"})
    assert Ket.Accounts.session_ttl_s() == 14 * 86_400

    update = &Ops.run("instance_settings.update", c.owner, Map.put(&1, "org_id", c.org))
    assert {:error, %{code: :invalid_input}} = update.(%{"session_ttl_days" => 366})
    assert {:ok, view} = update.(%{"session_ttl_days" => 2, "upload_max_mb" => 1})

    assert %{value: 2, min: 1, max: 365, unit: "days", restart: false} =
             setting(view, "session_ttl_days")

    assert Ket.Accounts.session_ttl_s() == 2 * 86_400
    assert AudienceLists.max_bytes() == 1_048_576
  end

  test "plugin_files.*: gated, confined to KET_PLUGINS_DIR, .ex/.exs only", c do
    run = fn name, input -> Ops.run(name, c.owner, Map.put(input, "org_id", c.org)) end
    dir = Path.join(c.tmp_dir, "plugins")
    File.mkdir_p!(dir)
    ElixirHooks.put_plugins_dir(dir)
    on_exit(fn -> ElixirHooks.put_plugins_dir(nil) end)

    put_boot(allow_dashboard_upload_elixir_plugins: false)
    assert {:error, %{code: :unavailable}} = run.("plugin_files.list", %{})
    assert {:ok, %{files_editable: false}} = run.("plugins.list", %{})

    put_boot(allow_dashboard_upload_elixir_plugins: true)
    assert {:ok, %{files_editable: true}} = run.("plugins.list", %{})

    assert {:ok, %{path: "a/lib/a.ex", size: 4}} =
             run.("plugin_files.put", %{"path" => "a/lib/a.ex", "content" => "x=1\n"})

    assert {:ok, %{files: [%{path: "a/lib/a.ex"}]}} = run.("plugin_files.list", %{})
    assert {:ok, %{content: "x=1\n"}} = run.("plugin_files.get", %{"path" => "a/lib/a.ex"})

    for bad <- ["../x.ex", "/etc/x.ex", "a/../../x.ex", "a/x.txt", "a//x.ex", ".hidden.ex", "a/b"] do
      assert {:error, %{code: :invalid_input}} =
               run.("plugin_files.put", %{"path" => bad, "content" => ""}),
             bad
    end

    # a symlink inside the directory may not lead out of it
    outside = Path.join(c.tmp_dir, "outside")
    File.mkdir_p!(outside)
    :ok = File.ln_s(outside, Path.join(dir, "link"))

    assert {:error, %{code: :invalid_input}} =
             run.("plugin_files.put", %{"path" => "link/x.ex", "content" => ""})

    assert File.ls!(outside) == []

    big = String.duplicate("a", 1_048_577)

    assert {:error, %{code: :payload_too_large}} =
             run.("plugin_files.put", %{"path" => "b.ex", "content" => big})

    assert {:ok, %{path: "a/b.exs"}} =
             run.("plugin_files.rename", %{"path" => "a/lib/a.ex", "to" => "a/b.exs"})

    assert {:ok, _} = run.("plugin_files.put", %{"path" => "c.ex", "content" => ""})

    assert {:error, %{code: :conflict}} =
             run.("plugin_files.rename", %{"path" => "c.ex", "to" => "a/b.exs"})

    assert {:error, %{code: :not_found}} = run.("plugin_files.get", %{"path" => "a/lib/a.ex"})
    assert {:ok, %{path: "a/b.exs"}} = run.("plugin_files.delete", %{"path" => "a/b.exs"})
    assert {:ok, %{files: [%{path: "c.ex"}]}} = run.("plugin_files.list", %{})
    assert Repo.exists?(from(e in Entry, where: e.op == "plugin_files.delete"))

    assert {:error, %{code: :forbidden}} =
             Ops.run("plugin_files.list", c.plain, %{"org_id" => c.org})
  end
end
