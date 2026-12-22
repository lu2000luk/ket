defmodule Ket.Integrations.Kinds.Cap do
  @moduledoc """
  Kind `cap` (12 §8, #242): the proof-of-work CAPTCHA Cap, self-hosted as capd.

  **Statistics** (`event_source`) come from share links (`<capd>/share/<token>`, public, read-only) and/or a read-only
  API key (`Authorization: Bot <key>`). `sync/3` writes `imported_aggregates` (`Ket.Integrations.Imports.Aggregates`):

    * today every `poll_interval_s` in Cap's hourly buckets; a re-read bucket replaces its value;
    * yesterday once more after midnight UTC (Cap's day), which completes it;
    * at the first run, and after an outage longer than a day, the days before in Cap's daily buckets (`backfill`,
      `integrations.backfill`). A daily bucket never adds to a day held in hours: the hourly rows go first.
    * the average solve time and the counts per country are one value per day. The API key's `geo-stats` ignores the
      range, so a day's countries are the growth of the all-time counts since the first poll of that day.

  A share link does not name its site key: its data has the site key `share:<hash of the token>`; names are kept in the
  cursor (`names`), so renaming a key in Cap changes no stored row. The cursor per key: `complete` (the last whole day
  stored), `since` (the first day stored in hours).

  **Webhooks** (`alert_source`, scheme `cap`): `cap.event` and `cap.digest` start a poll right away. They are not
  counted themselves: capd sends only the events a webhook's conditions match and drops some under load, so counting
  them would disagree with Cap. `cap.security` opens an incident per advisory, the attack notices an incident that ends
  after half an hour of silence. Every request reaches the env's `webhooks.receive:<name>` handlers.

  **Tokens** (`token_verification`): `verify/2` asks `POST <capd>/<siteKey>/siteverify`.
  """
  @behaviour Ket.Integrations.Kind

  alias Ket.Integrations
  alias Ket.Integrations.{AlertSource, Http, Imports}
  alias Ket.Integrations.Imports.Aggregates
  alias Ket.Integrations.Kinds.Channels

  @timeout 10_000
  @share ~r"\A(https?://[^\s,]+?)/share/([A-Za-z0-9_-]{32})(?:[/?#][^\s,]*)?\z"
  @secret_ref ~r"\Ahttps://ket-secret\.invalid/"
  @token ~r"\A([A-Za-z0-9_-]{1,64}):[\x21-\x7e]{1,4000}\z"
  @site_key "^[A-Za-z0-9_-]{1,64}$"
  @day 86_400
  # capd repeats an attack notice at most every 15 minutes
  @attack_quiet_s 1800
  # an event may arrive every few milliseconds: one poll a minute is enough
  @event_poll_ms 60_000
  @attacks %{
    "cap.account_attack" =>
      {"Cap: attack on accounts", "Cap asks more logins for a code and makes its puzzles harder."},
    "cap.account_sms_fraud" =>
      {"Cap: possible SMS toll fraud",
       "Cap stopped making SMS codes for an IP address or network that asked for texts to many accounts or countries."},
    "cap.account_send_held" =>
      {"Cap: messages held", "Cap holds back codes an application asked it to send."}
  }

  @impl true
  def meta,
    do: %{
      title: "Cap",
      category: :analytics,
      description:
        "Challenge statistics from a share link or API key, token checks in scripts, security notices as incidents.",
      inbound: [scheme: :cap],
      docs: "docs/admin/integrations/cap.md"
    }

  @impl true
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "share_link" => %{
          "type" => "string",
          "title" => "Share links",
          "description" => "One per site key, separated by commas",
          # no single setting is required, but one of three is: the form starts with the usual one
          "x-open" => true,
          "maxLength" => 8192,
          "writeOnly" => true
        },
        "url" =>
          Map.merge(Channels.url("Cap server URL"), %{
            "description" => "Needed with an API key; default: the share link's server",
            "examples" => ["https://cap.example.com"]
          }),
        "api_key" => %{
          "type" => "string",
          "title" => "API key",
          "description" => "Read-only is enough",
          "maxLength" => 512,
          "writeOnly" => true
        },
        "site_keys" => %{
          "type" => "array",
          "title" => "Site keys",
          "description" =>
            "Only these are imported with the API key and accepted in token checks; default: all",
          "items" => %{"type" => "string", "pattern" => @site_key},
          "maxItems" => 200
        },
        "secret" => %{
          "type" => "string",
          "title" => "Site key secret",
          "description" =>
            "For token checks. Several keys: <site key>=<secret>, separated by commas",
          "maxLength" => 16_384,
          "writeOnly" => true
        },
        "env_id" => Imports.config_properties()["env_id"],
        "poll_interval_s" => %{
          "type" => "integer",
          "title" => "Poll every (seconds)",
          "minimum" => 60,
          "maximum" => 86_400,
          "default" => 300
        },
        "backfill" => %{
          "type" => "string",
          "title" => "History at the first import",
          "enum" => ["last91days", "alltime", "none"],
          "default" => "last91days"
        },
        "verify_timeout_ms" => %{
          "type" => "integer",
          "title" => "Token check timeout (ms)",
          "minimum" => 100,
          "maximum" => 10_000,
          "default" => 3000
        },
        "forward" => AlertSource.forward_property()
      }
    }

  @impl true
  def capabilities, do: ["event_source", "alert_source", "token_verification"]

  @impl true
  def validate(config, creds) do
    cond do
      Enum.any?(links(creds), &bad_link?/1) ->
        {:error,
         "a share link looks like https://cap.example.com/share/<32 characters>: copy it from the site key's Share menu in Cap"}

      creds["api_key"] != nil and config["url"] == nil ->
        {:error, "an API key needs the Cap server URL (url)"}

      creds["secret"] != nil and server(config, creds) == nil ->
        {:error, "token checks need the Cap server URL (url) or a share link"}

      not Enum.any?(["share_link", "api_key", "secret"], &creds[&1]) ->
        {:error,
         "set a share link or an API key to import statistics, or a site key secret to check tokens"}

      true ->
        :ok
    end
  end

  defp bad_link?(link), do: share(link) == :error and not (link =~ @secret_ref)

  @impl true
  def poll_interval_s(config, credential_keys) do
    if "api_key" in credential_keys or "share_link" in credential_keys,
      do: config["poll_interval_s"] || 300
  end

  @impl true
  def test(inst, _opts) do
    {sources, _names, errors} = sources(inst)

    case readable(sources, errors) do
      :ok ->
        {:ok, %{site_keys: length(sources), token_checks: inst.credentials["secret"] != nil}}

      {_, m} ->
        {:error, m}
    end
  end

  @impl true
  def health(inst, _opts) do
    # an attack notice has no "over": it ends when capd stops repeating it
    limit = DateTime.add(DateTime.utc_now(), -@attack_quiet_s)

    AlertSource.settle(inst, fn i ->
      i.dedup_key =~ ":attack:" and DateTime.compare(i.last_eval_at || i.started_at, limit) == :lt
    end)

    case sources(inst) do
      {[], _, []} ->
        :skip

      # a `failing` install is not polled: only when nothing can be read
      {sources, _, errors} ->
        with {:some, m} <- readable(sources, errors),
             do: {:degraded, m <> " (the others are imported)"}
    end
  end

  # `:ok`, `{:some, first error}` when only a part can be read, else `{:error, first error}`; stops when that is clear
  defp readable([], []), do: :ok

  defp readable(sources, errors) do
    sources
    |> Enum.reduce_while({false, List.first(errors)}, fn src, {read?, error} ->
      acc =
        case stats(src, "today") do
          {:ok, _} -> {true, error}
          {:error, m} -> {read?, error || "#{src.label}: #{m}"}
        end

      if match?({true, e} when is_binary(e), acc), do: {:halt, acc}, else: {:cont, acc}
    end)
    |> case do
      {true, nil} -> :ok
      {true, m} -> {:some, m}
      {false, m} -> {:error, m}
    end
  end

  # --- statistics ---------------------------------------------------------------------------------------------------

  @impl true
  def sync(inst, args, opts) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()
    keys = (args.cursor || %{})["keys"] || %{}

    with {:ok, env_id} <- Imports.env_id(inst),
         {sources, names, errors} = sources(inst),
         :ok <- some(sources, errors) do
      ctx = %{inst: inst, env: env_id, now: now, today: DateTime.to_date(now), args: args}

      sources
      |> Enum.map(&{&1, import_key(ctx, &1, keys[&1.dim] || %{})})
      |> outcome(errors, keys, names, now)
    end
  end

  # one site key that fails does not hold up the others
  defp outcome(results, errors, keys, names, now) do
    done = for {src, {:ok, st, rows}} <- results, do: {src.dim, st, rows}
    errors = errors ++ for {src, {:error, m}} <- results, do: "#{src.label}: #{m}"

    if done == [] do
      {:error, hd(errors)}
    else
      rows = done |> Enum.map(&elem(&1, 2)) |> Enum.sum()
      names = for {dim, %{"name" => n}, _} <- done, into: names, do: {dim, n}

      {:ok, %{"rows" => rows, "site_keys" => length(done), "errors" => errors},
       %{
         "pulled_at" => DateTime.to_unix(now, :millisecond),
         "keys" => Map.merge(keys, Map.new(done, fn {dim, st, _} -> {dim, st} end)),
         "names" => %{"site_key" => names}
       }}
    end
  end

  defp some([], []), do: {:error, "set a share link or an API key to import statistics"}
  defp some([], [m | _]), do: {:error, m}
  defp some(_sources, _errors), do: :ok

  defp import_key(%{args: %{kind: :backfill}} = ctx, src, st) do
    from = day_of(ctx.args.params["from"]) || ~D[1970-01-01]
    last = Date.add(ctx.today, -1)
    to = min_date(day_of(ctx.args.params["to"]) || last, last)
    # days held in hours stay as they are
    to = min_date(to, day_of(st["since"]) && Date.add(day_of(st["since"]), -1))

    with {:ok, n} <- history(ctx, src, from, to), do: {:ok, st, n}
  end

  defp import_key(ctx, src, st) do
    with {:ok, st, n} <- today(ctx, src, st),
         {:ok, st, m} <- before(ctx, src, st),
         do: {:ok, st, n + m}
  end

  defp today(ctx, src, st) do
    with {:ok, reply} <- stats(src, "today"),
         {:ok, countries, st} <- countries(ctx, src, "today", st),
         rows = hourly(ctx, src, reply) ++ countries,
         :ok <- write(ctx, rows, []) do
      {:ok, Map.merge(st, Map.reject(%{"name" => reply["name"]}, &is_nil(elem(&1, 1)))),
       length(rows)}
    end
  end

  # what precedes today and is not whole yet: yesterday in hours, the days before it in days
  defp before(ctx, src, st) do
    yesterday = Date.add(ctx.today, -1)
    complete = day_of(st["complete"])

    cond do
      complete != nil and Date.compare(complete, yesterday) != :lt -> {:ok, st, 0}
      # capd writes events in batches: the last minutes of a day arrive a little after midnight
      complete != nil and ctx.now.hour == 0 and ctx.now.minute < 10 -> {:ok, st, 0}
      true -> before(ctx, src, st, yesterday, complete)
    end
  end

  defp before(ctx, src, st, yesterday, complete) do
    from =
      cond do
        complete -> Date.add(complete, 1)
        ctx.inst.config["backfill"] == "none" -> yesterday
        true -> ~D[1970-01-01]
      end

    with {:ok, n} <- history(ctx, src, from, Date.add(yesterday, -1)),
         {:ok, reply} <- stats(src, "yesterday"),
         {:ok, countries, st} <- countries(ctx, src, "yesterday", st),
         rows = hourly(ctx, src, reply) ++ countries,
         :ok <- write(ctx, rows, []) do
      day = Date.to_iso8601(yesterday)
      {:ok, st |> Map.put_new("since", day) |> Map.put("complete", day), n + length(rows)}
    end
  end

  # daily buckets of the days `from`..`to`, in place of whatever those days hold
  defp history(ctx, src, from, to) do
    if Date.compare(from, to) == :gt do
      {:ok, 0}
    else
      with {:ok, reply} <- stats(src, history_range(ctx, from)),
           rows = ctx |> buckets(src, reply) |> Enum.filter(&day_in?(&1, from, to)),
           :ok <- write(ctx, rows, replace: {midnight(from), midnight(Date.add(to, 1))}),
           do: {:ok, length(rows)}
    end
  end

  defp day_in?(row, from, to) do
    d = DateTime.to_date(row.at)
    row.seconds == @day and Date.compare(d, from) != :lt and Date.compare(d, to) != :gt
  end

  defp history_range(ctx, from) do
    first? = from == ~D[1970-01-01] and ctx.args.kind == :sync

    if (first? and ctx.inst.config["backfill"] != "alltime") or Date.diff(ctx.today, from) <= 90,
      do: "last91days",
      else: "alltime"
  end

  # one day in hours plus its average solve time
  defp hourly(ctx, src, reply) do
    rows = buckets(ctx, src, reply)
    latency = get_in(reply, ["stats", "avgLatency"])

    with ms when is_number(ms) and ms > 0 <- latency, [%{at: at} | _] <- rows do
      day = midnight(DateTime.to_date(at))
      [row("cap.avg_latency", day, @day, %{"site_key" => src.dim}, ms) | rows]
    else
      _ -> rows
    end
  end

  @series %{
    "challenges" => "cap.challenges",
    "verified" => "cap.verified",
    "failed" => "cap.failed",
    "rateLimited" => "cap.rate_limited"
  }

  # zero counts are left out: nothing to add, and most hours of most keys are empty
  defp buckets(ctx, src, %{"chartData" => %{"bucketSize" => size, "data" => data}})
       when is_integer(size) and size > 0 and is_list(data) do
    for %{"bucket" => b} = p <- data,
        is_integer(b),
        {:ok, at} <- [DateTime.from_unix(b)],
        DateTime.compare(at, ctx.now) != :gt,
        {field, metric} <- @series,
        v = p[field],
        is_number(v) and v > 0,
        do: row(metric, at, size, %{"site_key" => src.dim}, v)
  end

  defp buckets(_ctx, _src, _reply), do: []

  defp row(metric, at, seconds, dims, value),
    do: %{metric: metric, at: at, seconds: seconds, dims: dims, value: value}

  # a share link counts countries for the asked day
  defp countries(ctx, %{via: :share} = src, range, st) do
    with {:ok, geo} <- get(src, "/geo-stats?chartDuration=#{range}") do
      day = if range == "today", do: ctx.today, else: Date.add(ctx.today, -1)
      {:ok, country_rows(src, day, counts(geo)), st}
    end
  end

  # with an API key only all-time counts exist: a day is their growth since its first poll, so yesterday is what its
  # last poll left
  defp countries(_ctx, _src, "yesterday", st), do: {:ok, [], st}

  defp countries(ctx, src, "today", st) do
    with {:ok, geo} <- get(src, "/geo-stats") do
      now = counts(geo)
      today = Date.to_iso8601(ctx.today)

      base =
        case st["geo"] do
          %{"day" => ^today, "base" => base} -> base
          %{"last" => last} -> last
          _ -> now
        end

      grown = for {c, n} <- now, d = n - Map.get(base, c, 0), d > 0, into: %{}, do: {c, d}
      st = Map.put(st, "geo", %{"day" => today, "base" => base, "last" => now})
      {:ok, country_rows(src, ctx.today, grown), st}
    end
  end

  defp counts(%{"countries" => list}) when is_list(list) do
    for %{"code" => c, "count" => n} <- list,
        is_binary(c) and c != "" and is_number(n),
        into: %{},
        do: {String.slice(c, 0, 8), n}
  end

  defp counts(_geo), do: %{}

  defp country_rows(src, day, counts) do
    for {c, n} <- counts,
        n > 0,
        do: row("cap.country", midnight(day), @day, %{"country" => c, "site_key" => src.dim}, n)
  end

  defp write(ctx, rows, opts), do: Aggregates.write(ctx.inst, ctx.env, rows, opts)

  defp midnight(day), do: DateTime.new!(day, ~T[00:00:00])

  defp min_date(a, nil), do: a
  defp min_date(a, b), do: if(Date.compare(a, b) == :gt, do: b, else: a)

  defp day_of(nil), do: nil

  defp day_of(<<day::binary-size(10), _::binary>>) do
    case Date.from_iso8601(day) do
      {:ok, d} -> d
      _ -> nil
    end
  end

  # --- capd's API ---------------------------------------------------------------------------------------------------

  # what there is to read and what cannot be: `{[%{via, base, dim, headers, label}], %{dim => name}, [error]}`
  defp sources(inst) do
    links = links(inst.credentials)

    shares =
      for {link, n} <- Enum.with_index(links, 1), {:ok, base, token} <- [share(link)] do
        hash = :crypto.hash(:sha256, token) |> Base.encode16(case: :lower) |> binary_part(0, 12)
        label = if match?([_], links), do: "share link", else: "share link #{n}"

        %{
          via: :share,
          base: "#{base}/share/#{token}",
          dim: "share:" <> hash,
          headers: [],
          label: label
        }
      end

    case inst.credentials["api_key"] do
      nil ->
        {shares, %{}, []}

      key ->
        {keys, names, errors} = listed(inst, key)
        {shares ++ keys, names, errors}
    end
  end

  defp listed(inst, key) do
    base = trim(inst.config["url"]) <> "/server/keys"
    headers = [{"authorization", "Bot " <> key}]
    only = inst.config["site_keys"] || []

    case call(base, headers) do
      {:ok, list} ->
        found =
          for row <- List.wrap(list), k = listed_key(row), only == [] or k in only, do: {k, row}

        keys = Enum.map(found, &elem(&1, 0))
        names = for {k, %{"name" => n}} <- found, is_binary(n), into: %{}, do: {k, n}
        {Enum.map(keys, &key_source(base, headers, &1)), names, unseen(only -- keys)}

      {:error, m} ->
        {[], %{}, [m]}
    end
  end

  defp key_source(base, headers, key),
    do: %{
      via: :key,
      base: "#{base}/#{key}",
      dim: key,
      headers: headers,
      label: "site key #{key}"
    }

  defp unseen([]), do: []
  defp unseen(gone), do: ["the API key does not see site key #{Enum.join(gone, ", ")}"]

  defp listed_key(%{"siteKey" => k}) when is_binary(k), do: if(k =~ ~r/#{@site_key}/, do: k)
  defp listed_key(_row), do: nil

  defp stats(src, range) do
    case get(src, "?chartDuration=#{range}") do
      {:ok, %{"stats" => %{}} = reply} -> {:ok, reply}
      {:ok, _} -> {:error, "unexpected reply: is this a Cap server?"}
      error -> error
    end
  end

  defp get(src, path), do: call(src.base <> path, src.headers)

  defp call(url, headers) do
    case Http.json("GET", url, headers, "", @timeout) do
      # share links allow 30 requests per 10 s
      {:ok, 429, _} ->
        Process.sleep(rate_wait_ms())
        url |> then(&Http.json("GET", &1, headers, "", @timeout)) |> reply()

      other ->
        reply(other)
    end
  end

  defp reply({:ok, 200, body}) when is_map(body) or is_list(body), do: {:ok, body}
  defp reply({:ok, 200, _}), do: {:error, "unexpected reply: is this a Cap server?"}

  defp reply({:ok, s, _}) when s in [401, 403],
    do:
      {:error,
       "Cap refused the API key (HTTP #{s}): create a new one under Settings, API and MCP"}

  defp reply({:ok, 404, _}),
    do: {:error, "Cap does not know it (HTTP 404): the share link was revoked or expired"}

  defp reply({:ok, 429, _}), do: {:error, "Cap limits the requests (HTTP 429)"}
  defp reply({:ok, s, _}), do: {:error, "Cap answered HTTP #{s}"}
  defp reply({:error, m}), do: {:error, m}

  defp rate_wait_ms,
    do: Keyword.get(Application.get_env(:ket, __MODULE__, []), :rate_wait_ms, 10_000)

  defp links(creds), do: split(creds["share_link"])

  defp split(nil), do: []

  defp split(s),
    do: s |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  defp share(link) do
    case Regex.run(@share, link) do
      [_, base, token] -> {:ok, base, token}
      _ -> :error
    end
  end

  defp trim(url), do: String.trim_trailing(url, "/")

  defp server(config, creds) do
    cond do
      config["url"] -> trim(config["url"])
      link = List.first(links(creds)) -> with {:ok, base, _} <- share(link), do: base
      true -> nil
    end
  end

  # --- token checks -------------------------------------------------------------------------------------------------

  @doc """
  Checks a visitor's Cap token once (tokens are single use). `{:ok, %{success: true, action, risk_flags, behavior}}`
  when Cap accepts it, `{:ok, %{success: false, error}}` when it does not (`unavailable: true`: Cap gave no usable
  answer, so the token was not judged), `{:error, message}` when the install has no secret for the token's site key.
  """
  @spec verify(Ket.Integrations.Kind.install(), term()) :: {:ok, map()} | {:error, String.t()}
  def verify(inst, token) do
    with [_, site_key] <- is_binary(token) && Regex.run(@token, token),
         true <- (inst.config["site_keys"] || []) == [] or site_key in inst.config["site_keys"],
         {:ok, secret} <- secret(inst, site_key) do
      siteverify(inst, site_key, secret, token)
    else
      {:error, m} -> {:error, m}
      # not a Cap token, or of another site key: capd is not asked
      _ -> {:ok, %{success: false, error: "not a token of this integration's site keys"}}
    end
  end

  defp siteverify(inst, site_key, secret, token) do
    url = "#{server(inst.config, inst.credentials)}/#{site_key}/siteverify"
    body = Jason.encode!(%{secret: secret, response: token})
    timeout = inst.config["verify_timeout_ms"] || 3000

    {:ok, verdict(Http.json("POST", url, [{"content-type", "application/json"}], body, timeout))}
  end

  defp verdict({:ok, 200, %{"success" => true} = r}),
    do: %{
      success: true,
      action: if(is_binary(r["action"]), do: r["action"]),
      risk_flags: r["riskFlags"] |> List.wrap() |> Enum.filter(&is_binary/1),
      behavior: if(is_map(r["behavior"]), do: r["behavior"])
    }

  defp verdict({:ok, s, %{"success" => false} = r}) when s < 500 and s != 429,
    do: %{success: false, error: to_string(r["error"] || "refused")}

  defp verdict({:ok, s, _}),
    do: %{success: false, unavailable: true, error: "Cap answered HTTP #{s}"}

  defp verdict({:error, m}), do: %{success: false, unavailable: true, error: m}

  # one secret for every site key, or `<site key>=<secret>` pairs
  defp secret(inst, site_key) do
    entries = split(inst.credentials["secret"])

    pair =
      Enum.find_value(entries, fn e ->
        case String.split(e, "=", parts: 2) do
          [^site_key, s] -> s
          _ -> nil
        end
      end)

    case {pair, entries} do
      {s, _} when is_binary(s) and s != "" ->
        {:ok, s}

      {nil, [one]} ->
        if one =~ ~r/\A[A-Za-z0-9_-]{1,64}=[^=]/, do: no_secret(site_key), else: {:ok, one}

      _ ->
        no_secret(site_key)
    end
  end

  defp no_secret(site_key),
    do:
      {:error,
       "the integration has no secret for site key #{site_key}: add <site key>=<secret> to its secret setting"}

  # --- webhooks -----------------------------------------------------------------------------------------------------

  @impl true
  def receive(inst, %{body: body}, _opts) do
    case Jason.decode(body) do
      {:ok, %{"type" => "cap." <> _ = type} = payload} ->
        entries = if payload["test"] == true, do: [], else: entries(inst, type, payload)
        incidents = AlertSource.record(inst, "cap", entries, payload)

        if type in ["cap.event", "cap.digest"] or is_map_key(@attacks, type),
          do: poll_soon(inst)

        {:ok, %{incidents: length(incidents)}}

      _ ->
        {:error, "not a Cap webhook"}
    end
  end

  defp entries(inst, "cap.security", p) do
    for %{"id" => id} = a <- List.wrap(p["advisories"]), is_binary(id) do
      labels = Map.merge(a, %{"current" => p["current"], "url.advisory" => a["url"]})

      {:firing,
       %{
         dedup_key: "cap:#{inst.id}:security:#{AlertSource.cut(id)}",
         title: "Cap security advisory #{id}",
         summary: if(is_binary(a["summary"]), do: AlertSource.cut(a["summary"])),
         severity: AlertSource.severity(a["severity"]),
         labels: labels |> Map.delete("url") |> AlertSource.strings()
       }}
    end
  end

  defp entries(inst, type, p) when is_map_key(@attacks, type) do
    site_key = if is_binary(p["site_key"]), do: p["site_key"], else: ""
    event = if is_map(p["event"]), do: p["event"], else: %{}
    {title, summary} = @attacks[type]

    [
      {:firing,
       %{
         dedup_key: "cap:#{inst.id}:attack:#{type}:#{AlertSource.cut(site_key)}",
         title: title,
         summary: summary,
         severity: "warning",
         # not the event itself: it names an account and an IP address
         labels:
           AlertSource.strings(%{
             "site_key" => site_key,
             "network" => event["asn_org"],
             "country" => event["country"],
             "flags" => event["flags"]
           })
       }}
    ]
  end

  defp entries(_inst, _type, _p), do: []

  # the event itself is not counted (see the moduledoc): the statistics it changed are read now
  defp poll_soon(inst) do
    pulled = (inst.cursor || %{})["pulled_at"] || 0

    if poll_interval_s(inst.config, Map.keys(inst.credentials)) != nil and
         System.system_time(:millisecond) - pulled >= @event_poll_ms do
      target = Map.take(inst, [:org_id, :project_id, :env_id])
      # `conflict`: a run is reading them already
      Integrations.start_run(target, inst.id, :sync, %{"event" => true}, "system")
    end
  end
end
