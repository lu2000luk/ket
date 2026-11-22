defmodule Ket.Connectors.HTTPTest do
  # The http connector against a local Bandit server (03 §12.2): base URL joining and escapes, configured / caller /
  # secret headers, GET-and-HEAD-only reads, bodies, caps, timeouts and connectors.test.
  use Ket.RepoCase, async: false

  alias Ket.{Connectors, Ops}
  alias Ket.Test.ConnectorsFixture

  defmodule Upstream do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(%{path_info: ["api", "v1", "echo" | rest]} = conn, _opts) do
      {:ok, body, conn} = read_body(conn)
      conn = fetch_query_params(conn)

      json(conn, 200, %{
        method: conn.method,
        rest: rest,
        query: conn.query_params,
        headers: Map.new(conn.req_headers),
        body: body
      })
    end

    def call(%{path_info: ["api", "v1", "big"]} = conn, _opts),
      do: send_resp(conn, 200, String.duplicate("é", 3 * 1024 * 1024))

    def call(%{path_info: ["api", "v1", "bin"]} = conn, _opts),
      do: send_resp(conn, 200, <<255, 0, 1>>)

    def call(%{path_info: ["api", "v1", "slow"]} = conn, _opts) do
      Process.sleep(2_000)
      send_resp(conn, 200, "late")
    end

    def call(%{path_info: ["api", "v1", "health"]} = conn, _opts), do: send_resp(conn, 204, "")
    def call(%{path_info: ["secret"]} = conn, _opts), do: send_resp(conn, 200, "outside")
    def call(conn, _opts), do: json(conn, 404, %{error: "not found"})

    defp json(conn, status, body),
      do:
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(status, Jason.encode!(body))
  end

  setup do
    c = ConnectorsFixture.tenancy()
    on_exit(ConnectorsFixture.allow_hosts())

    bandit =
      start_supervised!({Bandit, plug: Upstream, port: 0, ip: :loopback, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    {:ok, _} =
      Ops.run("connectors.create", c.admin, %{
        project_id: c.project,
        name: "billing",
        kind: "http"
      })

    Map.put(c, :base, "http://127.0.0.1:#{port}/api/v1")
  end

  defp configure(c, params \\ %{}) do
    Ops.run(
      "connectors.configure",
      c.admin,
      Map.merge(
        %{
          env_id: c.env,
          id: "billing",
          settings: %{"base_url" => c.base, "headers" => %{"accept" => "application/json"}},
          credentials: %{"headers" => %{"x-api-key" => "KEY-SECRET-1"}}
        },
        params
      )
    )
  end

  defp h(c, op, args, opts \\ []),
    do:
      Connectors.query(
        %{org_id: c.org, project_id: c.project, env_id: c.env},
        "billing",
        op,
        %{"args" => args},
        opts
      )

  defp echo(%{body: body}), do: Jason.decode!(body)

  test "GET under the base URL with query and headers; secret headers win", c do
    assert {:ok, %{settings: %{"base_url" => _}, has_credentials: true}} = configure(c)

    assert {:ok,
            %{
              status: 200,
              headers: %{"content-type" => "application/json" <> _},
              truncated: false
            } = r} =
             h(c, "get", [
               "/echo/customers/42",
               %{
                 "query" => %{"expand" => "plan", "ids" => [1, 2]},
                 "headers" => %{"x-api-key" => "mine", "x-trace" => "t1"}
               }
             ])

    e = echo(r)
    assert e["method"] == "GET"
    assert e["rest"] == ["customers", "42"]
    assert e["query"] == %{"expand" => "plan", "ids" => "2"}
    assert e["headers"]["accept"] == "application/json"
    assert e["headers"]["x-trace"] == "t1"
    assert e["headers"]["x-api-key"] == "KEY-SECRET-1"

    # the request(method, path, opts) form and the app API form
    assert {:ok, %{status: 200}} = h(c, "request", ["GET", "echo"])

    assert {:ok, %{status: 200}} =
             Connectors.query(
               %{org_id: c.org, project_id: c.project, env_id: c.env},
               "billing",
               "request",
               %{"method" => "head", "path" => "echo"}
             )

    assert {:ok, %{status: 404}} = h(c, "get", ["missing"])
  end

  test "read access sends GET and HEAD only; writes carry JSON", c do
    {:ok, _} = configure(c)

    assert {:error, %{code: :forbidden, message: "http POST needs write access" <> _}} =
             h(c, "post", ["echo", %{"a" => 1}])

    assert {:error, %{code: :forbidden, details: %{reason: "read_only"}}} =
             h(c, "post", ["echo", %{"a" => 1}], access: :write)

    {:ok, _} = configure(c, %{mode: "read_write"})

    assert {:ok, r} =
             h(c, "post", ["echo", %{"a" => 1}, %{"headers" => %{"x-b" => "2"}}], access: :write)

    e = echo(r)
    assert e["method"] == "POST" and e["body"] == ~s({"a":1})
    assert e["headers"]["content-type"] == "application/json"
    assert e["headers"]["x-b"] == "2"

    assert {:ok, r} = h(c, "request", ["PUT", "echo", %{"body" => "raw"}], access: :write)
    assert %{"method" => "PUT", "body" => "raw"} = echo(r)
    assert {:ok, %{status: 200}} = h(c, "delete", ["echo/1"], access: :write)
  end

  test "the path cannot leave the base URL", c do
    {:ok, _} = configure(c)

    for p <- [
          "../../secret",
          "a/../../secret",
          "%2e%2e/secret",
          "%2E%2E%2Fsecret",
          "http://evil.test/x",
          "//evil.test/x",
          "a?b=1",
          "a#f",
          "a\\b",
          "a//b",
          5
        ] do
      assert {:error, %{code: :invalid_input}} = h(c, "get", [p]), "accepted #{inspect(p)}"
    end

    assert {:error, %{code: :invalid_input}} =
             h(c, "get", ["echo", %{"headers" => %{"host" => "x"}}])

    assert {:error, %{code: :invalid_input}} =
             h(c, "get", ["echo", %{"headers" => %{"x-a" => "1\r\nx-b: 2"}}])

    assert {:error, %{code: :invalid_input}} = h(c, "trace", ["echo"])
  end

  test "bodies: binary, 4 MiB cap, timeouts; credentials as bearer and basic", c do
    {:ok, _} = configure(c)

    assert {:ok, %{body: %{"$base64" => "/wAB"}}} = h(c, "get", ["bin"])

    assert {:ok, %{truncated: true, body: body}} = h(c, "get", ["big"])
    assert byte_size(body) <= 4 * 1024 * 1024 and String.valid?(body)

    assert {:error, %{code: :deadline_exceeded}} = h(c, "get", ["slow", %{"timeoutMs" => 50}])

    {:ok, _} = configure(c, %{credentials: %{"bearer_token" => "tok-1"}})
    assert {:ok, r} = h(c, "get", ["echo"])
    assert echo(r)["headers"]["authorization"] == "Bearer tok-1"
    refute Map.has_key?(echo(r)["headers"], "x-api-key")

    {:ok, _} = configure(c, %{credentials: %{"username" => "u", "password" => "p"}})
    assert {:ok, r} = h(c, "get", ["echo"])
    assert echo(r)["headers"]["authorization"] == "Basic " <> Base.encode64("u:p")
  end

  test "connectors.test, url config and validation", c do
    {:ok, _} = configure(c, %{settings: %{"base_url" => c.base, "health_path" => "health"}})

    assert {:ok, %{ok: true, status: "ok"}} =
             Ops.run("connectors.test", c.admin, %{env_id: c.env, id: "billing"})

    assert {:ok, %{settings: %{"base_url" => base}, username: "u"}} =
             Ops.run("connectors.configure", c.admin, %{
               env_id: c.env,
               id: "billing",
               url: String.replace(c.base, "http://", "http://u:p@")
             })

    assert base == c.base

    assert {:error, %{code: :invalid_input}} =
             configure(c, %{settings: %{"base_url" => c.base <> "?x=1"}})

    assert {:error, %{code: :invalid_input}} =
             configure(c, %{
               settings: %{"base_url" => c.base, "headers" => %{"content-length" => "1"}}
             })

    assert {:error, %{code: :forbidden, details: %{reason: "egress_blocked"}}} =
             configure(c, %{settings: %{"base_url" => "http://169.254.169.254/latest"}})
  end
end
