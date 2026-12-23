defmodule Ket.Messaging.Email do
  @moduledoc """
  Email through Swoosh (05 §11.4): builds the `Swoosh.Email` of a rendered message and sends it with the
  connection's adapter (`Swoosh.Adapters.AmazonSES`, `Postmark`, `Resend`, `Sendgrid`, `Mailgun`, `SMTP` over
  `gen_smtp`, with `Ket.Alerts.SMTP`'s TLS checks). HTTP adapters post through `Ket.Messaging.Email.ApiClient`.

  `send/4` returns `{:ok, provider_message_id}`, `{:retry, reason}` (429, 5xx, transport errors, SMTP temporary
  failures) or `{:rejected, reason}` (other 4xx, SMTP permanent failures). Every message carries a
  `Message-ID: <dlv_…@ket>`, the SMTP provider message id. Reasons never hold credentials or bodies.
  """
  alias Swoosh.Adapters

  @ses_retry ~w(Throttling ThrottlingException ServiceUnavailable InternalFailure RequestExpired)

  @adapters %{
    "ses" => Adapters.AmazonSES,
    "postmark" => Adapters.Postmark,
    "resend" => Adapters.Resend,
    "sendgrid" => Adapters.Sendgrid,
    "mailgun" => Adapters.Mailgun,
    "smtp" => Adapters.SMTP
  }

  @doc """
  Sends `msg` (`delivery_id`, `to` `%{"email", "name"}`, `subject`, `html`, `text`, `headers`, `reply_to`,
  `attachments`: `[%{name:, type:, data:}]`) through `provider` with the connection's `config` and decrypted `secrets`.
  """
  @spec send(String.t(), map(), map(), map()) ::
          {:ok, String.t()} | {:retry, String.t()} | {:rejected, String.t()}
  def send(provider, config, secrets, msg) do
    message_id = "<#{msg["delivery_id"]}@ket>"
    email = build(provider, config, msg, message_id)

    adapter = Map.fetch!(@adapters, provider)

    email
    |> adapter.deliver(adapter_config(provider, config, secrets))
    |> result(message_id)
  rescue
    e -> {:retry, "email: " <> String.slice(Exception.message(e), 0, 200)}
  end

  defp build(provider, config, msg, message_id) do
    to = msg["to"] || %{}

    headers =
      (msg["headers"] || %{})
      |> Map.new(fn {k, v} -> {to_string(k), to_string(v)} end)
      |> Map.put("Message-ID", message_id)

    email =
      Swoosh.Email.new(
        to: {to["name"] || "", to["email"]},
        from: {config["from_name"] || "", config["from"]},
        subject: msg["subject"] || "",
        html_body: msg["html"],
        text_body: msg["text"],
        headers: headers
      )

    (msg["attachments"] || [])
    |> Enum.reduce(email, fn a, email ->
      file = Swoosh.Attachment.new({:data, a.data}, filename: a.name, content_type: a.type)
      Swoosh.Email.attachment(email, file)
    end)
    |> reply_to(msg["reply_to"] || config["reply_to"])
    |> provider_options(provider, config, msg)
  end

  defp reply_to(email, nil), do: email
  defp reply_to(email, r), do: Swoosh.Email.reply_to(email, r)

  defp provider_options(email, "postmark", %{"message_stream" => s}, _msg) when is_binary(s),
    do: Swoosh.Email.put_provider_option(email, :message_stream, s)

  defp provider_options(email, "ses", %{"configuration_set" => s}, _msg) when is_binary(s),
    do: Swoosh.Email.put_provider_option(email, :configuration_set_name, s)

  defp provider_options(email, _provider, _config, _msg), do: email

  defp adapter_config("ses", c, s),
    do: [region: c["region"], access_key: s["access_key"], secret: s["secret"], host: c["host"]]

  defp adapter_config("mailgun", c, s),
    do: [api_key: s["api_key"], domain: c["domain"], base_url: c["base_url"]]

  defp adapter_config("smtp", c, s) do
    ssl = c["ssl"] == true

    [
      relay: c["relay"],
      port: c["port"] || if(ssl, do: 465, else: 587),
      ssl: ssl,
      tls: atom(c["tls"] || "if_available"),
      auth: atom(c["auth"] || "if_available"),
      retries: 1,
      no_mx_lookups: true,
      tls_options: tls_options(c["relay"]),
      sockopts: if(ssl, do: tls_options(c["relay"]), else: [])
    ]
    |> then(
      &if(u = c["username"], do: &1 ++ [username: u, password: s["password"] || ""], else: &1)
    )
  end

  defp adapter_config(_http, c, s), do: [api_key: s["api_key"], base_url: c["base_url"]]

  defp atom("always"), do: :always
  defp atom("never"), do: :never
  defp atom(_), do: :if_available

  defp tls_options(host),
    do: [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      server_name_indication: to_charlist(host),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

  defp result({:ok, %{id: id}}, _mid) when is_binary(id) and id != "", do: {:ok, strip(id)}
  defp result({:ok, _}, mid), do: {:ok, strip(mid)}

  defp result({:error, {:blocked, why}}, _mid), do: {:rejected, "egress blocked: #{why}"}

  defp result({:error, {code, _}}, _mid) when code == 429 or code in 500..599,
    do: {:retry, "http #{code}"}

  defp result({:error, {code, _}}, _mid) when is_integer(code), do: {:rejected, "http #{code}"}

  # SES answers an error document (no status): throttling and AWS-side failures retry, the rest is a rejection
  defp result({:error, %{code: code}}, _mid) when code in @ses_retry, do: {:retry, "ses #{code}"}
  defp result({:error, %{code: code}}, _mid) when is_binary(code), do: {:rejected, "ses #{code}"}
  # gen_smtp: `{type, {permanent_failure, host, msg}}` after the relay refused (5xx)
  defp result({:error, {_type, {:permanent_failure, _, _}}}, _mid),
    do: {:rejected, "smtp permanent failure"}

  defp result({:error, {:permanent_failure, _}}, _mid), do: {:rejected, "smtp permanent failure"}
  defp result({:error, {type, _}}, _mid) when is_atom(type), do: {:retry, "smtp #{type}"}
  defp result({:error, reason}, _mid) when is_atom(reason), do: {:retry, "email: #{reason}"}
  defp result({:error, _}, _mid), do: {:retry, "email: send failed"}

  @doc "A provider message id without the angle brackets some providers add (`<id@host>`)."
  @spec strip(String.t()) :: String.t()
  def strip(id), do: id |> String.trim() |> String.trim_leading("<") |> String.trim_trailing(">")
end
