defmodule KetWeb.Edge.Flags do
  @moduledoc """
  `/f/v1` (05 §6.2): remote flag evaluation, the SDK rule payload and explicit exposures, with a `ket_pk_` or
  `ket_sk_` key in `authorization: Bearer …` and an optional `ket-user-token`. Every request takes an in-flight
  slot (`Ket.Ingest.Inflight`) and a token: evaluation and rules from the key's (and for pk the IP's) own flag
  bucket (`Ket.Ingest.RateLimit.check_flags/2`), exposures and overrides from the ingest bucket (an exposure
  batch takes one per item).

  | Route | Auth | Body → response |
  |---|---|---|
  | `POST /f/v1/evaluate` | pk (+ token) or sk | `{"context", "keys"?, "client_only"?, "exposures"?: "auto" \\| "all" \\| "none", "include"?: ["surveys", "offers", "messages", "inbox", "ui"], "ui_preview"?, "ui_platform"?: "web" \| "android"}` → `{"version", "flags": {key: result}, "surveys"?, "offers"?, "messages"?, "inbox"?, "ui"?, "ui_look"?}` |
  | `GET /f/v1/rules` | sk | the §4.3 payload, gzip (`content-encoding: gzip` unless the client does not accept it); `ETag`, `If-None-Match` → 304 |
  | `POST /f/v1/exposures` | pk (+ token) or sk | `{"context", "exposures": [{"key", "variant", "reason"?, "ruleId"?, "fv"?, "unit"?, "ts"?}]}` → `{"accepted"}` |
  | `POST /f/v1/overrides` | sk | `{"user": {"appId"}, "key", "variant" \\| null,"ttlMs"?}` → `{"key", "variant", "expiresAt"}` |
  | `POST /f/v1/ui/props` | pk (+ token) or sk | `{"slot", "context"?, "ui_preview"?}` → `{"props", "source": "script" \| "static", "reason"?}` (19 §8, `Ket.UiKit.Props`: the `ui.props:<item path>` hook of the UI bound to the slot, fail-open) |
  | `GET /f/v1/bootstrap` | pk or sk (`?region=` for an SSR bootstrap; `?include=ui&anonymous_id=&app_id=&locale=&ui_preview=&ui_platform=`) | → `{"consent_region", "consent_mode", "gpc", "banner", "tracing", "ui"?}` (06 §5.3.1, `Ket.Compliance.Banner.bootstrap/2`; `banner.look` is the widget studio's look; `tracing` the env's SDK tracing settings, 21 §6.1) |

  `/f/v1/overrides` is the server SDK's `setUserOverride` (05 §19): the Op `flags.set_user_override` (or, with
  `"variant": null`, `flags.clear_user_override`) run as the key, audited like any API call.

  A result is `Ket.Flags.Eval.Result.json/1`: `value`, `variant`, `reason`, `reasonDetail`, `ruleId`, `fv`, `id`,
  `experimentId`, `errorCode` (nil fields left out) and `enum` (enum flags: the declared members, R-14). A pk sees
  only `client_visible` flags: a requested key it may not see is left out exactly like an unknown one. An sk may ask
  for the same set with `"client_only": true` (SSR bootstrap, 05 §6.5); it stays trusted. Identity and
  context filling are `Ket.Flags.Snapshot.evaluate_all/3` (01 §4.7: `UNVERIFIED` for `server`-locality flags
  without a valid token for `context.user.appId`); the edge adds `request.ip`, `request.userAgent` and
  `geo.country` (`Ket.Ingest.Region`). `include: ["surveys"]` adds `surveys`, the surveys the user may see now
  (06 §3.5, `Ket.Feedback.Surveys.for_request/3`: at most one; serving it records `$survey_last_shown` after the
  response). `include: ["offers"]` adds `offers`, the user's active offer grants (05 §11.7,
  `Ket.Growth.Offers.for_request/3`: a pk, or an sk with `client_only`, sees client-visible offers only; an
  unverified pk caller claiming an `appId` gets `[]`). `include: ["messages"]` adds `messages`, the in-app messages
  eligible now, and `"inbox"` adds `inbox`, the user's inbox (05 §11.6, `Ket.Messaging.InApp.for_request/3`, SDK
  form `InApp.wire/4`; `[]` for a claimed `appId` without a valid user token); nothing is recorded (impressions
  come as `$message_shown` events). `include: ["ui"]` adds `ui`, the descriptors of
  the env's custom UIs (19 §7.1, `Ket.UiKit.Delivery.descriptors/2`: variants resolved for the user, whose flag
  exposures are recorded with source `ui`; a live `ui_preview` token's version replaces its slot; `ui_platform`
  `android`, sent by the Android SDK's webview host (19 §7.7), keeps only items whose `platforms` include it), and `ui_look`
  (the env's widget look inputs); served surveys carry their `ui` (template and kit descriptors) whenever a UI is
  bound for them.

  Exposures (05 §7.1) become `$flag_exposure` events through `Ket.Ingest.append_events/3` (consent, then the WAL;
  `Ket.Ingest.Rows` routes them to `flag_exposures`), deduplicated per node for 1 h per (env, unit, flag, variant).
  `evaluate` records them after the response is sent: `auto` (default) for the flags named in `keys` (a caller
  naming flags is reading them, 05 §7.1; one evaluating everything, a client SDK, logs its own exposures on read),
  `all` for every returned flag, `none` for none (Ket SDKs send it: they log on read); never
  for a flag with `track: false`, an `ERROR` or an `UNVERIFIED` result. `POST /f/v1/exposures` answers after the WAL
  ack; items naming a flag the caller cannot see, one with `track: false` or a variant the flag lacks are skipped, and an unverified pk
  caller's items carry no experiment.
  """
  import Plug.Conn

  alias Ket.Compliance.{Banner, Consent}
  alias Ket.{Error, Ingest, Keys}
  alias Ket.Feedback.Surveys
  alias Ket.Flags.Eval.Result
  alias Ket.Flags.Snapshot
  alias Ket.Growth.Offers
  alias Ket.Ingest.{Dedup, Inflight, RateLimit}
  alias Ket.Messaging.InApp
  alias Ket.Scripts.FlagHook
  alias Ket.UiKit.Delivery
  alias Ket.UiKit.Props, as: UiProps
  alias KetWeb.Plugs.ClientIP
  alias KetWeb.Problem

  @max_body 262_144
  @max_items 1000
  @dedupe_ms 3_600_000
  @modes ~w(auto all none)
  # 19 §7.7: the clients a custom UI can render on
  @ui_platforms ~w(web android)

  @doc "Serves a `/f/v1/…` request."
  def call(%{path_info: ["f", "v1" | path]} = conn) do
    case authenticate(conn) do
      {:ok, a} ->
        route(conn.method, path, conn, a)

      :error ->
        Problem.send(conn, Error.new(:unauthenticated, "a ket_pk_ or ket_sk_ key is required"))
    end
  end

  @doc """
  The caller's key (`Ket.Keys.authenticate_public/1`) plus its `ket-user-token` and raw `token`; shared with
  `KetWeb.Edge.OFREP`, which also accepts the key in `x-api-key` (`api_key: true`, OFREP's API-key scheme).
  """
  def authenticate(conn, opts \\ []) do
    token =
      case header(conn, "authorization") do
        "Bearer " <> t -> t
        nil -> if opts[:api_key], do: header(conn, "x-api-key")
        _ -> nil
      end

    ip = client_ip(conn)

    case Keys.authenticate_public(token, ip) do
      {:ok, key} ->
        {:ok, Map.merge(key, %{user_token: header(conn, "ket-user-token"), token: token, ip: ip})}

      _ ->
        :error
    end
  end

  defp route("POST", ["evaluate"], conn, a), do: admit(conn, a, :flags, &evaluate/2)
  defp route("GET", ["bootstrap"], conn, a), do: admit(conn, a, :flags, &bootstrap/2)
  defp route("POST", ["ui", "props"], conn, a), do: admit(conn, a, :flags, &ui_props/2)

  defp route(_, path, conn, %{kind: :pk}) when path in [["rules"], ["overrides"]],
    do: Problem.send(conn, Error.new(:forbidden, "this endpoint needs a secret key"))

  defp route("GET", ["rules"], conn, a), do: admit(conn, a, :flags, &rules/2)
  defp route("POST", ["exposures"], conn, a), do: admit(conn, a, 1, &exposures/2)
  defp route("POST", ["overrides"], conn, a), do: admit(conn, a, 1, &overrides/2)

  defp route(_method, _path, conn, _a),
    do: Problem.send(conn, Error.new(:not_found, "no such route"))

  @doc """
  Rate bucket then in-flight admission around `handler.(conn, a)`, which returns `{conn, after_response}`; the
  in-flight slot is not held for the after-response work. `cost` is `:flags` (one token of the flag bucket) or a
  number of ingest tokens. Shared with `KetWeb.Edge.OFREP`.
  """
  def admit(conn, a, cost, handler) do
    with :ok <- rate(conn, a, cost),
         {conn, after_response} <- Inflight.run(fn -> handler.(conn, a) end) do
      after_response.()
      conn
    else
      :full ->
        conn
        |> put_resp_header("connection", "close")
        |> Problem.send(Error.new(:unavailable, "too many requests in flight", %{retry_after: 1}))

      {:error, %Error{} = e} ->
        Problem.send(conn, e)
    end
  end

  @doc "Takes `cost` tokens (`:flags`: one of the flag bucket); shared with `KetWeb.Edge.FlagStream`."
  def rate(conn, a, cost) do
    result =
      if cost == :flags,
        do: RateLimit.check_flags(a, client_ip(conn)),
        else: RateLimit.check(a, client_ip(conn), cost)

    case result do
      :ok ->
        :ok

      {:error, secs} ->
        {:error, Error.new(:rate_limited, "rate limit exceeded", %{retry_after: secs})}
    end
  end

  # --- consent bootstrap (06 §5.3.1): the region and mode a client's SDK and banner start from ---

  # a server key's own IP is the backend's: it names the end user's region itself (SSR), else none is known
  defp bootstrap(conn, a) do
    conn = fetch_query_params(conn)

    region =
      if a.kind == :sk,
        do: Ingest.Region.valid(conn.query_params["region"]),
        else: region(conn)

    body =
      Banner.bootstrap(Consent.config(a.env_id), %{
        region: region,
        gpc: header(conn, "sec-gpc") == "1"
      })

    # the widget studio's look styles the banner too (06 §3.6); nil keeps the banner's own defaults
    look = Ket.Feedback.banner_look(a.env_id)
    body = %{body | banner: Map.put(body.banner, :look, look)} |> Map.put(:tracing, tracing(a))
    q = conn.query_params

    {body, exposed, ctx} =
      if "ui" in String.split(q["include"] || "", ","),
        do: boot_ui(conn, a, body, q),
        else: {body, [], nil}

    {conn |> put_resp_header("cache-control", "private, no-store") |> json(200, body),
     fn -> record(conn, a, ctx, exposed, "ui") end}
  end

  # 21 §6.1: the env's zero-config tracing settings (only `enabled: false` while off), with the key's client slug
  # as the default `service.name`
  defp tracing(a) do
    case Ingest.EnvConfig.fetch(a.env_id) do
      {:ok, cfg} ->
        t = Ket.Otel.Tracing.effective(cfg.tracing)

        if t["enabled"] do
          client = cfg.key_clients[a.key_id]
          service = client && Enum.find_value(cfg.clients, fn {s, id} -> id == client && s end)
          Map.merge(t, %{"service" => service, "otlp" => "/otlp/v1/traces"})
        else
          %{"enabled" => false}
        end

      {:error, _} ->
        %{"enabled" => false}
    end
  end

  # 19 §7.1: `?include=ui` (with the user as `anonymous_id` / `app_id` and `locale`, `ui_preview`) adds the UI
  # descriptors; a user's variants need the user
  defp boot_ui(conn, a, body, q) do
    user =
      %{"anonymousId" => str(q["anonymous_id"]), "appId" => str(q["app_id"])}
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    ctx = %{"user" => user, "locale" => str(q["locale"])}
    {ui, exposed} = ui(conn, a, ctx, Map.put(q, "ui_platform", platform(q["ui_platform"])))
    {Map.put(body, :ui, ui), exposed, ctx}
  end

  # --- custom UIs (19 §7.1): descriptors of the bound slots, variants resolved for the user ---

  defp ui(conn, a, ctx, q) do
    results = ui_variants(conn, a, ctx)
    variant = fn key -> results[key] && results[key].variant end

    ui =
      Delivery.descriptors(a.env_id,
        variant: variant,
        locale: locale(conn, ctx),
        preview: str(q["ui_preview"]),
        platform: q["ui_platform"]
      )

    {ui, for({_, r} <- results, r.variant != nil, do: r)}
  end

  defp ui_variants(conn, a, ctx) do
    case Delivery.variant_flags(a.env_id) do
      [] ->
        %{}

      keys ->
        # the binding names the flag: it is read on the server, visible to clients or not
        case Snapshot.evaluate_all(a.env_id, ctx,
               client_only: false,
               trusted: a.kind == :sk,
               user_token: a.user_token,
               keys: keys,
               request: facts(conn)
             ) do
          {:ok, _v, results} -> results
          _ -> %{}
        end
    end
  end

  # an unknown bootstrap value is the web, like an absent one
  defp platform(p) when p in @ui_platforms, do: p
  defp platform(_), do: nil

  defp locale(conn, ctx) do
    with nil <- str(ctx["locale"]),
         nil <- str(get_in(ctx, ["user", "props", "$locale"])),
         [h | _] <- get_req_header(conn, "accept-language") do
      h |> String.split([",", ";"]) |> hd() |> String.trim() |> str()
    else
      l when is_binary(l) -> String.slice(l, 0, 35)
      _ -> nil
    end
  end

  # 19 §8: the script-driven props of the UI bound to `slot`, for the request's user only (fail-open)
  defp ui_props(conn, a) do
    with {:ok, body, conn} <- body(conn),
         {:ok, b} <- decode(body),
         {:ok, ctx} <- context(b),
         {:slot, slot} when is_binary(slot) and slot != "" and byte_size(slot) <= 200 <-
           {:slot, b["slot"]},
         {:ui_preview, pv} when is_nil(pv) or is_binary(pv) <- {:ui_preview, b["ui_preview"]},
         {:ok, out} <-
           UiProps.for_slot(a.env_id, slot, ctx,
             trusted: a.kind == :sk,
             user_token: a.user_token,
             request: facts(conn),
             locale: locale(conn, ctx),
             preview: pv,
             request_id: KetWeb.RequestId.id(conn)
           ) do
      body = Map.take(out, ["props", "source", "reason"])
      {conn |> put_resp_header("cache-control", "private, no-store") |> json(200, body), &noop/0}
    else
      {:error, %Error{} = e} ->
        {Problem.send(conn, e), &noop/0}

      {:slot, _} ->
        {Problem.send(conn, invalid("slot must be a slot name")), &noop/0}

      {:ui_preview, _} ->
        {Problem.send(conn, invalid("ui_preview must be a uip_ token")), &noop/0}

      %Plug.Conn{} = sent ->
        {sent, &noop/0}
    end
  end

  defp with_ui(surveys, nil, _env_id, _locale), do: Enum.map(surveys, &Map.delete(&1, "ui_items"))

  defp with_ui(surveys, ui, env_id, locale) do
    for s <- surveys do
      {items, s} = Map.pop(s, "ui_items")

      case Delivery.survey_ui(ui, s["id"], items, env_id, locale) do
        nil -> s
        su -> Map.put(s, "ui", su)
      end
    end
  end

  defp put_some(body, _k, nil), do: body
  defp put_some(body, k, v), do: Map.put(body, k, v)

  defp put_ui(body, false, _ui, _a), do: body

  defp put_ui(body, true, ui, a),
    do: Map.merge(body, %{ui: ui || %{}, ui_look: Ket.Feedback.banner_look(a.env_id)})

  # --- evaluate ---

  defp evaluate(conn, a) do
    with {:ok, body, conn} <- body(conn),
         {:ok, req} <- evaluate_body(body),
         {:ok, version, results} <- run(conn, a, req.context, req.keys, req.client_only) do
      flags = Map.new(results, fn {k, r} -> {k, Result.json(r)} end)
      {surveys, shown} = surveys(conn, a, req)

      {ui, ui_exposed} =
        if "ui" in req.include or (surveys != nil and surveys != []),
          do:
            ui(conn, a, req.context, %{
              "ui_preview" => req.ui_preview,
              "ui_platform" => req.ui_platform
            }),
          else: {nil, []}

      body =
        %{version: version, flags: flags}
        |> put_some(
          :surveys,
          surveys && with_ui(surveys, ui, a.env_id, locale(conn, req.context))
        )
        |> put_ui("ui" in req.include, ui, a)
        |> Map.merge(messages(conn, a, req))

      conn = json(conn, 200, offers(a, req, body))

      exposed =
        case {req.mode, req.keys} do
          {"all", _} -> Map.values(results)
          {"auto", keys} when is_list(keys) -> Map.values(results)
          _ -> []
        end

      {conn,
       fn ->
         shown.()
         record(conn, a, req.context, exposed, "remote")
         record(conn, a, req.context, ui_exposed, "ui")
       end}
    else
      {:error, %Error{} = e} -> {Problem.send(conn, e), &noop/0}
      %Plug.Conn{} = sent -> {sent, &noop/0}
    end
  end

  @doc """
  `Ket.Flags.Snapshot.evaluate_all/3` for the caller: a pk gets only client-visible flags, untrusted, with its user
  token; the edge's request facts are added, and `flags.evaluate:<key>` hooks run (05 §4.4 step 9,
  `Ket.Scripts.FlagHook`). Shared with `KetWeb.Edge.OFREP`.
  """
  def run(conn, a, ctx, keys, client_only \\ false) do
    # 13 §15.2: `flags.snapshot` (the env's compiled flags, always a cache read) and one `flags.evaluate` for the
    # request's flags, linked to each flag's explain view (13 §15.5)
    Ket.Trace.span("flags.snapshot", fn -> Ket.Trace.cache_hit("flags_snapshot") end)

    Ket.Trace.span("flags.evaluate", fn ->
      result = evaluate(conn, a, ctx, keys, client_only)
      trace_flags(result)
      result
    end)
  end

  defp trace_flags({:ok, _v, results}) when is_map(results) do
    Ket.Trace.set(%{"ket.aggregate.count" => map_size(results)})
    Ket.Trace.link_ids("flag_explain", Map.keys(results))
  end

  defp trace_flags(_), do: :ok

  defp evaluate(conn, a, ctx, keys, client_only) do
    Snapshot.evaluate_all(a.env_id, ctx,
      client_only: a.kind == :pk or client_only,
      trusted: a.kind == :sk,
      user_token: a.user_token,
      keys: keys,
      request: facts(conn),
      hook:
        FlagHook.fun(a.env_id,
          request_id:
            KetWeb.RequestId.id(conn) || conn |> get_resp_header("x-request-id") |> List.first()
        )
    )
  end

  # 06 §3.5: `include: ["surveys"]` adds the surveys this user may see (at most one; serving it starts the cooldown)
  defp surveys(conn, a, %{include: include, context: ctx}) do
    if "surveys" in include,
      do:
        Surveys.for_request(a.env_id, ctx,
          trusted: a.kind == :sk,
          user_token: a.user_token,
          request: facts(conn)
        ),
      else: {nil, &noop/0}
  end

  # 05 §11.7: `include: ["offers"]` adds the user's active grants (client-visible ones for a pk)
  defp offers(a, %{include: include, context: ctx, client_only: co}, body) do
    if "offers" in include,
      do:
        Map.put(
          body,
          :offers,
          Offers.for_request(a.env_id, ctx,
            trusted: a.kind == :sk,
            user_token: a.user_token,
            client_only: a.kind == :pk or co
          )
        ),
      else: body
  end

  # 05 §11.6: `include: ["messages", "inbox"]`; only the asked keys are added
  defp messages(conn, a, %{include: include, context: ctx}) do
    case Enum.filter(include, &(&1 in ["messages", "inbox"])) do
      [] ->
        %{}

      asked ->
        a.env_id
        |> InApp.for_request(ctx,
          include: asked,
          trusted: a.kind == :sk,
          user_token: a.user_token,
          request: facts(conn)
        )
        |> Map.reject(&is_nil(elem(&1, 1)))
    end
  end

  defp evaluate_body(body) do
    with {:ok, b} <- decode(body),
         {:ok, ctx} <- context(b),
         {:ok, keys} <- keys(b["keys"]),
         {:mode, mode} when mode in @modes <- {:mode, b["exposures"] || "auto"},
         {:client_only, co} when is_boolean(co) <-
           {:client_only, Map.get(b, "client_only", false)},
         {:include, inc} when is_list(inc) <- {:include, Map.get(b, "include", [])},
         {:ui_preview, pv} when is_nil(pv) or is_binary(pv) <- {:ui_preview, b["ui_preview"]},
         {:ui_platform, pl} when pl in [nil | @ui_platforms] <- {:ui_platform, b["ui_platform"]} do
      {:ok,
       %{
         context: ctx,
         keys: keys,
         mode: mode,
         client_only: co,
         include: inc,
         ui_preview: pv,
         ui_platform: pl
       }}
    else
      {:error, _} = error -> error
      {:mode, _} -> {:error, invalid(~s(exposures must be "auto", "all" or "none"))}
      {:client_only, _} -> {:error, invalid("client_only must be a boolean")}
      {:include, _} -> {:error, invalid("include must be a list")}
      {:ui_preview, _} -> {:error, invalid("ui_preview must be a uip_ token")}
      {:ui_platform, _} -> {:error, invalid(~s(ui_platform must be "web" or "android"))}
    end
  end

  defp context(b) do
    case b["context"] || %{} do
      %{} = ctx -> {:ok, ctx}
      _ -> {:error, invalid("context must be an object")}
    end
  end

  defp keys(nil), do: {:ok, nil}

  defp keys(keys) when is_list(keys) and length(keys) <= @max_items do
    if Enum.all?(keys, &is_binary/1),
      do: {:ok, Enum.uniq(keys)},
      else: {:error, invalid("keys must be strings")}
  end

  defp keys(_), do: {:error, invalid("keys must list at most #{@max_items} flag keys")}

  # --- rules ---

  defp rules(conn, a) do
    case Snapshot.payload(a.env_id) do
      {:ok, p} ->
        etag = ~s("#{p.etag}")
        conn = put_resp_header(conn, "etag", etag)

        conn =
          cond do
            not_modified?(conn, etag) ->
              send_resp(conn, 304, "")

            gzip?(conn) ->
              conn
              |> put_resp_content_type("application/json")
              |> put_resp_header("content-encoding", "gzip")
              |> put_resp_header("vary", "accept-encoding")
              |> send_resp(200, p.gzip)

            true ->
              conn |> put_resp_header("vary", "accept-encoding") |> json(200, p.payload)
          end

        {conn, &noop/0}

      {:error, e} ->
        {Problem.send(conn, e), &noop/0}
    end
  end

  defp gzip?(conn) do
    case header(conn, "accept-encoding") do
      # no header: any coding is acceptable (RFC 9110 §12.5.3); SDKs send none
      nil -> true
      v -> v |> String.downcase() |> String.contains?("gzip")
    end
  end

  @doc "If-None-Match against `etag`, with the weak comparison (RFC 9110 §13.1.2)."
  def not_modified?(conn, etag) do
    case header(conn, "if-none-match") do
      nil ->
        false

      v ->
        v
        |> String.split(",")
        |> Enum.map(&(&1 |> String.trim() |> String.replace_prefix("W/", "")))
        |> Enum.any?(&(&1 == etag or &1 == "*"))
    end
  end

  # --- overrides (05 §19 setUserOverride) ---

  defp overrides(conn, a) do
    with {:ok, body, conn} <- body(conn),
         {:ok, b} <- decode(body),
         {:ok, actor} <- actor(a),
         {:ok, {op, params}} <- override_op(b, a.env_id),
         {:ok, r} <-
           Ket.Ops.run(op, actor, params,
             ip: client_ip(conn),
             user_agent: header(conn, "user-agent")
           ) do
      {json(conn, 200, %{key: b["key"], variant: r[:variant], expiresAt: r[:expires_at]}),
       &noop/0}
    else
      {:error, %Error{} = e} -> {Problem.send(conn, e), &noop/0}
      %Plug.Conn{} = sent -> {sent, &noop/0}
    end
  end

  defp actor(a) do
    case Keys.authenticate(a.token, "sdk", a[:ip]) do
      {:ok, actor} -> {:ok, actor}
      :error -> {:error, Error.new(:unauthenticated, "a ket_sk_ key is required")}
    end
  end

  defp override_op(%{"user" => %{"appId" => app}, "key" => key} = b, env_id)
       when is_binary(app) and is_binary(key) do
    base = %{"env_id" => env_id, "key" => key, "app_user_id" => app}

    case b["variant"] do
      nil ->
        {:ok, {"flags.clear_user_override", base}}

      v when is_binary(v) ->
        params = Map.put(base, "variant", v)
        params = if b["ttlMs"], do: Map.put(params, "ttl_ms", b["ttlMs"]), else: params
        {:ok, {"flags.set_user_override", params}}

      _ ->
        {:error, invalid("variant must be a variant key or null")}
    end
  end

  defp override_op(_b, _env_id),
    do: {:error, invalid(~s(the body needs "user": {"appId"} and "key"))}

  # --- exposures ---

  defp exposures(conn, a) do
    with {:ok, body, conn} <- body(conn),
         {:ok, b} <- decode(body),
         {:ok, ctx} <- context(b),
         {:ok, items} <- items(b["exposures"]),
         # the request already took one token
         :ok <- if(length(items) > 1, do: rate(conn, a, length(items) - 1), else: :ok),
         {:ok, flags} <- named_flags(a.env_id, items) do
      verified = verified?(a, ctx)
      results = Enum.flat_map(items, &item_result(&1, flags[&1["key"]], a, verified))

      case append(conn, a, ctx, results, "sdk") do
        :ok -> {json(conn, 200, %{accepted: length(results)}), &noop/0}
        {:error, e} -> {Problem.send(conn, e), &noop/0}
      end
    else
      {:error, %Error{} = e} -> {Problem.send(conn, e), &noop/0}
      %Plug.Conn{} = sent -> {sent, &noop/0}
    end
  end

  # only the flags the batch names (copying the whole env per batch is what `Snapshot.loaded/1` would do)
  defp named_flags(env_id, items) do
    items
    |> Enum.map(& &1["key"])
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, %{}}, fn k, {:ok, acc} ->
      case Snapshot.flag(env_id, k) do
        {:ok, _version, f} -> {:cont, {:ok, Map.put(acc, k, f)}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp items(items) when is_list(items) and items != [] and length(items) <= @max_items do
    if Enum.all?(items, &item?/1),
      do: {:ok, items},
      else: {:error, invalid(~s(each exposure needs a "key" and a "variant" string))}
  end

  defp items(_), do: {:error, invalid("exposures must list 1..#{@max_items} exposures")}

  defp item?(%{"key" => k, "variant" => v}) when is_binary(k) and is_binary(v), do: true
  defp item?(_), do: false

  # {result, ts}: only for a tracked flag the caller may see and one of its variants
  defp item_result(i, %{variants: _} = f, a, verified) do
    if recordable?(i, f, a) do
      [
        {%Result{
           key: i["key"],
           flag_id: f.id,
           variant: i["variant"],
           reason: short(i["reason"]),
           reason_detail: short(i["reasonDetail"]),
           # an unverified caller never had a server-evaluated result: its rule id would only poison guard arms
           rule_id: if(verified or not f.server, do: rule(short(i["ruleId"]), verified)),
           policy_model: policy_model(i["policyModel"]),
           flag_version: if(is_integer(i["fv"]), do: i["fv"], else: f.fv),
           experiment_id: if(verified, do: experiment(f.exp, i["ruleId"])),
           unit: str(i["unit"]),
           track: true
         }, i["ts"]}
      ]
    else
      []
    end
  end

  defp item_result(_i, _f, _a, _verified), do: []

  defp recordable?(i, f, a),
    do: f.track and (a.kind == :sk or f.client_visible) and Map.has_key?(f.variants, i["variant"])

  defp policy_model(m) when is_integer(m) and m >= 0, do: m
  defp policy_model(_), do: nil

  # only the server explores (Ket.Flags.Eval): an unverified caller cannot mark its exposure randomized for policy fits
  defp rule(id, false) when is_binary(id),
    do: if(String.ends_with?(id, "#explore"), do: nil, else: id)

  defp rule(id, _verified), do: id

  # client-reported labels land in LowCardinality columns; legit values are short
  defp short(s) when is_binary(s) and byte_size(s) <= 128, do: str(s)
  defp short(_), do: nil

  defp experiment(%{"id" => id, "rule" => rule}, rule) when is_binary(rule), do: id
  defp experiment(_, _), do: nil

  defp verified?(a, ctx) do
    case ctx["user"] do
      %{"appId" => app} when is_binary(app) -> Keys.verified?(a, a.user_token, app)
      _ -> a.kind == :sk
    end
  end

  @doc "Records the exposures of `results` (after the response: a failed append loses only analytics)."
  def record(_conn, _a, _ctx, [], _source), do: :ok

  def record(conn, a, ctx, results, source) do
    exposed =
      for r <- results, r.track and r.reason not in ["ERROR", "UNVERIFIED"], do: {r, nil}

    _ = append(conn, a, ctx, exposed, source)
    :ok
  end

  # `pairs`: [{result, ts | nil}]; no distinct id (neither appId nor anonymousId) records nothing
  defp append(conn, a, ctx, pairs, source) do
    user = if is_map(ctx["user"]), do: ctx["user"], else: %{}
    {anon, app} = {str(user["anonymousId"]), str(user["appId"])}
    verified = verified?(a, ctx)
    now = System.os_time(:millisecond)

    fresh =
      pairs
      |> Enum.map(fn {r, ts} ->
        {{:flag_exposure, r.unit || app || anon, r.key, r.variant}, r, ts}
      end)
      |> Enum.uniq_by(&elem(&1, 0))
      |> Enum.reject(fn {id, _, _} ->
        (anon == nil and app == nil) or Dedup.seen?(a.env_id, id)
      end)

    events =
      for {_, r, ts} <- fresh, do: event(r, anon, app, verified, source, time(ts, now))

    with :ok <- Ingest.append_events(a, events, facts_for_consent(conn)) do
      for {id, _, _} <- fresh, do: Dedup.put(a.env_id, id, @dedupe_ms)
      :ok
    end
  end

  defp event(r, anon, app, verified, source, ts) do
    props =
      %{
        "$flag" => r.key,
        "$flag_id" => r.flag_id,
        "$variant" => r.variant,
        "$reason" => r.reason,
        "$reason_detail" => r.reason_detail,
        "$rule_id" => r.rule_id,
        "$flag_version" => r.flag_version,
        "$experiment_id" => r.experiment_id,
        "$policy_model" => r.policy_model,
        "$unit" => r.unit,
        "$eval_source" => source
      }
      |> Map.reject(&is_nil(elem(&1, 1)))
      |> Jason.encode!()

    {"$flag_exposure", ts, anon, app, nil, nil, 0, Ecto.UUID.bingenerate(), props, nil, nil, [],
     [], verified}
  end

  defp time(ms, _now) when is_integer(ms) and ms > 0, do: ms
  defp time(_, now), do: now

  # --- request facts ---

  @doc "The edge's `request` (ip, userAgent) and `geo` (country) facts; shared with `KetWeb.Edge.FlagStream`."
  def facts(conn) do
    country =
      case region(conn) do
        r when is_binary(r) -> r |> String.split("-") |> hd()
        nil -> nil
      end

    %{
      "request" => %{"ip" => client_ip(conn), "userAgent" => header(conn, "user-agent")},
      "geo" => if(country, do: %{"country" => country}, else: %{})
    }
  end

  defp facts_for_consent(conn),
    do: %{
      ip: client_ip(conn),
      region: region(conn),
      gpc: header(conn, "sec-gpc") == "1",
      user_agent: header(conn, "user-agent")
    }

  defp region(conn), do: ClientIP.region(conn)

  # --- plumbing ---

  @doc "Reads the body (256 KiB); a too-large or timed-out body is answered here and returned as the sent conn."
  def body(conn) do
    # called inside the in-flight slot: a dripped body must not hold it past the deadline
    case Inflight.deadline(Inflight.body_deadline(), fn -> read_body(conn, length: @max_body) end) do
      {:ok, body, conn} ->
        {:ok, body, conn}

      {:more, _, conn} ->
        conn
        |> put_resp_header("connection", "close")
        |> Problem.send(Error.new(:payload_too_large, "the request body is too large"))

      {:error, _} ->
        Problem.send(conn, Error.new(:request_timeout, "the request body timed out"))
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, invalid("the body must be a JSON object")}
    end
  end

  defp str(s) when is_binary(s) and s != "", do: s
  defp str(_), do: nil

  defp noop, do: :ok

  defp invalid(msg), do: Error.new(:invalid_input, msg)

  defp client_ip(conn), do: ClientIP.ip(conn)

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()

  defp json(conn, status, body),
    do:
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
end
