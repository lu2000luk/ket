defmodule Ket.Messaging.BeforeSendTest do
  # Step 8 of the send pipeline (05 §11.3): `messaging.beforeSend` through a deployed Elixir hook: `setVar` merges
  # into the delivery's vars, `cancel` suppresses with reason hook_cancel. The loader is node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.Messaging.{Connections, Delivery, Send}
  alias Ket.Scripts.Bridge.Registry, as: BridgeRegistry
  alias Ket.Scripts.{Dispatch, ElixirHooks}
  alias Ket.Scripts.ElixirHooks.Loader
  alias Ket.Test.ConnectorsFixture

  @moduletag :tmp_dir

  @hook """
  defmodule Hooks do
    use Ket.Hooks

    @impl true
    def hooks, do: [{"messaging.beforeSend", []}]

    @impl true
    def capabilities, do: []

    @impl true
    def handle("messaging.beforeSend", ctx, _api) do
      vars = ctx["vars"] || %{}

      if vars["vip"] == false,
        do: {:ok, nil, [%{"t" => "messaging.cancel", "reason" => "not a vip"}]},
        else: {:ok, nil, [%{"t" => "messaging.set_var", "key" => "greeting", "value" => "Hi " <> (vars["name"] || "")}]}
    end
  end
  """

  setup %{tmp_dir: dir} do
    storage = Application.get_env(:ket, Ket.Storage)
    Application.put_env(:ket, Ket.Storage, root: Path.join(dir, "objects"))

    on_exit(fn ->
      if storage,
        do: Application.put_env(:ket, Ket.Storage, storage),
        else: Application.delete_env(:ket, Ket.Storage)

      for e <- Loader.entries(), e.kind == :version, do: Loader.unload(e.key)
    end)

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    if :ets.whereis(:ket_bridge_calls) == :undefined, do: start_supervised!(BridgeRegistry)
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 4})

    c = ConnectorsFixture.tenancy()
    target = %{org_id: c.org, project_id: c.project, env_id: c.env}

    {:ok, _} =
      Connections.connect(target, %{
        provider: "discord",
        name: "d",
        config: %{},
        secrets: %{"url" => "https://discord.example.com/api/webhooks/1/x"}
      })

    {:ok, v} =
      ElixirHooks.create(
        %{target | env_id: nil},
        %{slug: "gate", files: %{"hooks.ex" => @hook}},
        "mem_t"
      )

    {:ok, _} = ElixirHooks.load(c.project, v.id)
    {:ok, hooks} = ElixirHooks.handlers(v.id, %{deployment_id: "dpl_gate"}, script: "gate")

    :ok =
      Dispatch.install(c.env, %{version: 1, project_id: c.project, org_id: c.org, hooks: hooks})

    Map.put(c, :user, Ket.ID.derive_user(c.env, :app_user, "u1"))
  end

  defp deliver(c, vars) do
    Send.deliver(%Send{
      env_id: c.env,
      user_id: c.user,
      channel: "discord",
      category: "transactional",
      profile: %{props: %{}},
      message: %{"subject" => "S", "text" => "T"},
      # no template: a template_key must name a stored or repo template since #211
      vars: vars
    })
  end

  test "setVar merges into the delivery's vars", c do
    assert {:ok, %{status: "queued", delivery_id: id}} = deliver(c, %{"name" => "Ada"})
    assert %{"greeting" => "Hi Ada", "name" => "Ada"} = Repo.get!(Delivery, id).message["vars"]
  end

  test "cancel suppresses with hook_cancel", c do
    assert {:ok, %{status: "suppressed", reason: "hook_cancel", delivery_id: id}} =
             deliver(c, %{"vip" => false})

    assert Repo.get!(Delivery, id).message == nil
  end
end
