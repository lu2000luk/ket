defmodule KetWeb.AIProxyIdentityTest do
  # Review #79: a vk caller's app user comes only from a verified ket-user-token; client metadata is bounded.
  use Ket.RepoCase, async: true

  alias Ket.Fixtures.UserToken
  alias Ket.Tenancy
  alias KetWeb.AI.Proxy

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "D",
        kind: :development
      })

    %{env: env}
  end

  defp conn(headers),
    do:
      Enum.reduce(headers, Plug.Test.conn(:post, "/"), fn {k, v}, c ->
        Plug.Conn.put_req_header(c, k, v)
      end)

  test "vk ignores ket-user-id and body user fields; a valid ket-user-token names the user", %{
    env: env
  } do
    vk = %{kind: :vk, env_id: env.id}
    body = %{"user" => "victim", "metadata" => %{"user_id" => "victim"}}

    assert Proxy.app_user_id(conn([{"ket-user-id", "victim"}]), vk, body) == nil
    assert Proxy.app_user_id(conn([{"ket-user-token", "garbage"}]), vk, body) == nil

    token = UserToken.mint(env, "alice")

    assert Proxy.app_user_id(
             conn([{"ket-user-token", token}, {"ket-user-id", "victim"}]),
             vk,
             body
           ) ==
             "alice"

    # sk callers are trusted
    sk = %{kind: :sk, env_id: env.id}
    assert Proxy.app_user_id(conn([{"ket-user-id", "bob"}]), sk, body) == "bob"
    assert Proxy.app_user_id(conn([]), sk, body) == "victim"
  end

  test "metadata properties are bounded like the header" do
    big = String.duplicate("x", 257)

    meta = %{
      "ok" => "v",
      "long" => big,
      String.duplicate("k", 65) => "v",
      "huge_int" => 10 ** 30,
      "n" => 1,
      "nested" => %{"a" => 1}
    }

    assert Proxy.properties(nil, meta) == %{"ok" => "v", "n" => 1}

    many = for i <- 1..64, into: %{}, do: {"k#{i}", String.duplicate("v", 200)}
    props = Proxy.properties(nil, many)
    assert map_size(props) < 64
    assert byte_size(JSON.encode!(props)) <= 4096
  end
end
