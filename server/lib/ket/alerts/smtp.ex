defmodule Ket.Alerts.SMTP do
  @moduledoc """
  A minimal SMTP submission client (RFC 5321) for alert email: `KET_SMTP_URL` is
  `smtp://[user:pass@]host[:port][?from=alerts@example.com]` (port 587 by default; STARTTLS when the server offers
  it) or `smtps://…` (implicit TLS, port 465). `AUTH PLAIN` when the URL has credentials. One UTF-8 message per
  call, to at most 50 recipients: plain text, or with `parts` (report runs, 15 §6.8) a MIME message: inline images
  (`multipart/related` under an HTML part that shows each as `cid:<name>`, the text as its plain alternative) and
  attachments (`multipart/mixed`), base64 encoded. Header values are stripped of CR/LF (titles carry crash text) and the
  subject is RFC 2047 encoded; the body is dot-stuffed. Errors are `{:error, "smtp: <reply code or reason>"}`, never
  the credentials.
  """

  @timeout 15_000
  @max_rcpt 50
  @addr ~r/\A[^\s<>@,;"\r\n]+@[^\s<>@,;"\r\n]+\z/

  @doc """
  Sends `text` with `subject` to `to` through the server at `url`. `parts`: `inline` and `attachments`, lists of
  `%{name, type, data}` (inline ones also `title`); `headers`, a map of more message headers (ASCII).
  """
  @spec send(String.t(), [String.t()], String.t(), String.t(), keyword) ::
          :ok | {:error, String.t()}
  def send(url, to, subject, text, parts \\ []) do
    with {:ok, cfg} <- parse(url),
         :ok <- recipients(to) do
      session(cfg, to, message(cfg.from, to, subject, text, parts))
    end
  end

  @doc "Whether `s` is an address this client accepts."
  @spec address?(term()) :: boolean()
  def address?(s), do: is_binary(s) and byte_size(s) <= 254 and Regex.match?(@addr, s)

  defp recipients(to) do
    if to != [] and length(to) <= @max_rcpt and Enum.all?(to, &address?/1),
      do: :ok,
      else: {:error, "smtp: 1..#{@max_rcpt} valid recipients needed"}
  end

  defp parse(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: s, host: h} = u} when s in ["smtp", "smtps"] and h not in [nil, ""] ->
        {user, pass} = userinfo(u.userinfo)
        from = URI.decode_query(u.query || "")["from"] || "ket@" <> h

        if address?(from),
          do:
            {:ok,
             %{
               tls: s == "smtps",
               host: h,
               port: u.port || if(s == "smtps", do: 465, else: 587),
               user: user,
               pass: pass,
               from: from
             }},
          else: {:error, "smtp: invalid from address"}

      _ ->
        {:error, "smtp: KET_SMTP_URL must be smtp:// or smtps://"}
    end
  end

  defp userinfo(nil), do: {nil, nil}

  defp userinfo(info) do
    case String.split(info, ":", parts: 2) do
      [u, p] -> {URI.decode(u), URI.decode(p)}
      [u] -> {URI.decode(u), ""}
    end
  end

  # -- the session

  defp session(cfg, to, data) do
    case connect(cfg) do
      {:ok, conn} ->
        try do
          dialog(conn, cfg, to, data)
        after
          close(conn)
        end

      {:error, _} ->
        {:error, "smtp: cannot connect"}
    end
  end

  defp dialog(conn, cfg, to, data) do
    with {:ok, _} <- reply(conn, 220),
         {:ok, caps} <- cmd(conn, "EHLO ket", 250),
         {:ok, conn} <- starttls(conn, cfg, caps),
         :ok <- auth(conn, cfg),
         {:ok, _} <- cmd(conn, "MAIL FROM:<#{cfg.from}>", 250),
         :ok <- rcpt(conn, to),
         {:ok, _} <- cmd(conn, "DATA", 354),
         {:ok, _} <- cmd(conn, [data, "\r\n."], 250) do
      cmd(conn, "QUIT", 221)
      :ok
    end
  end

  defp starttls({:tcp, sock} = conn, %{tls: false} = cfg, caps) do
    if Enum.any?(caps, &String.starts_with?(String.upcase(&1), "STARTTLS")) do
      with {:ok, _} <- cmd(conn, "STARTTLS", 220),
           {:ok, tls} <- tls(:ssl.connect(sock, sock_opts() ++ tls_opts(cfg), @timeout)),
           conn = {:ssl, tls},
           {:ok, _} <- cmd(conn, "EHLO ket", 250) do
        {:ok, conn}
      end
    else
      {:ok, conn}
    end
  end

  defp starttls(conn, _cfg, _caps), do: {:ok, conn}

  defp tls({:ok, _} = ok), do: ok
  defp tls({:error, _}), do: {:error, "smtp: TLS handshake failed"}

  defp auth(_conn, %{user: nil}), do: :ok

  defp auth(conn, cfg) do
    token = Base.encode64(<<0, cfg.user::binary, 0, cfg.pass::binary>>)

    case cmd(conn, "AUTH PLAIN " <> token, 235) do
      {:ok, _} -> :ok
      e -> e
    end
  end

  defp rcpt(conn, to) do
    Enum.reduce_while(to, :ok, fn addr, :ok ->
      case cmd(conn, "RCPT TO:<#{addr}>", [250, 251]) do
        {:ok, _} -> {:cont, :ok}
        e -> {:halt, e}
      end
    end)
  end

  defp cmd(conn, line, expect) do
    case send_line(conn, [line, "\r\n"]) do
      :ok -> reply(conn, expect)
      {:error, _} -> {:error, "smtp: connection lost"}
    end
  end

  # a reply: `NNN-text` lines until `NNN text`; `{:ok, [text]}` when the code is expected
  defp reply(conn, expect, acc \\ []) do
    case recv(conn) do
      {:ok, <<code::binary-3, sep, rest::binary>>} ->
        acc = [String.trim_trailing(rest) | acc]

        cond do
          sep == ?- -> reply(conn, expect, acc)
          String.to_integer(code) in List.wrap(expect) -> {:ok, Enum.reverse(acc)}
          true -> {:error, "smtp: server replied " <> code}
        end

      _ ->
        {:error, "smtp: no reply"}
    end
  rescue
    ArgumentError -> {:error, "smtp: malformed reply"}
  end

  defp connect(%{tls: true} = cfg),
    do:
      wrap(
        :ssl,
        :ssl.connect(to_charlist(cfg.host), cfg.port, sock_opts() ++ tls_opts(cfg), @timeout)
      )

  defp connect(cfg),
    do: wrap(:tcp, :gen_tcp.connect(to_charlist(cfg.host), cfg.port, sock_opts(), @timeout))

  defp wrap(kind, {:ok, s}), do: {:ok, {kind, s}}
  defp wrap(_kind, e), do: e

  defp sock_opts, do: [mode: :binary, active: false, packet: :line]

  defp tls_opts(cfg),
    do: [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      server_name_indication: to_charlist(cfg.host),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

  defp send_line({:tcp, s}, data), do: :gen_tcp.send(s, data)
  defp send_line({:ssl, s}, data), do: :ssl.send(s, data)

  defp recv({:tcp, s}), do: :gen_tcp.recv(s, 0, @timeout)
  defp recv({:ssl, s}), do: :ssl.recv(s, 0, @timeout)

  defp close({:tcp, s}), do: :gen_tcp.close(s)
  defp close({:ssl, s}), do: :ssl.close(s)

  # -- the message

  defp message(from, to, subject, text, parts) do
    date = Calendar.strftime(DateTime.utc_now(), "%a, %d %b %Y %H:%M:%S +0000")
    id = Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    domain = from |> String.split("@") |> List.last()

    headers = [
      "From: #{from}",
      "To: #{Enum.join(to, ", ")}",
      "Subject: =?UTF-8?B?#{Base.encode64(header(subject))}?=",
      "Date: #{date}",
      "Message-ID: <#{id}@#{domain}>",
      "MIME-Version: 1.0"
      | for({k, v} <- parts[:headers] || %{}, do: String.replace("#{k}: #{v}", ["\r", "\n"], " "))
    ]

    {part_headers, content} = mime(text, parts[:inline] || [], parts[:attachments] || [])

    body =
      content
      # a lone CR is a line break too: `<CR>.<CRLF>` must not end DATA early (SMTP smuggling)
      |> String.split(~r/\r\n?|\n/)
      |> Enum.map(fn
        "." <> _ = l -> "." <> l
        l -> l
      end)

    Enum.join(headers ++ part_headers ++ [""] ++ body, "\r\n")
  end

  # a MIME part is `{headers, body}`; plain text alone stays a one-part message
  defp mime(text, [], []), do: text_part(text)

  defp mime(text, inline, attachments) do
    main =
      if inline == [],
        do: text_part(text),
        else:
          multipart("related", [
            multipart("alternative", [text_part(text), html_part(text, inline)])
            | Enum.map(inline, &file_part(&1, "inline"))
          ])

    if attachments == [],
      do: main,
      else: multipart("mixed", [main | Enum.map(attachments, &file_part(&1, "attachment"))])
  end

  defp text_part(text),
    do: {["Content-Type: text/plain; charset=utf-8", "Content-Transfer-Encoding: 8bit"], text}

  defp html_part(text, inline) do
    imgs =
      for f <- inline do
        t = html(f[:title] || f.name)

        ~s(<p style="font:600 14px sans-serif;margin:16px 0 4px">#{t}</p>) <>
          ~s(<img src="cid:#{token(f.name)}" alt="#{t}" style="max-width:100%">)
      end

    body =
      ~s(<html><body><div style="font:14px sans-serif;white-space:pre-wrap">#{html(text)}</div>) <>
        Enum.join(imgs, "\n") <> "</body></html>"

    {["Content-Type: text/html; charset=utf-8", "Content-Transfer-Encoding: 8bit"], body}
  end

  defp file_part(f, disposition) do
    name = f.name |> to_string() |> String.replace(~r/[^A-Za-z0-9._\- ]/, "_")

    headers =
      [
        ~s(Content-Type: #{header(f.type)}; name="#{name}"),
        "Content-Transfer-Encoding: base64",
        ~s(Content-Disposition: #{disposition}; filename="#{name}")
      ] ++ if(disposition == "inline", do: ["Content-ID: <#{token(f.name)}>"], else: [])

    {headers, f.data |> Base.encode64() |> wrap76()}
  end

  defp multipart(subtype, parts) do
    b = "=_ket_" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)

    body =
      Enum.map_join(parts, "\r\n", fn {h, content} ->
        Enum.join(["--" <> b | h] ++ ["", content], "\r\n")
      end) <> "\r\n--#{b}--"

    {[~s(Content-Type: multipart/#{subtype}; boundary="#{b}")], body}
  end

  defp wrap76(b64), do: for(<<line::binary-size(76) <- b64>>, do: line) |> tail76(b64)

  defp tail76(lines, b64) do
    rest = binary_part(b64, 76 * length(lines), byte_size(b64) - 76 * length(lines))
    Enum.join(if(rest == "", do: lines, else: lines ++ [rest]), "\r\n")
  end

  # content ids are caller data: letters, digits and ._- only (file names also keep spaces)
  defp token(name), do: name |> to_string() |> String.replace(~r/[^A-Za-z0-9._\-]/, "_")

  defp html(s),
    do:
      s
      |> to_string()
      |> String.replace(["&", "<", ">", ~s(")], fn
        "&" -> "&amp;"
        "<" -> "&lt;"
        ">" -> "&gt;"
        ~s(") -> "&quot;"
      end)

  defp header(s), do: s |> String.replace(["\r", "\n"], " ") |> String.slice(0, 200)
end
