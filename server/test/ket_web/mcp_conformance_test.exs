defmodule KetWeb.MCPConformanceTest do
  # 07 §4.14, roadmap #108 "MCP conformance harness green": the official MCP TypeScript SDK client
  # (@modelcontextprotocol/client, pinned in packages/cli) drives a real listener over HTTP and through `ket mcp`.
  # Needs `node` and `pnpm i` (CI); excluded without node. KET_MCP_HARNESS / KET_MCP_BRIDGE point at prebuilt
  # bundles when the checkout's node_modules are not usable (a container on a Windows host).
  use Ket.RepoCase, async: false

  alias Ket.Ingest.RateLimit
  alias Ket.{Keys, Tenancy}

  @moduletag :node
  @moduletag timeout: 300_000
  @harness Path.expand("../../../packages/cli/test/mcp-conformance.test.ts", __DIR__)

  test "the MCP SDK client conformance suite passes against a live node" do
    :ets.delete_all_objects(RateLimit.table())
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "Dev",
        kind: :development
      })

    mem = Repo.insert!(%Tenancy.Member{email: "conformance@example.com"})
    Repo.insert!(%Tenancy.Membership{org_id: org.id, member_id: mem.id, role: "owner"})

    {:ok, token, _} =
      Keys.issue(%{
        kind: :pat,
        org_id: org.id,
        member_id: mem.id,
        name: "mcp",
        expires_at: DateTime.add(DateTime.utc_now(), 3600)
      })

    bandit =
      start_supervised!(
        {Bandit,
         plug: {KetWeb.PathDispatch, roles: [:api]}, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    env_vars =
      [
        {"KET_MCP_URL", "http://127.0.0.1:#{port}"},
        {"KET_MCP_TOKEN", token},
        {"KET_MCP_PROJECT_ID", prj.id},
        {"KET_MCP_ENV_ID", env.id}
      ] ++ for(k <- ["KET_MCP_BRIDGE"], v = System.get_env(k), do: {k, v})

    harness = System.get_env("KET_MCP_HARNESS", @harness)
    node = System.find_executable(System.get_env("KET_NODE_BIN", "node"))

    {out, status} =
      System.cmd(node, ["--test", "--test-reporter=spec", harness],
        env: env_vars,
        stderr_to_stdout: true
      )

    assert status == 0, out
    # without KET_MCP_URL the harness skips every case: make sure it really ran
    [_, passed] = Regex.run(~r/pass (\d+)/, out)
    assert String.to_integer(passed) >= 20, out
  end
end
