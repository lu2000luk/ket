defmodule KetWeb.Preferences do
  @moduledoc """
  The Ket-hosted preference center and unsubscribe pages (05 §11.8, §12.3, OD-51, RFC 8058): server-rendered HTML
  without JavaScript or a session; the signed `{env, usr, exp[, topic]}` token of `Ket.Messaging.Links` is the only
  credential (404 when bad or expired).

    * `GET /p/v1/prefs/<token>`: the project's subscription topics per channel with the user's status (region
      defaults applied, `Ket.Messaging.Subscriptions.for_user/4`) and "unsubscribe from all"; `POST` saves (source
      `preference_center`) and commits before it answers with the saved page.
    * `GET /p/v1/u/<token>`: asks to confirm (a GET never unsubscribes: mail scanners open links); `POST`
      unsubscribes synchronously (source `one_click`): from the message's topic when the token names one that
      still exists, else from all marketing. A mail client's RFC 8058 POST (`List-Unsubscribe=One-Click`) gets an
      empty `200`.

  Pages show the project name and the env's `preference_center` branding (logo, accent color).

  A token minted for a message carries its delivery id (22 §6.1, #420): an unsubscribe through it, or a preference
  center save opting out of the message's own topic and channel (or "unsubscribe from all"), moves that delivery to
  `unsubscribed` (reason `one_click` or `preference_center`), so broadcast stats attribute the opt-out to its run.
  """
  import Plug.Conn

  alias Ket.Messaging.{Deliveries, Links, Send, Settings, Subscriptions}
  alias Plug.Conn.Query

  @max_body 65_536
  @channels %{
    "email" => "Email",
    "in_app" => "In-app",
    "slack" => "Slack",
    "discord" => "Discord",
    "webhook" => "Webhook"
  }

  @spec call(Plug.Conn.t(), String.t(), String.t()) :: Plug.Conn.t()
  def call(%{method: m} = conn, kind, token) when m in ["GET", "HEAD", "POST"] do
    case target(token) do
      {:ok, t} -> handle(conn, m, kind, t)
      :error -> page(conn, 404, nil, [h1("This link is invalid or has expired.")])
    end
  end

  def call(conn, _kind, _token),
    do: conn |> put_resp_header("allow", "GET, POST") |> send_resp(405, "")

  defp target(token) do
    with {:ok, %{env_id: env_id} = t} <- Links.verify_user_token(token),
         %{deleted_at: nil} = env <- Ket.Tenancy.get_environment(env_id),
         %{} = project <- Ket.Tenancy.get_project(env.project_id) do
      {:ok, Map.merge(t, %{env: env, project: project, token: token})}
    else
      _ -> :error
    end
  rescue
    # a token naming an id that is not a valid uuid for this install
    _ -> :error
  end

  # --- preference center ----------------------------------------------------------------------------------------

  defp handle(conn, "POST", "prefs", t) do
    {params, conn} = form(conn)

    result =
      if params["action"] == "all",
        do: Subscriptions.unsubscribe_all(t.project.id, t.env.id, t.user_id, "preference_center"),
        else: save(t, params["s"])

    if result == :ok, do: attribute(t, "preference_center", opted_out(t, params))

    notice =
      case {result, params["action"]} do
        {:ok, "all"} -> "You’re unsubscribed from all marketing messages."
        {:ok, _} -> "Your preferences are saved."
        {{:error, _}, _} -> "Your preferences could not be saved. Please try again."
      end

    prefs_page(conn, t, notice)
  end

  defp handle(conn, _get, "prefs", t), do: prefs_page(conn, t, nil)

  # --- unsubscribe ------------------------------------------------------------------------------------------------

  defp handle(conn, "POST", "u", t) do
    {body, conn} = body(conn)
    topic = topic(t)

    result =
      if topic,
        do:
          Subscriptions.set_for_user(
            t.project.id,
            t.env.id,
            t.user_id,
            [%{topic: topic.key, status: "opted_out"}],
            "one_click"
          ),
        else: Subscriptions.unsubscribe_all(t.project.id, t.env.id, t.user_id, "one_click")

    if result == :ok, do: attribute(t, "one_click", :all)

    cond do
      String.contains?(body, "One-Click") and result == :ok ->
        conn |> no_store() |> send_resp(200, "")

      result == :ok ->
        what = if topic, do: [b(topic.name), " messages"], else: "marketing messages"

        page(conn, 200, t, [
          h1("You’re unsubscribed"),
          p(["You will no longer receive ", what, " from ", b(t.project.name), "."]),
          prefs_link(t, "Manage preferences")
        ])

      true ->
        page(conn, 500, t, [h1("Something went wrong."), p("Please try again.")])
    end
  end

  defp handle(conn, _get, "u", t) do
    topic = topic(t)
    what = if topic, do: [b(topic.name), " messages"], else: "marketing messages"

    page(conn, 200, t, [
      h1("Unsubscribe"),
      p(["Stop receiving ", what, " from ", b(t.project.name), "?"]),
      ~s(<form method="post" class="actions">),
      ~s(<button type="submit" class="primary">Unsubscribe</button>),
      prefs_link(t, "Manage preferences"),
      "</form>"
    ])
  end

  # the opt-out goes on the token's delivery (best effort: the page never fails over the stats)
  defp attribute(%{delivery_id: dlv} = t, reason, only) when is_binary(dlv) do
    Deliveries.unsubscribed(dlv, t.env.id, t.user_id, reason, only)
  rescue
    _ -> :ok
  end

  defp attribute(_t, _reason, _only), do: :ok

  # what a preference center save opted out of: everything for "all", else the unchecked rows
  defp opted_out(_t, %{"action" => "all"}), do: :all

  defp opted_out(%{delivery_id: dlv} = t, params) when is_binary(dlv) do
    checked = if is_map(params["s"]), do: params["s"], else: %{}
    for row <- rows(t), not on?(checked, row), do: {row.topic, row.channel}
  end

  defp opted_out(_t, _params), do: []

  # the token's topic when the project still has it
  defp topic(%{topic: key, project: project}) when is_binary(key) do
    case Subscriptions.get_topic(project.id, key) do
      {:ok, topic} -> topic
      _ -> nil
    end
  end

  defp topic(_t), do: nil

  # every topic and channel the page showed: checked → opted_in, absent → opted_out
  defp save(t, checked) do
    checked = if is_map(checked), do: checked, else: %{}

    choices =
      for row <- rows(t),
          do: %{
            topic: row.topic,
            channel: row.channel,
            status: if(on?(checked, row), do: "opted_in", else: "opted_out")
          }

    if choices == [],
      do: :ok,
      else:
        Subscriptions.set_for_user(
          t.project.id,
          t.env.id,
          t.user_id,
          choices,
          "preference_center"
        )
  end

  defp on?(checked, %{topic: topic, channel: ch}),
    do: match?(%{^topic => %{^ch => v}} when v in ["1", "on"], checked)

  defp rows(t) do
    opt_in? = Send.opt_in_required?(t.env, t.user_id)
    Subscriptions.for_user(t.project.id, t.env.id, t.user_id, opt_in?)
  end

  defp prefs_page(conn, t, notice) do
    all? = Subscriptions.unsubscribed_all?(t.env.id, t.user_id)
    topics = t |> rows() |> Enum.group_by(&{&1.topic, &1.name}) |> Enum.sort()

    page(conn, 200, t, [
      h1("Subscription preferences"),
      if(notice, do: [~s(<p class="notice" role="status">), esc(notice), "</p>"], else: []),
      if(all? and notice == nil,
        do: [
          ~s(<p class="notice">),
          "You’re unsubscribed from all marketing messages. Turn a topic on to receive it again.",
          "</p>"
        ],
        else: []
      ),
      ~s(<form method="post">),
      topics_list(topics, all?),
      ~s(<div class="actions">),
      if(topics == [],
        do: [],
        else: ~s(<button type="submit" name="action" value="save" class="primary">Save</button>)
      ),
      ~s(<button type="submit" name="action" value="all">Unsubscribe from all</button>),
      "</div></form>"
    ])
  end

  defp topics_list([], _all?), do: p("There are no topics to choose from.")

  defp topics_list(topics, all?) do
    [
      ~s(<ul class="topics">),
      for {{key, name}, rows} <- topics do
        [
          ~s(<li><span class="name">),
          esc(name),
          ~s(</span><span class="channels">),
          for(r <- rows, do: checkbox(key, r, all?)),
          "</span></li>"
        ]
      end,
      "</ul>"
    ]
  end

  defp checkbox(key, r, all?) do
    id = "s-" <> key <> "-" <> r.channel
    checked = if r.status == "opted_in" and not all?, do: " checked", else: ""

    [
      ~s(<label for="),
      esc(id),
      ~s("><input type="checkbox" id="),
      esc(id),
      ~s(" name="s[),
      esc(key),
      "][",
      esc(r.channel),
      ~s(]" value="1"),
      checked,
      ~s(><span>),
      esc(Map.get(@channels, r.channel, r.channel)),
      "</span></label>"
    ]
  end

  # --- request ----------------------------------------------------------------------------------------------------

  defp form(conn) do
    {body, conn} = body(conn)

    params =
      try do
        Query.decode(body)
      rescue
        _ -> %{}
      end

    {params, conn}
  end

  defp body(conn) do
    case read_body(conn, length: @max_body) do
      {:ok, body, conn} -> {body, conn}
      {:more, _partial, conn} -> {"", conn}
      {:error, _} -> {"", conn}
    end
  end

  # --- HTML -------------------------------------------------------------------------------------------------------

  # every interpolated value goes through esc/1; the CSP forbids scripts
  # sobelow_skip ["XSS.SendResp"]
  defp page(conn, status, t, body) do
    brand = if t, do: Settings.get(t.env)["preference_center"] || %{}, else: %{}
    name = if t, do: t.project.name, else: nil

    html = [
      ~s(<!doctype html><html lang="en"><head><meta charset="utf-8">),
      ~s(<meta name="viewport" content="width=device-width, initial-scale=1">),
      ~s(<meta name="robots" content="noindex">),
      "<title>",
      esc(if(name, do: name <> " · Preferences", else: "Preferences")),
      "</title><style>",
      css(brand["accent_color"]),
      "</style></head><body><main>",
      header(name, brand["logo_url"]),
      body,
      "</main></body></html>"
    ]

    conn
    |> no_store()
    |> put_resp_header("content-type", "text/html; charset=utf-8")
    |> put_resp_header(
      "content-security-policy",
      "default-src 'none'; style-src 'unsafe-inline'; img-src https:; form-action 'self'; " <>
        "frame-ancestors 'none'; base-uri 'none'"
    )
    |> put_resp_header("x-content-type-options", "nosniff")
    |> send_resp(status, if(conn.method == "HEAD", do: "", else: html))
  end

  defp header(nil, _logo), do: []

  defp header(name, logo) when is_binary(logo),
    do: [~s(<header><img src="), esc(logo), ~s(" alt="), esc(name), ~s(" height="28"></header>)]

  defp header(name, _logo), do: [~s(<header class="project">), esc(name), "</header>"]

  defp prefs_link(t, label),
    do: [
      ~s(<a class="link" href="),
      esc(
        Links.base() <>
          "/p/v1/prefs/" <>
          Links.user_token(t.env.id, t.user_id, DateTime.utc_now(), nil, t[:delivery_id])
      ),
      ~s(">),
      esc(label),
      "</a>"
    ]

  defp no_store(conn),
    do:
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("referrer-policy", "no-referrer")

  defp h1(text), do: ["<h1>", esc(text), "</h1>"]
  defp p(content) when is_binary(content), do: ["<p>", esc(content), "</p>"]
  defp p(content), do: ["<p>", content, "</p>"]
  defp b(text), do: ["<strong>", esc(text), "</strong>"]
  defp esc(text), do: Plug.HTML.html_escape_to_iodata(to_string(text))

  # a custom accent keeps its readable text color in both schemes; the default follows the scheme
  defp css(accent) do
    {light, dark} =
      if is_binary(accent),
        do: {"--accent:#{accent};--on-accent:#{on(accent)}", "--accent:#{accent}"},
        else: {"--accent:#1c1917;--on-accent:#fff", "--accent:#f5f5f4;--on-accent:#1c1917"}

    """
    :root{--bg:#fafaf9;--card:#fff;--fg:#1c1917;--muted:#57534e;--line:#e7e5e4;#{light};color-scheme:light dark}
    @media (prefers-color-scheme:dark){:root{--bg:#0c0a09;--card:#1c1917;--fg:#f5f5f4;--muted:#a8a29e;--line:#292524;#{dark}}}
    *{box-sizing:border-box}
    body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.5 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;-webkit-font-smoothing:antialiased}
    main{max-width:520px;margin:48px auto;padding:28px;background:var(--card);border:1px solid var(--line);border-radius:12px}
    @media (max-width:560px){main{margin:16px;padding:20px}}
    header{margin-bottom:20px}header img{display:block;max-width:180px;height:28px;width:auto}
    header.project{font-weight:600;color:var(--muted);font-size:14px}
    h1{font-size:20px;line-height:1.3;margin:0 0 12px;font-weight:600;letter-spacing:-.01em;text-wrap:balance}
    p{margin:0 0 16px;color:var(--muted)}p strong{color:var(--fg);font-weight:600}
    .notice{padding:10px 12px;border:1px solid var(--line);border-radius:8px;color:var(--fg)}
    .topics{list-style:none;margin:0 0 20px;padding:0;border-top:1px solid var(--line)}
    .topics li{display:flex;flex-wrap:wrap;gap:8px 16px;align-items:center;justify-content:space-between;padding:12px 0;border-bottom:1px solid var(--line)}
    .name{font-weight:500;overflow-wrap:anywhere;min-width:0}
    .channels{display:flex;flex-wrap:wrap;gap:4px 16px}
    label{display:inline-flex;gap:6px;align-items:center;cursor:pointer;color:var(--muted);font-size:14px;min-height:32px}
    input[type=checkbox]{width:16px;height:16px;margin:0;accent-color:var(--accent)}
    .actions{display:flex;flex-wrap:wrap;gap:8px 12px;align-items:center}
    button{font:inherit;font-size:14px;font-weight:500;min-height:36px;padding:0 14px;border-radius:8px;border:1px solid var(--line);background:transparent;color:var(--fg);cursor:pointer}
    button.primary{background:var(--accent);border-color:var(--accent);color:var(--on-accent)}
    button:focus-visible,a:focus-visible,input:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
    .link{color:var(--muted);font-size:14px}
    """
  end

  # black or white text on a #rrggbb background (WCAG relative luminance)
  defp on("#" <> hex) do
    [r, g, b] =
      for <<c::binary-size(2) <- hex>> do
        v = String.to_integer(c, 16) / 255
        if v <= 0.03928, do: v / 12.92, else: :math.pow((v + 0.055) / 1.055, 2.4)
      end

    if 0.2126 * r + 0.7152 * g + 0.0722 * b > 0.179, do: "#000", else: "#fff"
  end
end
