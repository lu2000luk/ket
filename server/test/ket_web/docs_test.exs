defmodule KetWeb.DocsTest do
  # 30 §13.2 (#609): `/docs` through `KetWeb.PathDispatch`, unset (the bundled tree's raw markdown, llms files, ETags)
  # and with KET_DOCS_UPSTREAM pointing at a fake docs container (Bandit on port 0). Boot env and app env: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias KetWeb.PathDispatch

  @moduletag :tmp_dir

  defmodule Upstream do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(%{path_info: ["docs", "echo"]} = conn, _) do
      {:ok, body, conn} = read_body(conn)

      conn
      |> put_resp_header("set-cookie", "site=1")
      |> put_resp_header("x-upstream", "1")
      |> put_resp_content_type("application/json")
      |> send_resp(
        200,
        Jason.encode!(%{
          method: conn.method,
          path: conn.request_path,
          query: conn.query_string,
          body: body,
          headers: Map.new(conn.req_headers)
        })
      )
    end

    def call(%{path_info: ["docs", "stream"]} = conn, _) do
      conn = send_chunked(conn, 200)
      Enum.reduce(["one ", "two ", "three"], conn, fn c, conn -> elem(chunk(conn, c), 1) end)
    end

    # steady but slow: each gap is under the idle timeout, the whole answer is over it
    def call(%{path_info: ["docs", "slow"]} = conn, _) do
      conn = send_chunked(conn, 200)

      Enum.reduce(["a", "b", "c", "d"], conn, fn c, conn ->
        receive do
          :never -> :ok
        after
          150 -> :ok
        end

        elem(chunk(conn, c), 1)
      end)
    end

    def call(%{path_info: ["docs" | rest]} = conn, _) do
      cond do
        "boom" in rest or "boom.md" in rest ->
          send_resp(conn, 503, "down")

        Enum.any?(rest, &String.starts_with?(&1, "hang")) ->
          receive do
            :never -> :ok
          after
            1_000 -> :ok
          end

          send_resp(conn, 200, "late")

        true ->
          send_resp(conn, 200, "UPSTREAM " <> conn.request_path)
      end
    end
  end

  setup %{tmp_dir: tmp} do
    for {path, text} <- [
          {"README.md", "# Ket docs\n\nStart here.\n"},
          {"guides/README.md", "# Guides\n"},
          {"guides/quick.md", "# Quickstart\n\n## Install\n\nRun it.\n"},
          {"guides/boom.md", "# Boom\n\nbundled boom\n"},
          {"guides/hang.md", "# Hang\n\nbundled hang\n"},
          {"hosting/docker.md", "# Docker\n"},
          {"reference/api/flags/flags.list.md", "# flags.list\n"},
          {"plan/secret.md", "# never served\n"}
        ] do
      File.mkdir_p!(Path.dirname(Path.join(tmp, path)))
      File.write!(Path.join(tmp, path), text)
    end

    boot = Application.get_env(:ket, :boot)
    Application.put_env(:ket, Ket.Docs, root: tmp)

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      Application.delete_env(:ket, Ket.Docs)
      Application.delete_env(:ket, KetWeb.Docs)
    end)

    %{boot: boot}
  end

  defp upstream(%{boot: boot}, url \\ nil) do
    url =
      url ||
        (
          srv =
            start_supervised!(
              {Bandit,
               plug: Upstream,
               port: 0,
               ip: :loopback,
               startup_log: false,
               thousand_island_options: [shutdown_timeout: 100]}
            )

          {:ok, {_, port}} = ThousandIsland.listener_info(srv)
          "http://127.0.0.1:#{port}/"
        )

    Application.put_env(:ket, :boot, Keyword.put(boot, :docs_upstream, url))
  end

  defp req(method, path, headers \\ [], body \\ nil, roles \\ []) do
    headers
    |> Enum.reduce(conn(method, path, body), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> PathDispatch.call(PathDispatch.init(roles: roles[:roles]))
  end

  defp header(conn, name), do: conn |> get_resp_header(name) |> List.first()

  describe "unset: the bundled tree" do
    test "serves every bundled page as markdown with an ETag and 304", _ do
      for path <- [
            "README.md",
            "guides/quick.md",
            "hosting/docker.md",
            "reference/api/flags/flags.list.md"
          ] do
        conn = req(:get, "/docs/" <> path)
        assert conn.status == 200, path
        assert header(conn, "content-type") == "text/markdown; charset=utf-8"
        assert header(conn, "cache-control") == "public, max-age=300"
        assert {:ok, conn.resp_body} == Ket.Docs.read(path)
        etag = header(conn, "etag")
        assert etag =~ ~r/\A"[A-Za-z0-9_-]+"\z/

        cached = req(:get, "/docs/" <> path, [{"if-none-match", ~s("x", #{etag})}])
        assert cached.status == 304
        assert cached.resp_body == ""
        assert header(cached, "etag") == etag
      end

      assert req(:head, "/docs/guides/quick.md").status == 200
    end

    test "every page of the real bundled tree answers", _ do
      Application.delete_env(:ket, Ket.Docs)
      files = Ket.Docs.files()
      assert files != []

      for {path, _} <- files do
        conn = req(:get, "/docs/" <> path)
        assert conn.status == 200, path
        assert header(conn, "etag"), path
      end
    end

    test "a path without .md redirects; folders and /docs go to their README", _ do
      assert %{status: 301} = conn = req(:get, "/docs/guides/quick")
      assert header(conn, "location") == "/docs/guides/quick.md"
      assert header(req(:get, "/docs/guides"), "location") == "/docs/guides/README.md"
      assert header(req(:get, "/docs/guides/"), "location") == "/docs/guides/README.md"
      assert header(req(:get, "/docs"), "location") == "/docs/README.md"
      assert req(:get, "/docs/hosting").status == 404
      assert req(:get, "/docs/nope").status == 404
    end

    test "plan files, traversal and missing pages are 404; writes are 405", _ do
      assert req(:get, "/docs/plan/secret.md").status == 404
      assert req(:get, "/docs/guides/../plan/secret.md").status == 404
      assert req(:get, "/docs/nope.md").status == 404
      assert %{status: 405} = conn = req(:post, "/docs/guides/quick.md", [], "x")
      assert header(conn, "allow") == "GET, HEAD"
    end

    test "llms.txt and llms-full.txt, whole and per section", _ do
      for path <- ["/llms.txt", "/docs/llms.txt"] do
        conn = req(:get, path)
        assert conn.status == 200
        assert header(conn, "content-type") == "text/plain; charset=utf-8"
        assert conn.resp_body =~ "# Ket"
        # absolute: the root /llms.txt must not resolve links against `/`
        assert conn.resp_body =~ "](/docs/guides/quick.md)"
      end

      full = req(:get, "/llms-full.txt")
      assert full.status == 200
      assert full.resp_body =~ "<!-- source: guides/quick.md -->"
      assert full.resp_body =~ "Run it."
      refute full.resp_body =~ "flags.list"
      refute full.resp_body =~ "never served"
      assert req(:get, "/docs/llms-full.txt").resp_body == full.resp_body

      section = req(:get, "/docs/guides/llms-full.txt")
      assert section.status == 200
      assert section.resp_body =~ "Run it."
      refute section.resp_body =~ "# Docker"
      assert req(:get, "/docs/nope/llms-full.txt").status == 404
    end

    test "a bundled llms-full.txt wins over the generated one", %{tmp_dir: tmp} do
      # before the first request: the index of a root is built once
      File.write!(Path.join(tmp, "llms-full.txt"), "bundled full\n")
      assert req(:get, "/llms-full.txt").resp_body == "bundled full\n"
    end

    test "only nodes with the api role answer", _ do
      assert req(:get, "/docs/README.md", [], nil, roles: [:edge]).status == 421
      assert req(:get, "/llms.txt", [], nil, roles: [:edge]).status == 421
    end
  end

  describe "KET_DOCS_UPSTREAM set" do
    test "streams GET with the query, strips cookies and Authorization, adds forwarding headers",
         ctx do
      upstream(ctx)

      conn =
        req(:get, "/docs/echo?q=1", [
          {"cookie", "ket_session=secret"},
          {"authorization", "Bearer ket_sk_secret"},
          {"x-api-key", "ket_sk_a"},
          {"x-goog-api-key", "ket_sk_b"},
          {"x-ket-key", "ket_sk_c"},
          {"x-ket-csrf", "csrf"},
          {"accept", "text/markdown"}
        ])

      assert conn.status == 200
      assert conn.state == :chunked
      assert header(conn, "x-upstream") == "1"
      assert header(conn, "set-cookie") == nil
      assert header(conn, "x-request-id") =~ "req_"

      seen = Jason.decode!(conn.resp_body)
      assert seen["method"] == "GET"
      assert seen["path"] == "/docs/echo"
      assert seen["query"] == "q=1"
      h = seen["headers"]
      refute Map.has_key?(h, "cookie")
      refute Map.has_key?(h, "authorization")
      for k <- ~w(x-api-key x-goog-api-key x-ket-key x-ket-csrf), do: refute(Map.has_key?(h, k))
      assert h["accept"] == "text/markdown"
      assert h["x-forwarded-for"] == "127.0.0.1"
      assert h["x-forwarded-proto"] == "http"
      assert h["x-forwarded-host"] == "www.example.com"
      assert h["x-request-id"] =~ "req_"
    end

    test "streams a chunked answer through", ctx do
      upstream(ctx)
      conn = req(:get, "/docs/stream")
      assert conn.status == 200
      assert conn.resp_body == "one two three"
    end

    test "HEAD answers without a body", ctx do
      upstream(ctx)
      conn = req(:head, "/docs/echo")
      assert conn.status == 200
      assert conn.resp_body == ""
    end

    test "POST only on /docs/mcp, with the body; other methods are 405", ctx do
      upstream(ctx)
      body = ~s({"jsonrpc":"2.0","id":1,"method":"tools/list"})

      conn = req(:post, "/docs/mcp", [{"content-type", "application/json"}], body)
      assert conn.status == 200
      assert conn.resp_body =~ "UPSTREAM /docs/mcp"

      assert %{status: 405} = conn = req(:post, "/docs/echo", [], body)
      assert header(conn, "allow") == "GET, HEAD"
      assert %{status: 405} = conn = req(:put, "/docs/mcp", [], body)
      assert header(conn, "allow") == "GET, HEAD, POST"
      assert req(:delete, "/docs/guides/quick.md").status == 405
    end

    test "request bodies over 1 MB are refused", ctx do
      upstream(ctx)
      big = :binary.copy("a", 1_048_577)
      assert %{status: 413} = req(:post, "/docs/mcp", [], big)

      assert %{status: 413} =
               req(:post, "/docs/mcp", [{"content-length", "2000000"}], "{}")

      assert %{status: 200} = req(:post, "/docs/mcp", [], :binary.copy("a", 1_048_576))
    end

    test "a failed upstream falls back to the bundled .md, else 502 with the twin", ctx do
      upstream(ctx)

      conn = req(:get, "/docs/guides/boom.md")
      assert conn.status == 200
      assert conn.resp_body =~ "bundled boom"
      assert header(conn, "x-ket-docs-fallback") == "bundled"
      assert header(conn, "etag")

      conn = req(:get, "/docs/guides/boom")
      assert conn.status == 502
      body = Jason.decode!(conn.resp_body)
      assert body["code"] == "upstream_error"
      assert body["details"]["markdown"] == "/docs/guides/boom.md"
    end

    test "timeouts fall back like failures", ctx do
      upstream(ctx)
      Application.put_env(:ket, KetWeb.Docs, timeout: 150)

      assert %{status: 200, resp_body: "# Hang" <> _} = req(:get, "/docs/guides/hang.md")
      assert %{status: 502} = req(:get, "/docs/hang")
    end

    test "the timeout is idle, not total: a slow steady answer is not cut", ctx do
      upstream(ctx)
      Application.put_env(:ket, KetWeb.Docs, timeout: 400)
      assert %{status: 200, resp_body: "abcd"} = req(:get, "/docs/slow")
    end

    test "dot segments, also percent-encoded, are 404 and never forwarded", ctx do
      upstream(ctx)

      for path <- [
            "/docs/%2e%2e/%2e%2e/admin",
            "/docs/%2E%2E/x",
            "/docs/a/%2e/b",
            "/docs/..%2fadmin"
          ] do
        assert %{status: 404} = req(:get, path), path
      end

      assert %{status: 200} = req(:get, "/docs/a..b.md")
    end

    test "an unreachable upstream falls back", ctx do
      {:ok, sock} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(sock)
      :gen_tcp.close(sock)
      upstream(ctx, "http://127.0.0.1:#{port}")

      assert %{status: 200} = req(:get, "/docs/guides/quick.md")
      assert %{status: 502} = req(:get, "/docs/guides/quick")
    end

    test "the root llms files are never proxied", ctx do
      upstream(ctx)
      assert req(:get, "/llms.txt").resp_body =~ "# Ket"
      assert req(:get, "/llms-full.txt").resp_body =~ "Run it."
      assert req(:get, "/docs/llms.txt").resp_body == "UPSTREAM /docs/llms.txt"
    end
  end
end
