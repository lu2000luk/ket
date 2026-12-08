defmodule Ket.Test.FakeESP do
  @moduledoc """
  One fake for the five HTTP email APIs the Swoosh adapters call (roadmap #116, 05 §21), Bandit on port 0. Point a
  connection's `base_url` (SES: `host`) at `url/2`:

    * `postmark`: `POST /email` → `{"MessageID": "pm-<n>"}`;
    * `resend`: `POST /emails` → `{"id": "re-<n>"}`;
    * `sendgrid`: `POST /v3/mail/send` → 202 with `x-message-id: sg-<n>`;
    * `mailgun`: `POST /v3/<domain>/messages` → `{"id": "<mg-<n>@<domain>>"}`;
    * `ses`: `POST /ses` (form `Action=SendRawEmail`) → `<MessageId>ses-<n></MessageId>`.

  `POST /hook` answers 200 (a webhook, Slack or Discord target). `fail/4` makes the next `n` requests of a provider answer `status` (SES: an error document with code
  `ServiceUnavailable` for 5xx, else `MessageRejected`). `log/1` lists `{provider, %{path, headers, body}}` in order.
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  @doc "Starts a fake: `%{server, port, agent}`."
  def start do
    {:ok, agent} = Agent.start(fn -> %{n: 0, fails: %{}, log: []} end)

    {:ok, bandit} =
      Bandit.start_link(plug: {__MODULE__, agent}, port: 0, ip: :loopback, startup_log: false)

    Process.unlink(bandit)
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    %{server: bandit, port: port, agent: agent}
  end

  @doc "Stops the fake."
  def stop(%{server: s, agent: a}) do
    Supervisor.stop(s)
    Agent.stop(a)
  end

  @doc "The base URL a provider's connection uses."
  def url(%{port: p}, "sendgrid"), do: "http://127.0.0.1:#{p}/v3"
  def url(%{port: p}, "mailgun"), do: "http://127.0.0.1:#{p}/v3"
  def url(%{port: p}, "ses"), do: "http://127.0.0.1:#{p}/ses"
  def url(%{port: p}, _provider), do: "http://127.0.0.1:#{p}"

  @doc "The next `n` requests to `provider` answer `status`."
  def fail(%{agent: a}, provider, status, n \\ 1),
    do: Agent.update(a, &put_in(&1, [:fails, provider], {status, n}))

  @doc "Requests received, oldest first."
  def log(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.log))

  @doc false
  def init(agent), do: agent

  @doc false
  def call(conn, agent) do
    {:ok, body, conn} = read_body(conn, length: 10_000_000)
    provider = provider(conn.path_info)
    entry = %{path: conn.request_path, headers: Map.new(conn.req_headers), body: body}

    {n, fail} =
      Agent.get_and_update(agent, fn s ->
        n = s.n + 1

        {fail, fails} =
          case s.fails[provider] do
            {status, k} when k > 1 -> {status, Map.put(s.fails, provider, {status, k - 1})}
            {status, 1} -> {status, Map.delete(s.fails, provider)}
            _ -> {nil, s.fails}
          end

        {{n, fail}, %{s | n: n, fails: fails, log: [{provider, entry} | s.log]}}
      end)

    if fail, do: failure(conn, provider, fail), else: answer(conn, provider, n, conn.path_info)
  end

  defp provider(["email" | _]), do: "postmark"
  defp provider(["emails"]), do: "resend"
  defp provider(["v3", "mail", "send"]), do: "sendgrid"
  defp provider(["v3", _domain, "messages"]), do: "mailgun"
  defp provider(["ses"]), do: "ses"
  defp provider(["hook"]), do: "hook"
  defp provider(_), do: "unknown"

  defp answer(conn, "postmark", n, _),
    do: json(conn, 200, %{"MessageID" => "pm-#{n}", "ErrorCode" => 0})

  defp answer(conn, "resend", n, _), do: json(conn, 200, %{"id" => "re-#{n}"})

  defp answer(conn, "sendgrid", n, _),
    do: conn |> put_resp_header("x-message-id", "sg-#{n}") |> send_resp(202, "")

  defp answer(conn, "mailgun", n, [_, domain, _]),
    do: json(conn, 200, %{"id" => "<mg-#{n}@#{domain}>", "message" => "Queued. Thank you."})

  defp answer(conn, "ses", n, _) do
    xml =
      "<SendRawEmailResponse><SendRawEmailResult><MessageId>ses-#{n}</MessageId></SendRawEmailResult>" <>
        "<ResponseMetadata><RequestId>req-#{n}</RequestId></ResponseMetadata></SendRawEmailResponse>"

    conn |> put_resp_content_type("text/xml") |> send_resp(200, xml)
  end

  defp answer(conn, "hook", _n, _), do: send_resp(conn, 200, "ok")
  defp answer(conn, _, _, _), do: send_resp(conn, 404, "")

  defp failure(conn, "ses", status) do
    code = if status >= 500, do: "ServiceUnavailable", else: "MessageRejected"

    xml =
      "<ErrorResponse><Error><Code>#{code}</Code><Message>fake</Message></Error></ErrorResponse>"

    conn |> put_resp_content_type("text/xml") |> send_resp(status, xml)
  end

  defp failure(conn, _provider, status), do: json(conn, status, %{"message" => "fake failure"})

  defp json(conn, status, body),
    do:
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
end
