defmodule KetWeb.PathDispatch do
  @moduledoc """
  The public listener's first plug (01 §2.3, OD-86): routes by path prefix before any session, CSRF or parser plug.

  `/i/ /f/ /c/ /ofrep/` go to `KetWeb.Edge.Router`; `/ai/` and everything else answer a 404 `Ket.Error` until
  `KetWeb.AI.Router` and `KetWeb.Endpoint` exist, except the live tail stream `GET
  /api/v1/environments/:env_id/events/tail` (`KetWeb.EventsTail`), presigned object downloads `GET /api/v1/objects/<token>` (`KetWeb.Objects`), dashboard sign-in and bootstrap
  `/api/v1/instance`, `/api/v1/session*`, `/api/v1/me*` (`KetWeb.Session`) and git smart HTTP `/<org>/<project>.git/...` (`KetWeb.Git`, 03 §21.5). A prefix whose role does not run on this node (`edge` for the
  edge prefixes, `ai` for `/ai/`, `api` for the rest) answers `misdirected_request` (421, a load balancer
  misconfiguration). Plug opts: `roles:` (default: all three).
  """
  @behaviour Plug

  alias Ket.Error
  alias KetWeb.{Edge.Router, EventsTail, Git, Objects, Problem, Session}

  @edge ~w(i f c ofrep)
  @roles ~w(edge api ai)a

  @doc """
  Bandit child spec for the public listener (02 §6.2). `opts`: `port`, `roles`, and the `config :ket, :boot` limits
  `http_acceptors` / `http_max_connections` (defaults 256 / 16,384).
  """
  def child_spec(opts) do
    Supervisor.child_spec(
      {Bandit,
       plug: {__MODULE__, roles: opts[:roles]},
       port: opts[:port],
       ip: :any,
       thousand_island_options: [
         num_acceptors: opts[:acceptors] || 256,
         num_connections: opts[:max_connections] || 16_384,
         # an idle socket (keep-alive or a stalled request line/header) is closed after 60 s of silence; this is per
         # receive, the edge router bounds a whole request body itself
         read_timeout: 60_000
       ],
       http_1_options: [
         max_request_line_length: 4096,
         max_header_length: 8192,
         max_header_count: 50
       ],
       http_options: [compress: false]},
      id: __MODULE__
    )
  end

  @impl true
  def init(opts), do: Keyword.get(opts, :roles) || @roles

  @impl true
  def call(%{path_info: [prefix | _]} = conn, roles) when prefix in @edge,
    do: serve(conn, roles, :edge, fn -> Router.call(conn, Router.init([])) end)

  def call(
        %{method: "GET", path_info: ["api", "v1", "environments", env_id, "events", "tail"]} =
          conn,
        roles
      ),
      do: serve(conn, roles, :api, fn -> EventsTail.call(conn, env_id) end)

  def call(%{path_info: ["api", "v1", "objects", token]} = conn, roles),
    do: serve(conn, roles, :api, fn -> Objects.call(conn, token) end)

  # dashboard sign-in and bootstrap (01 §4.4, 08 §2.8)
  def call(%{path_info: ["api", "v1", top | _] = path} = conn, roles)
      when top in ["instance", "session", "me"],
      do: serve(conn, roles, :api, fn -> Session.call(conn, tl(tl(path))) end)

  # git smart HTTP (03 §21.5): `/<org>/<project>.git/...`; project slugs never contain a dot
  def call(%{path_info: [org, repo | rest]} = conn, roles)
      when byte_size(repo) > 4 and binary_part(repo, byte_size(repo) - 4, 4) == ".git",
      do: serve(conn, roles, :api, fn -> Git.call(conn, org, repo, rest) end)

  def call(%{path_info: ["ai" | _]} = conn, roles),
    do:
      serve(conn, roles, :ai, fn -> Problem.send(conn, Error.new(:not_found, "no such route")) end)

  def call(conn, roles),
    do:
      serve(conn, roles, :api, fn ->
        Problem.send(conn, Error.new(:not_found, "no such route"))
      end)

  defp serve(conn, roles, role, fun) do
    if role in roles,
      do: fun.(),
      else:
        Problem.send(
          conn,
          Error.new(:misdirected_request, "this node does not serve #{role} paths")
        )
  end
end
