defmodule Ket.Test.FakeEsm do
  @moduledoc """
  A local stand-in for esm.sh (no internet in tests): a Plug serving `routes/0` (or routes added with `put/2`) by
  request path plus query, with esm.sh's shapes: a range URL redirecting to the exact version, a stub entry module
  re-exporting absolute module paths, modules importing each other by absolute path. Counts every request.

      start_supervised!(Ket.Test.FakeEsm.child_spec())   # then base_url/0
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  @table :ket_fake_esm

  def child_spec(routes \\ routes()) do
    if :ets.whereis(@table) == :undefined,
      do: :ets.new(@table, [:named_table, :public, :set])

    :ets.delete_all_objects(@table)
    for {k, v} <- routes, do: put(k, v)

    Supervisor.child_spec({Bandit, plug: __MODULE__, port: 0, ip: :loopback, startup_log: false},
      id: __MODULE__
    )
  end

  @doc "The base URL of the running server (`pid` from `start_supervised!`)."
  def base_url(pid) do
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end

  def put(path, {status, headers, body}),
    do: :ets.insert(@table, {{:route, path}, {status, headers, body}})

  def put(path, body) when is_binary(body),
    do: put(path, {200, [{"content-type", "application/javascript"}], body})

  @doc "Requests served so far (every path)."
  def requests, do: :ets.lookup_element(@table, :requests, 2, 0)

  @doc "Requests for one path plus query."
  def hits(path), do: :ets.lookup_element(@table, {:hits, path}, 2, 0)

  def init(opts), do: opts

  def call(conn, _opts) do
    key = conn.request_path <> if(conn.query_string == "", do: "", else: "?" <> conn.query_string)
    :ets.update_counter(@table, :requests, 1, {:requests, 0})
    :ets.update_counter(@table, {:hits, key}, 1, {{:hits, key}, 0})

    case :ets.lookup(@table, {:route, key}) do
      [{_, {status, headers, body}}] ->
        Enum.reduce(headers, conn, fn {k, v}, c -> put_resp_header(c, k, v) end)
        |> send_resp(status, body)

      [] ->
        send_resp(conn, 404, "not found: #{key}")
    end
  end

  @doc """
  The fixture packages: `nanoid` (range `latest`/`^5` redirect to 5.1.6, a two-module graph), `left-pad` (the range
  URL answers the stub directly, like current esm.sh) and the scoped `@acme/fmt` with a subpath export.
  """
  def routes,
    do: %{
      "/nanoid?target=es2024" => {302, [{"location", "/nanoid@5.1.6?target=es2024"}], ""},
      "/nanoid@%5E5?target=es2024" => {302, [{"location", "/nanoid@5.1.6?target=es2024"}], ""},
      "/nanoid@5.1.6?target=es2024" =>
        {200, [{"x-typescript-types", "/nanoid@5.1.6/index.d.ts"}],
         ~s|/* esm.sh - nanoid@5.1.6 */\nexport * from "/nanoid@5.1.6/es2024/nanoid.mjs";\n|},
      "/nanoid@5.1.6/es2024/nanoid.mjs" =>
        ~s|import{rand as r}from"/nanoid@5.1.6/es2024/random.mjs";export const nanoid=()=>"id-"+r();\n|,
      "/nanoid@5.1.6/es2024/random.mjs" => ~s|export const rand=()=>"42";\n|,
      "/left-pad@%5E1?target=es2024" =>
        ~s|/* esm.sh - left-pad@1.3.0 */\nexport * from "/left-pad@1.3.0/es2024/left-pad.mjs";\nexport { default } from "/left-pad@1.3.0/es2024/left-pad.mjs";\n|,
      "/left-pad@1?target=es2024" => ~s|/* esm.sh - left-pad@1.3.0 */
export * from "/left-pad@1.3.0/es2024/left-pad.mjs";
|,
      "/left-pad@1.3.0?target=es2024" =>
        ~s|/* esm.sh - left-pad@1.3.0 */\nexport * from "/left-pad@1.3.0/es2024/left-pad.mjs";\nexport { default } from "/left-pad@1.3.0/es2024/left-pad.mjs";\n|,
      "/left-pad@1.3.0/es2024/left-pad.mjs" =>
        ~s|export default function leftPad(s,n,c){s=String(s);while(s.length<n)s=(c??" ")+s;return s}\n|,
      "/@acme/fmt?target=es2024" => {302, [{"location", "/@acme/fmt@2.0.1?target=es2024"}], ""},
      "/@acme/fmt@2.0.1?target=es2024" => ~s|export * from "/@acme/fmt@2.0.1/es2024/fmt.mjs";\n|,
      "/@acme/fmt@2.0.1/upper?target=es2024" => ~s|export * from "./es2024/upper.mjs";\n|,
      "/@acme/fmt@2.0.1/es2024/fmt.mjs" => ~s|export const fmt=(x)=>"<"+x+">";\n|,
      "/@acme/fmt@2.0.1/es2024/upper.mjs" =>
        ~s|import{fmt}from"/@acme/fmt@2.0.1/es2024/fmt.mjs";export const upper=(x)=>fmt(String(x).toUpperCase());\n|
    }
end
