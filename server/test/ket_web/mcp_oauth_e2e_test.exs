defmodule KetWeb.MCPOAuthE2ETest do
  # 07 §4.14, roadmap #109 "OAuth flow works with a real MCP client": the official MCP TypeScript SDK client
  # (@modelcontextprotocol/client, pinned in packages/cli) discovers the authorization server from a 401, registers
  # (DCR), runs authorization code + PKCE through the consent endpoints, calls tools, steps up for a write scope,
  # confirms a gated call through form elicitation (MRTR), refreshes with rotation and sees reuse detection.
  # Needs `node`; KET_MCP_OAUTH_HARNESS points at a prebuilt bundle when the checkout's node_modules are not usable.
  use Ket.RepoCase, async: false

  alias Ket.{Accounts, Tenancy}
  alias Ket.Ingest.RateLimit

  @moduletag :node
  @moduletag timeout: 300_000
  @harness Path.expand("../../../packages/cli/test/mcp-oauth.test.ts", __DIR__)
  @pw "correct horse battery staple"

  test "the MCP SDK client completes the OAuth 2.1 flow against a live node" do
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

    m =
      Repo.insert!(%Tenancy.Member{
        email: "oauth-e2e@example.com",
        name: "E2E",
        password_hash: Argon2.hash_pwd_salt(@pw)
      })

    Repo.insert!(%Tenancy.Membership{org_id: org.id, member_id: m.id, role: "owner"})
    {:ok, session, _, _} = Accounts.login(m.email, @pw, %{ip: nil, user_agent: nil})

    bandit =
      start_supervised!(
        {Bandit,
         plug: {KetWeb.PathDispatch, roles: [:api]}, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    env_vars = [
      {"KET_MCP_URL", "http://127.0.0.1:#{port}"},
      {"KET_OAUTH_SESSION", session},
      {"KET_OAUTH_CSRF", Accounts.csrf_token(session)},
      {"KET_MCP_PROJECT_ID", prj.id},
      {"KET_MCP_ENV_ID", env.id}
    ]

    harness = System.get_env("KET_MCP_OAUTH_HARNESS", @harness)
    node = System.find_executable(System.get_env("KET_NODE_BIN", "node"))

    {out, status} =
      System.cmd(node, ["--test", "--test-reporter=spec", harness],
        env: env_vars,
        stderr_to_stdout: true
      )

    assert status == 0, out
    [_, passed] = Regex.run(~r/pass (\d+)/, out)
    assert String.to_integer(passed) >= 4, out
    assert Tenancy.get_environment(env.id).name == "Dev (confirmed)"
  end
end
