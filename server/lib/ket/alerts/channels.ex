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
    * `%{"type" => "msteams", "url" => workflows_webhook}`: an Adaptive Card message;
    * `%{"type" => "ntfy", "url" => base, "topic" => t, "token" => tk | nil, "username"/"password" | nil}`: one
      ntfy message (JSON publish to the base URL: `title`, `message`, `priority` 5/4/3/2, `tags`, `click`,
      `markdown`), Bearer or Basic auth;
    * `%{"type" => "gotify", "url" => base, "token" => app_token}`: `POST <base>/message` with `X-Gotify-Key`,
      priority 10/8/5/2, markdown and the click URL in `extras`;
    * `%{"type" => "matrix", "url" => homeserver, "room_id" => "!room:hs", "token" => access_token}`: an
      `m.notice` (plain and HTML body) through `PUT …/send/m.room.message/<txnId>`, `txnId` = the message's
      `delivery_id`, so a retry is idempotent;
    * `%{"type" => "mattermost", "url" => incoming_webhook, "username" | "icon_url" | "channel" => …}`: `text`
      (≤ 16383 chars);
    * `%{"type" => "telegram", "token" => bot_token, "chat_id" => id, "thread_id" => n | nil}`: `sendMessage` with
      HTML text (≤ 4096 chars), `info` sent silently; a `{"ok": false}` reply is an error;
    * `%{"type" => "grafana_irm", "url" => formatted_webhook_url, "token" => bearer | nil}`: `{alert_uid, title,
      state: alerting | ok, message, link_to_upstream_details}`, resolved natively;
    * `%{"type" => "alertmanager", "url" => base, "token" => bearer | nil, "labels" => map}`: `POST
      <base>/api/v2/alerts` with one alert (`labels.alertname`, `severity`, `annotations`, `startsAt`, `endsAt` =
      now + 3 min while firing, now on resolve, `generatorURL`).

  `message`: `title`, `text`, `url` (a dashboard link or nil), `severity` (`critical | error | warning | info`),
  `dedup_key`, `file` (`{name, content}` or nil), `data` (the webhook JSON), `action` (`:trigger` default or
  `:resolve`; PagerDuty, Grafana IRM and Alertmanager resolve natively, the others send the resolve message only
  when `notify_resolved: true`, else skip it, as crash rules always did), `delivery_id` (Matrix's txn id; default a
  random one), `labels` (Alertmanager labels) and `files` (report runs, 15 §6.8:
  `[%{name, title, content_type, data, inline, url}]`): email shows the `inline` ones as CID images under an HTML
  part and attaches the others (≤ 15 MiB in all; the rest as links), Slack with a bot token uploads them all
  through the external upload API (`files.getUploadURLExternal`, the upload URL, `files.completeUploadExternal`),
  an incoming-webhook Slack gets their links; webhooks carry them in `data`. `:ok` or `{:error, reason}` (a short
  string; never the URL, headers or body). A 429 with `Retry-After` reads `HTTP 429 (retry after <n> s)`;
  `retry_after/1` gives the seconds back, so a job can snooze instead of failing.

  Config (`config :ket, Ket.Alerts`): `allow_hosts` (exact hosts that skip the address guard, tests),
  `allow_private` (default true: alert targets are admin-configured on a trusted install; loopback, link-local and
  metadata addresses stay refused), `pagerduty_url`, `slack_api` and `telegram_api` (base URLs), `smtp_url` (default
  `KET_SMTP_URL`).
  """
  alias Ket.Alerts.SMTP

  @pagerduty "https://events.pagerduty.com/v2/enqueue"
  @slack "https://slack.com/api"
  @telegram "https://api.telegram.org"
  @native_resolve ~w(pagerduty grafana_irm alertmanager)
  @discord_max 2000
  @mail_max 15 * 1024 * 1024
  @timeout 10_000

  @doc "Sends `message` through `action`."
  @spec deliver(map(), map()) :: :ok | {:error, String.t()}
  def deliver(%{"type" => "pagerduty"} = a, msg), do: pagerduty(a, msg)

  # a channel without native resolves sends the caller's "Resolved: …" message only when asked to
  def deliver(%{"type" => t} = a, %{action: :resolve} = msg) when t not in @native_resolve,
    do: if(msg[:notify_resolved], do: send_one(a, msg), else: :ok)

  def deliver(a, msg), do: send_one(a, msg)

  defp send_one(%{"type" => "discord", "url" => url} = a, msg), do: discord(url, a, msg)
  defp send_one(%{"type" => "slack"} = a, msg), do: slack(a, msg)
  defp send_one(%{"type" => "email", "to" => to}, msg), do: email(to, msg)
  defp send_one(%{"type" => "webhook", "url" => url} = a, msg), do: webhook(url, a["secret"], msg)
  defp send_one(%{"type" => "msteams", "url" => url}, msg), do: teams(url, msg)
  defp send_one(%{"type" => "ntfy", "url" => url} = a, msg), do: ntfy(url, a, msg)
  defp send_one(%{"type" => "gotify", "url" => url, "token" => t}, msg), do: gotify(url, t, msg)
  defp send_one(%{"type" => "matrix", "url" => url} = a, msg), do: matrix(url, a, msg)
  defp send_one(%{"type" => "mattermost", "url" => url} = a, msg), do: mattermost(url, a, msg)
  defp send_one(%{"type" => "telegram", "token" => t} = a, msg), do: telegram(t, a, msg)
  defp send_one(%{"type" => "grafana_irm", "url" => url} = a, msg), do: grafana_irm(url, a, msg)
  defp send_one(%{"type" => "alertmanager", "url" => url} = a, msg), do: alertmanager(url, a, msg)
  defp send_one(_action, _msg), do: {:error, "unsupported or incomplete action"}

  @doc """
  A dry check of `action` without sending a message (12 §2.4 health): Telegram `getMe`, Gotify `GET /health`;
  `:skip` for channels without one.
  """
  @spec check(map()) :: :ok | :skip | {:error, String.t()}
  def check(%{"type" => "telegram", "token" => t}) when is_binary(t) do
    url = config(:telegram_api, @telegram) <> "/bot" <> t <> "/getMe"

    with {:ok, resp} <- request("GET", url, [], "") do
      case Jason.decode(resp.body) do
        {:ok, %{"ok" => true}} -> :ok
        _ -> {:error, "telegram: unexpected reply"}
      end
    end
  end

  def check(%{"type" => "gotify", "url" => url}) when is_binary(url) do
    with {:ok, _} <- request("GET", String.trim_trailing(url, "/") <> "/health", [], ""), do: :ok
  end

  def check(_action), do: :skip

  @doc "The seconds of a `Retry-After` carried by a delivery error (`HTTP 429 (retry after <n> s)`), or nil."
  @spec retry_after(term()) :: pos_integer() | nil
  def retry_after(reason) when is_binary(reason) do
    case Regex.run(~r/retry after (\d+) s\)/, reason) do
      [_, n] -> max(String.to_integer(n), 1)
      _ -> nil
    end
  end

  def retry_after(_reason), do: nil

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

  # -- self-hosted and chat channels (12 §4.3)

  @ntfy_priority %{"critical" => 5, "error" => 4, "warning" => 3, "info" => 2}
  @gotify_priority %{"critical" => 10, "error" => 8, "warning" => 5, "info" => 2}

  defp ntfy(url, a, msg) do
    resolved? = msg[:action] == :resolve
    sev = msg[:severity] || "error"

    body =
      %{
        "topic" => a["topic"],
        "title" => msg.title,
        "message" => cut("#{msg.text}", 4096),
        "priority" => if(resolved?, do: 2, else: Map.get(@ntfy_priority, sev, 3)),
        "tags" => if(resolved?, do: ["white_check_mark"], else: [sev]),
        "markdown" => true
      }
      |> put_some("click", msg[:url])

    headers = json() ++ basic_or_bearer(a)
    post(String.trim_trailing(url, "/"), headers, Jason.encode!(body))
  end

  defp basic_or_bearer(%{"token" => t}) when is_binary(t) and t != "",
    do: [{"authorization", "Bearer " <> t}]

  defp basic_or_bearer(%{"username" => u, "password" => p}) when is_binary(u) and is_binary(p),
    do: [{"authorization", "Basic " <> Base.encode64(u <> ":" <> p)}]

  defp basic_or_bearer(_a), do: []

  defp gotify(url, token, msg) do
    prio =
      if msg[:action] == :resolve,
        do: 2,
        else: Map.get(@gotify_priority, msg[:severity] || "error", 5)

    extras =
      %{"client::display" => %{"contentType" => "text/markdown"}}
      |> then(fn e ->
        if is_binary(msg[:url]),
          do: Map.put(e, "client::notification", %{"click" => %{"url" => msg[:url]}}),
          else: e
      end)

    body = %{
      "title" => msg.title,
      "message" => "#{msg.text}#{link(msg)}",
      "priority" => prio,
      "extras" => extras
    }

    post(
      String.trim_trailing(url, "/") <> "/message",
      json() ++ [{"x-gotify-key", token}],
      Jason.encode!(body)
    )
  end

  defp matrix(url, %{"room_id" => room, "token" => token}, msg)
       when is_binary(room) and is_binary(token) do
    txn = msg[:delivery_id] || "ket" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    text = "#{prefix(msg)}#{msg.title}\n#{msg.text}#{link(msg)}"

    html =
      "<strong>#{html_escape(prefix(msg) <> msg.title)}</strong><br>" <>
        (msg.text |> to_string() |> html_escape() |> String.replace("\n", "<br>")) <>
        if(is_binary(msg[:url]),
          do: ~s(<br><a href="#{html_escape(msg[:url])}">#{html_escape(msg[:url])}</a>),
          else: ""
        )

    body = %{
      "msgtype" => "m.notice",
      "body" => text,
      "format" => "org.matrix.custom.html",
      "formatted_body" => html
    }

    path =
      "/_matrix/client/v3/rooms/#{URI.encode_www_form(room)}/send/m.room.message/" <>
        URI.encode_www_form(txn)

    with {:ok, _} <-
           request(
             "PUT",
             String.trim_trailing(url, "/") <> path,
             json() ++ [{"authorization", "Bearer " <> token}],
             Jason.encode!(body)
           ),
         do: :ok
  end

  defp matrix(_url, _a, _msg), do: {:error, "matrix needs room_id and token"}

  defp mattermost(url, a, msg) do
    body =
      %{"text" => cut("#{prefix(msg)}**#{msg.title}**\n#{msg.text}#{link(msg)}", 16_383)}
      |> put_some("username", a["username"])
      |> put_some("icon_url", a["icon_url"])
      |> put_some("channel", a["channel"])

    post(url, json(), Jason.encode!(body))
  end

  defp telegram(token, %{"chat_id" => chat} = a, msg) when not is_nil(chat) do
    url = config(:telegram_api, @telegram) <> "/bot" <> token <> "/sendMessage"

    text =
      "<b>#{html_escape(prefix(msg) <> msg.title)}</b>\n#{html_escape(to_string(msg.text))}" <>
        if(is_binary(msg[:url]), do: "\n" <> html_escape(msg[:url]), else: "")

    body =
      %{
        "chat_id" => chat,
        "text" => cut(text, 4096),
        "parse_mode" => "HTML",
        "disable_notification" => msg[:severity] == "info" or msg[:action] == :resolve
      }
      |> put_some("message_thread_id", a["thread_id"])

    with {:ok, resp} <- request(url, json(), Jason.encode!(body)) do
      case Jason.decode(resp.body) do
        {:ok, %{"ok" => true}} -> :ok
        {:ok, %{"description" => d}} when is_binary(d) -> {:error, "telegram: " <> cut(d, 100)}
        _ -> {:error, "telegram: unexpected reply"}
      end
    end
  end

  defp telegram(_token, _a, _msg), do: {:error, "telegram needs chat_id"}

  defp grafana_irm(url, a, msg) do
    resolved? = msg[:action] == :resolve

    body =
      %{
        "alert_uid" => msg[:dedup_key] || msg.title,
        "title" => "[#{msg[:severity] || "error"}] #{msg.title}",
        "state" => if(resolved?, do: "ok", else: "alerting"),
        "message" => cut(to_string(msg.text), 4000)
      }
      |> put_some("link_to_upstream_details", msg[:url])

    post(url, json() ++ bearer(a["token"]), Jason.encode!(body))
  end

  defp alertmanager(url, a, msg) do
    now = DateTime.utc_now()
    resolved? = msg[:action] == :resolve
    labels = Map.merge(a["labels"] || %{}, stringify(msg[:labels] || %{}))

    alert =
      %{
        "labels" =>
          Map.merge(labels, %{
            "alertname" => labels["alertname"] || msg.title,
            "severity" => msg[:severity] || "error"
          }),
        "annotations" =>
          %{"summary" => msg.title, "description" => cut(to_string(msg.text), 4000)}
          |> put_some("ket_url", msg[:url]),
        "startsAt" => DateTime.to_iso8601(msg[:started_at] || now),
        "endsAt" => DateTime.to_iso8601(if(resolved?, do: now, else: DateTime.add(now, 180)))
      }
      |> put_some("generatorURL", msg[:url])

    post(
      String.trim_trailing(url, "/") <> "/api/v2/alerts",
      json() ++ bearer(a["token"]),
      Jason.encode!([alert])
    )
  end

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), to_string(v)} end)

  defp bearer(t) when is_binary(t) and t != "", do: [{"authorization", "Bearer " <> t}]
  defp bearer(_t), do: []

  defp prefix(%{action: :resolve}), do: ""
  defp prefix(msg), do: "[#{String.upcase(msg[:severity] || "error")}] "

  defp put_some(map, _k, nil), do: map
  defp put_some(map, _k, ""), do: map
  defp put_some(map, k, v), do: Map.put(map, k, v)

  defp html_escape(s),
    do: s |> to_string() |> String.replace(["&", "<", ">", "\""], &html_entity/1)

  defp html_entity("&"), do: "&amp;"
  defp html_entity("<"), do: "&lt;"
  defp html_entity(">"), do: "&gt;"
  defp html_entity("\""), do: "&quot;"

  # -- http

  defp json, do: [{"content-type", "application/json"}]

  defp link(%{url: url}) when is_binary(url), do: "\n" <> url
  defp link(_msg), do: ""

  defp post(url, headers, body) do
    with {:ok, _resp} <- request(url, headers, body), do: :ok
  end

  defp request(url, headers, body), do: request("POST", url, headers, body)

  defp request(method, url, headers, body) do
    opts = [
      timeout: @timeout,
      allow_private: config(:allow_private, true),
      allow_hosts: config(:allow_hosts, [])
    ]

    case Ket.Egress.request(method, url, headers, body, opts) do
      {:ok, %{status: s} = resp} when s in 200..299 -> {:ok, resp}
      {:ok, %{status: 429} = resp} -> {:error, "HTTP 429" <> retry_note(resp)}
      {:ok, %{status: s}} -> {:error, "HTTP #{s}"}
      {:error, {:blocked, r}} -> {:error, "blocked target (#{r})"}
      {:error, r} when is_atom(r) -> {:error, Atom.to_string(r)}
      {:error, _} -> {:error, "request failed"}
    end
  end

  # 12 §4.3: a 429 honours `Retry-After` (Discord also sends `X-RateLimit-Reset-After`)
  defp retry_note(%{headers: headers}) do
    h = Map.new(headers, fn {k, v} -> {String.downcase(k), v} end)

    case retry_seconds(h["retry-after"] || h["x-ratelimit-reset-after"]) do
      nil -> ""
      n -> " (retry after #{n} s)"
    end
  end

  defp retry_seconds(nil), do: nil

  defp retry_seconds(v) do
    # shortcut: the delay-seconds form only (every channel API here sends it); an HTTP-date falls back to backoff
    case Float.parse(v) do
      {n, _} when n >= 0 -> max(ceil(n), 1)
      _ -> nil
    end
  end

  defp cut(s, n), do: if(String.length(s) > n, do: String.slice(s, 0, n - 1) <> "…", else: s)

  defp config(key, default),
    do: Keyword.get(Application.get_env(:ket, Ket.Alerts, []), key, default)

  defp boot(key), do: Keyword.get(Application.get_env(:ket, :boot, []), key)
end
