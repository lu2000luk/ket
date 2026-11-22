Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIMultimodalTest do
  # Multimodal chat inputs over a real listener against bench/mock-provider (04 §25.5, #170): a target whose catalog
  # row has no file input refuses documents in strict mode (naming the file-parser plugin) and gets them parsed to
  # text in lenient mode, translated or on passthrough. Shares the AI snapshot: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Keys, Tenancy}
  alias Ket.AI.{Catalog, Providers}

  @pdf Path.expand("../fixtures/ai/plugins/hello.pdf", __DIR__)

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    mock = start_supervised!({KetMock.Provider, notify: self()})
    up = "http://127.0.0.1:#{KetMock.Provider.port(mock)}"

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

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

    {:ok, %{row: row}} =
      Providers.create(
        %{org_id: org.id, project_id: prj.id},
        %{slug: "oai", api_type: :openai, base_url: up <> "/v1", api_key: "up-oai"},
        "t"
      )

    {:ok, _} = Providers.set_direct(env.id, row.id, "gpt-mock", true, :cancel)
    # the catalog row says: no file input
    {:ok, _} =
      Catalog.override(prj.id, row.id, "gpt-mock", %{
        "kind" => "chat",
        "capabilities" => ["tools"]
      })

    %{port: port, sk: sk}
  end

  defp request(c, path, body, headers) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        "POST",
        path,
        [{"content-type", "application/json"}, {"authorization", "Bearer " <> c.sk} | headers],
        JSON.encode!(body)
      )

    collect(conn, ref, %{status: nil, body: ""})
  end

  defp collect(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 10_000)

    {acc, done} =
      Enum.reduce(responses, {acc, false}, fn
        {:status, ^ref, s}, {a, d} -> {%{a | status: s}, d}
        {:data, ^ref, b}, {a, d} -> {%{a | body: a.body <> b}, d}
        {:done, ^ref}, {a, _} -> {a, true}
        _, x -> x
      end)

    if done do
      Mint.HTTP.close(conn)
      acc
    else
      collect(conn, ref, acc)
    end
  end

  defp upstream do
    assert_receive {:mock_request, r}, 5_000
    r
  end

  defp an_body do
    %{
      "model" => "oai/gpt-mock",
      "max_tokens" => 64,
      "messages" => [
        %{
          "role" => "user",
          "content" => [
            %{
              "type" => "document",
              "title" => "hello.pdf",
              "source" => %{
                "type" => "base64",
                "media_type" => "application/pdf",
                "data" => Base.encode64(File.read!(@pdf))
              }
            },
            %{"type" => "text", "text" => "summarize"}
          ]
        }
      ]
    }
  end

  test "strict: a document for a target without file input is 400 naming the file-parser plugin",
       c do
    r = request(c, "/ai/v1/messages", an_body(), [])
    assert r.status == 400, r.body
    assert r.body =~ "unsupported_feature" or r.body =~ "invalid_request_error"
    assert r.body =~ "file-parser"
    refute_received {:mock_request, _}
  end

  test "lenient: documents are parsed to text first, translated and on passthrough", c do
    lenient = [{"ket-translation", "lenient"}]

    r = request(c, "/ai/v1/messages", an_body(), lenient)
    assert r.status == 200, r.body
    u = upstream()
    assert u.body =~ "Hello Ket PDF"
    assert u.body =~ "[hello.pdf]"
    refute u.body =~ "file_data"

    oa = %{
      "model" => "oai/gpt-mock",
      "messages" => [
        %{
          "role" => "user",
          "content" => [
            %{"type" => "text", "text" => "summarize"},
            %{
              "type" => "file",
              "file" => %{
                "filename" => "hello.pdf",
                "file_data" => "data:application/pdf;base64," <> Base.encode64(File.read!(@pdf))
              }
            }
          ]
        }
      ]
    }

    r = request(c, "/ai/v1/chat/completions", oa, lenient)
    assert r.status == 200, r.body
    u = upstream()
    assert u.body =~ "Hello Ket PDF"
    refute u.body =~ "file_data"
  end

  test "lenient without a document: no file-parser fallback, an undecodable passthrough part goes as is",
       c do
    oa = %{
      "model" => "oai/gpt-mock",
      "messages" => [
        %{"role" => "user", "content" => [%{"type" => "provider_special", "x" => 1}]}
      ]
    }

    r = request(c, "/ai/v1/chat/completions", oa, [{"ket-translation", "lenient"}])
    assert r.status == 200, r.body
    assert upstream().body =~ "provider_special"
  end
end
