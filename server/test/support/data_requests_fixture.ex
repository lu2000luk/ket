defmodule Ket.Test.DataRequestsFixture do
  @moduledoc """
  Shared setup of the data request form tests (14 §13-§21): a fake SMTP server behind `KET_SMTP_URL`, `KET_PUBLIC_URL`,
  Oban in manual mode, a published form, and the public endpoints through `KetWeb.PathDispatch`.
  """
  use Boundary, check: [in: false, out: false]

  import ExUnit.Assertions
  import Plug.Conn
  import Plug.Test

  alias Ket.Ingest.RateLimit
  alias Ket.Ops
  alias Ket.Test.FakeSMTP

  @public "https://ket.example.com"

  defmodule CapKind do
    @moduledoc false
    # what #242's `cap` kind must offer this feature
    @behaviour Ket.Integrations.Kind

    @impl true
    def meta, do: %{title: "Cap", category: :testing, description: "Fake"}

    @impl true
    def config_schema,
      do: %{
        "type" => "object",
        "properties" => %{
          "url" => %{"type" => "string"},
          "site_key" => %{"type" => "string"},
          "secret" => %{"type" => "string", "writeOnly" => true}
        },
        "required" => ["url", "site_key", "secret"]
      }

    @impl true
    def capabilities, do: []

    @impl true
    def test(_i, _opts), do: {:ok, %{}}

    @impl true
    def health(_i, _opts), do: :ok
  end

  defmodule CapServer do
    @moduledoc false
    def init(o), do: o

    # a token `good` passes; the owner sees every call
    def call(conn, owner) do
      {:ok, body, conn} = read_body(conn)
      body = Jason.decode!(body)
      send(owner, {:cap, conn.request_path, body})

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, ~s({"success":#{body["response"] == "good"}}))
    end
  end

  @doc "Boot settings, the fake SMTP server and Oban; restored on exit."
  def start(tmp_dir) do
    boot = Application.get_env(:ket, :boot, [])
    {port, _} = FakeSMTP.start(self(), sessions: 200)

    Application.put_env(
      :ket,
      :boot,
      Keyword.merge(boot,
        public_url: @public,
        smtp_url: "smtp://127.0.0.1:#{port}?from=ket@example.com"
      )
    )

    Application.put_env(:ket, Ket.Storage, root: tmp_dir)
    :ets.delete_all_objects(RateLimit.table())

    ExUnit.Callbacks.on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      Application.delete_env(:ket, Ket.Storage)
      Application.delete_env(:ket, Ket.Integrations)
      Application.delete_env(:ket, Ket.DataRequests)
    end)

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    ExUnit.Callbacks.start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    :ok
  end

  @doc "A published form `slug` of `c` (`admin`, `env_id`); the fill time is off unless `parts` say otherwise."
  def form!(c, slug, parts \\ %{}) do
    protection =
      Map.merge(
        %{min_fill_s: 0, rate: %{ip_per_hour: 1000, ip_per_day: 1000}},
        parts[:protection] || %{}
      )

    parts = Map.put(parts, :protection, protection)
    input = Map.merge(%{env_id: c.env_id, name: "Privacy", slug: slug}, parts)
    assert {:ok, f} = Ops.run("dsr_forms.create", c.admin, input)
    assert {:ok, f} = Ops.run("dsr_forms.publish", c.admin, %{env_id: c.env_id, id: f.id})
    f
  end

  @doc "A public request; `body` a map sent as JSON. Options: `headers`, `ip`."
  def http(method, path, body \\ nil, opts \\ []) do
    conn =
      if body,
        do: conn(method, "/p/v1/dsr/" <> path, Jason.encode!(body)),
        else: conn(method, "/p/v1/dsr/" <> path)

    conn = if body, do: put_req_header(conn, "content-type", "application/json"), else: conn
    send_conn(conn, opts)
  end

  def send_conn(conn, opts \\ []) do
    # each call its own burst bucket: the limits under test are the form's
    :ets.delete_all_objects(RateLimit.table())

    (opts[:headers] || [])
    |> Enum.reduce(conn, fn {k, v}, conn -> put_req_header(conn, k, v) end)
    |> Map.put(:remote_ip, opts[:ip] || {203, 0, 113, 7})
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init(roles: [:edge, :api]))
  end

  def json(conn), do: Jason.decode!(conn.resp_body)

  @doc "The form token of `slug`, as a page load gets it."
  def token(slug) do
    conn = http(:get, "acme/app/#{slug}.json")
    assert conn.status == 200, conn.resp_body
    conn |> get_resp_header("ket-form-token") |> hd()
  end

  @doc "Submits `attrs` on the public endpoint: `{status, body}`."
  def submit(slug, attrs, opts \\ []) do
    body = Map.merge(%{form_token: token(slug)}, attrs)
    conn = http(:post, "acme/app/#{slug}/submit", body, opts)
    {conn.status, json(conn)}
  end

  @doc "Runs the queued jobs of this feature."
  def drain, do: Oban.drain_queue(queue: :default, with_recursion: true, with_safety: false)

  @doc "The messages sent since the last call: `[%{to, subject, headers, text}]`."
  def mails do
    receive do
      {:fake_smtp, cmds, data} ->
        [_, subject] = Regex.run(~r/^Subject: =\?UTF-8\?B\?(.*)\?=/m, data)
        [headers, body] = String.split(data, "\r\n\r\n", parts: 2)
        to = Enum.find_value(cmds, &(Regex.run(~r/RCPT TO:<(.*)>/i, &1) || nil)) |> List.last()
        mail = %{to: to, subject: Base.decode64!(subject), headers: headers, text: body}
        [mail | mails()]
    after
      50 -> []
    end
  end

  @doc "The token of the `kind` link, or the code, in a message."
  def link(mail, kind), do: Regex.run(~r{/p/v1/dsr/#{kind}/([\w-]+)}, mail.text) |> List.last()
  def code(mail), do: Regex.run(~r/\b(\d{6})\b/, mail.text) |> List.last()

  @doc "A `cap` install of the project backed by a fake Cap server that reports to this process."
  def cap!(c) do
    Application.put_env(:ket, Ket.Integrations, kinds: %{"cap" => CapKind})
    Application.put_env(:ket, Ket.DataRequests, allow_hosts: ["127.0.0.1"])

    server =
      ExUnit.Callbacks.start_supervised!(
        {Bandit, plug: {CapServer, self()}, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: :cap
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    {:ok, _} =
      Ops.run("integrations.create", c.admin, %{
        org_id: c.org_id,
        project_id: c.project_id,
        kind: "cap",
        name: "cap",
        config: %{"url" => "http://127.0.0.1:#{port}", "site_key" => "site1"},
        credentials: %{"secret" => "cap-secret"}
      })

    :ok
  end
end
