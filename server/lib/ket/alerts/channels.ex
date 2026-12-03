defmodule Ket.Alerts.Channels do
  @moduledoc """
  Sends one alert message through one channel action (06 §2.10). `action` has its secrets resolved already:

    * `%{"type" => "discord", "url" => webhook_url, "mention" => "everyone" | "here" | nil}`: Execute Webhook,
      `content` (≤ 2000 chars) and, when the message has a `file`, multipart `payload_json` + `files[0]`;
    * `%{"type" => "slack", "url" => incoming_webhook}` or `%{"type" => "slack", "token" => bot_token,
      "channel" => "C…"}` (`chat.postMessage`; a `{"ok": false}` reply is an error);
    * `%{"type" => "email", "to" => [address]}`: SMTP through `KET_SMTP_URL` (`Ket.Alerts.SMTP`);
    * `%{"type" => "webhook", "url" => url, "secret" => signing_secret | nil}`: JSON POST of `message.data`, signed
      with Standard Webhooks headers (`webhook-id`, `webhook-timestamp`, `webhook-signature: v1,<base64>`, key = the
      base64 part of a `whsec_` value, else the value's bytes) when a secret is set;
    * `%{"type" => "pagerduty", "routing_key" => key, "severity" => s | nil}`: Events API v2 `trigger` (or
      `resolve` when the message's `action` is `:resolve`) with `dedup_key`;
    * `%{"type" => "msteams", "url" => workflows_webhook}`: an Adaptive Card message.

  `message`: `title`, `text`, `url` (a dashboard link or nil), `severity` (`critical | error | warning | info`),
  `dedup_key`, `file` (`{name, content}` or nil), `data` (the webhook JSON), `action` (`:trigger` default or
  `:resolve`; only PagerDuty sends resolves, the other channels skip them) and `files` (report runs, 15 §6.8:
  `[%{name, title, content_type, data, inline, url}]`): email shows the `inline` ones as CID images under an HTML
  part and attaches the others (≤ 15 MiB in all; the rest as links), Slack with a bot token uploads them all
  through the external upload API (`files.getUploadURLExternal`, the upload URL, `files.completeUploadExternal`),
  an incoming-webhook Slack gets their links; webhooks carry them in `data`. `:ok` or `{:error, reason}` (a short
  string; never the URL, headers or body).

  Config (`config :ket, Ket.Alerts`): `allow_hosts` (exact hosts that skip the address guard, tests),
  `allow_private` (default true: alert targets are admin-configured on a trusted install; loopback, link-local and
  metadata addresses stay refused), `pagerduty_url`, `slack_api` (base URL), `smtp_url` (default `KET_SMTP_URL`).
  """
  alias Ket.Alerts.SMTP

  @pagerduty "https://events.pagerduty.com/v2/enqueue"
  @slack "https://slack.com/api"
  @discord_max 2000
  @mail_max 15 * 1024 * 1024
  @timeout 10_000

  @doc "Sends `message` through `action`."
  @spec deliver(map(), map()) :: :ok | {:error, String.t()}
  def deliver(%{"type" => "pagerduty"} = a, msg), do: pagerduty(a, msg)
  def deliver(_action, %{action: :resolve}), do: :ok
  def deliver(%{"type" => "discord", "url" => url} = a, msg), do: discord(url, a, msg)
  def deliver(%{"type" => "slack"} = a, msg), do: slack(a, msg)
  def deliver(%{"type" => "email", "to" => to}, msg), do: email(to, msg)
  def deliver(%{"type" => "webhook", "url" => url} = a, msg), do: webhook(url, a["secret"], msg)
  def deliver(%{"type" => "msteams", "url" => url}, msg), do: teams(url, msg)
  def deliver(_action, _msg), do: {:error, "unsupported or incomplete action"}

  @doc """
  A Discord Execute Webhook body: `{content_type, body}`. `msg` uses Discord's field names (`content`,
  `allowed_mentions`, `embeds`, ...); with `files` (`[{name, content}]`) it is multipart `payload_json` plus
  `files[n]`, else JSON. Shared with `Ket.Hooks.API.discord_webhook/3`.
  """
  @spec discord_body(map(), [{String.t(), iodata()}]) :: {String.t(), iodata()}
  def discord_body(msg, []), do: {"application/json", Jason.encode!(msg)}

  def discord_body(msg, files) do
    boundary = "ket-" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)

    parts =
      [part(boundary, ~s(name="payload_json"), "application/json", Jason.encode!(msg))] ++
        for {{name, content}, i} <- Enum.with_index(files) do
          disposition = ~s(name="files[#{i}]"; filename="#{filename(name)}")
          part(boundary, disposition, "text/plain; charset=utf-8", content)
        end

    {"multipart/form-data; boundary=" <> boundary, [parts, "--", boundary, "--\r\n"]}
  end

  defp part(boundary, disposition, type, body),
    do: [
      "--",
      boundary,
      "\r\nContent-Disposition: form-data; ",
      disposition,
      "\r\nContent-Type: ",
      type,
      "\r\n\r\n",
      body,
      "\r\n"
    ]

  # header-safe file names: the name is caller data
  defp filename(name),
    do: name |> String.replace(~r/[^A-Za-z0-9._-]/, "_") |> String.slice(0, 100)

  # -- channels

  defp discord(url, a, msg) do
    {prefix, mentions} =
      case a["mention"] do
        m when m in ["everyone", "here"] -> {"@#{m} ", %{"parse" => ["everyone"]}}
        _ -> {"", %{"parse" => []}}
      end

    content = cut(prefix <> "**#{msg.title}**\n#{msg.text}#{link(msg)}", @discord_max)
    body = %{"content" => content, "allowed_mentions" => mentions}
    {type, payload} = discord_body(body, List.wrap(msg[:file]))
    post(url, [{"content-type", type}], payload)
  end

  defp slack(%{"token" => token, "channel" => channel}, msg) when is_binary(token) do
    url = config(:slack_api, @slack) <> "/chat.postMessage"
    headers = [{"content-type", "application/json"}, {"authorization", "Bearer " <> token}]
    body = Jason.encode!(%{"channel" => channel, "text" => slack_text(msg)})

    with {:ok, resp} <- request(url, headers, body),
         {:ok, _} <- slack_reply(resp),
         do: slack_upload(token, channel, msg[:files] || [])
  end

  defp slack(%{"url" => url}, msg),
    do: post(url, json(), Jason.encode!(%{"text" => slack_text(msg) <> slack_links(msg)}))

  defp slack(_a, _msg), do: {:error, "slack needs url, or token and channel"}

  defp slack_reply(resp) do
    case Jason.decode(resp.body) do
      {:ok, %{"ok" => true} = r} -> {:ok, r}
      {:ok, %{"error" => e}} when is_binary(e) -> {:error, "slack: " <> cut(e, 100)}
      _ -> {:error, "slack: unexpected reply"}
    end
  end

  # Slack's external upload: one upload URL per file, then one completion that shares them all in the channel
  defp slack_upload(_token, _channel, []), do: :ok

  defp slack_upload(token, channel, files) do
    auth = [
      {"content-type", "application/x-www-form-urlencoded"},
      {"authorization", "Bearer " <> token}
    ]

    uploaded =
      Enum.reduce_while(files, {:ok, []}, fn f, {:ok, acc} ->
        case slack_file(auth, f) do
          {:ok, id} -> {:cont, {:ok, [%{"id" => id, "title" => f[:title] || f.name} | acc]}}
          e -> {:halt, e}
        end
      end)

    with {:ok, ids} <- uploaded,
         form =
           URI.encode_query(%{
             "files" => Jason.encode!(Enum.reverse(ids)),
             "channel_id" => channel
           }),
         {:ok, resp} <- request(slack_api("files.completeUploadExternal"), auth, form),
         {:ok, _} <- slack_reply(resp),
         do: :ok
  end

  defp slack_file(auth, f) do
    form = URI.encode_query(%{"filename" => f.name, "length" => byte_size(f.data)})

    with {:ok, resp} <- request(slack_api("files.getUploadURLExternal"), auth, form),
         {:ok, %{"upload_url" => url, "file_id" => id}} when is_binary(url) <- slack_reply(resp),
         {:ok, _} <- request(url, [{"content-type", "application/octet-stream"}], f.data) do
      {:ok, id}
    else
      {:ok, _} -> {:error, "slack: unexpected reply"}
      e -> e
    end
  end

  defp slack_api(method), do: config(:slack_api, @slack) <> "/" <> method

  # an incoming webhook cannot upload: the run's files as signed links
  defp slack_links(msg) do
    for %{url: url, name: name} <- msg[:files] || [], is_binary(url), into: "" do
      "\n<#{url}|#{slack_escape(name)}>"
    end
  end

  # crash text is untrusted: escaped so `<!channel>` or `<https://x|label>` cannot ping or label links
  defp slack_text(msg), do: "*#{slack_escape(msg.title)}*\n#{slack_escape(msg.text)}#{link(msg)}"

  defp slack_escape(s),
    do: s |> to_string() |> String.replace(["&", "<", ">"], &slack_entity/1)

  defp slack_entity("&"), do: "&amp;"
  defp slack_entity("<"), do: "&lt;"
  defp slack_entity(">"), do: "&gt;"

  defp email(to, msg) do
    case config(:smtp_url, boot(:smtp_url)) do
      url when is_binary(url) ->
        {text, parts} = email_parts(msg)
        SMTP.send(url, List.wrap(to), "[Ket] " <> msg.title, text, parts)

      _ ->
        {:error, "email needs KET_SMTP_URL"}
    end
  end

  # inline images and attachments up to 15 MiB in all; the files past that go as links
  defp email_parts(msg) do
    {inline, rest} = Enum.split_with(msg[:files] || [], & &1.inline)
    used = inline |> Enum.map(&byte_size(&1.data)) |> Enum.sum()

    {attached, linked, _} =
      Enum.reduce(rest, {[], [], used}, fn f, {a, l, n} ->
        size = byte_size(f.data)
        if n + size <= @mail_max, do: {[f | a], l, n + size}, else: {a, [f | l], n}
      end)

    links =
      for f <- Enum.reverse(linked), is_binary(f[:url]), into: "", do: "\n#{f.name}: #{f.url}"

    parts = [
      inline: Enum.map(inline, &mail_part/1),
      attachments: attached |> Enum.reverse() |> Enum.map(&mail_part/1)
    ]

    {"#{msg.text}#{link(msg)}#{links}\n", parts}
  end

  defp mail_part(f), do: %{name: f.name, title: f[:title], type: f.content_type, data: f.data}

  defp webhook(url, secret, msg) do
    body = Jason.encode!(msg[:data] || %{"title" => msg.title, "text" => msg.text})
    id = "msg_" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    ts = Integer.to_string(System.os_time(:second))

    signed =
      if is_binary(secret) and secret != "",
        do: [{"webhook-signature", sign(secret, id, ts, body)}],
        else: []

    post(url, json() ++ [{"webhook-id", id}, {"webhook-timestamp", ts} | signed], body)
  end

  @doc "The Standard Webhooks `webhook-signature` value of `body` (`v1,<base64 HMAC-SHA256>`)."
  @spec sign(String.t(), String.t(), String.t(), iodata()) :: String.t()
  def sign(secret, id, ts, body) do
    mac = :crypto.mac(:hmac, :sha256, signing_key(secret), [id, ".", ts, ".", body])
    "v1," <> Base.encode64(mac)
  end

  defp signing_key("whsec_" <> b64 = secret) do
    case Base.decode64(b64) do
      {:ok, k} -> k
      :error -> secret
    end
  end

  defp signing_key(secret), do: secret

  defp pagerduty(%{"routing_key" => key} = a, msg) when is_binary(key) do
    body =
      if msg[:action] == :resolve do
        %{"routing_key" => key, "event_action" => "resolve", "dedup_key" => msg.dedup_key}
      else
        %{
          "routing_key" => key,
          "event_action" => "trigger",
          "dedup_key" => msg.dedup_key,
          "payload" => %{
            "summary" => cut(msg.title, 1024),
            "source" => "ket",
            "severity" => a["severity"] || msg[:severity] || "error",
            "custom_details" => %{"text" => cut(msg.text, 4000), "url" => msg[:url]}
          }
        }
      end

    post(config(:pagerduty_url, @pagerduty), json(), Jason.encode!(body))
  end

  defp pagerduty(_a, _msg), do: {:error, "pagerduty needs a routing key"}

  defp teams(url, msg) do
    card = %{
      "$schema" => "http://adaptivecards.io/schemas/adaptive-card.json",
      "type" => "AdaptiveCard",
      "version" => "1.4",
      "body" => [
        %{"type" => "TextBlock", "text" => msg.title, "weight" => "Bolder", "wrap" => true},
        %{"type" => "TextBlock", "text" => "#{msg.text}#{link(msg)}", "wrap" => true}
      ]
    }

    body = %{
      "type" => "message",
      "attachments" => [
        %{"contentType" => "application/vnd.microsoft.card.adaptive", "content" => card}
      ]
    }

    post(url, json(), Jason.encode!(body))
  end

  # -- http

  defp json, do: [{"content-type", "application/json"}]

  defp link(%{url: url}) when is_binary(url), do: "\n" <> url
  defp link(_msg), do: ""

  defp post(url, headers, body) do
    with {:ok, _resp} <- request(url, headers, body), do: :ok
  end

  defp request(url, headers, body) do
    opts = [
      timeout: @timeout,
      allow_private: config(:allow_private, true),
      allow_hosts: config(:allow_hosts, [])
    ]

    case Ket.Egress.request("POST", url, headers, body, opts) do
      {:ok, %{status: s} = resp} when s in 200..299 -> {:ok, resp}
      {:ok, %{status: s}} -> {:error, "HTTP #{s}"}
      {:error, {:blocked, r}} -> {:error, "blocked target (#{r})"}
      {:error, r} when is_atom(r) -> {:error, Atom.to_string(r)}
      {:error, _} -> {:error, "request failed"}
    end
  end

  defp cut(s, n), do: if(String.length(s) > n, do: String.slice(s, 0, n - 1) <> "…", else: s)

  defp config(key, default),
    do: Keyword.get(Application.get_env(:ket, Ket.Alerts, []), key, default)

  defp boot(key), do: Keyword.get(Application.get_env(:ket, :boot, []), key)
end
