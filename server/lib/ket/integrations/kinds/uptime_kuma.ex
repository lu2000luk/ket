defmodule Ket.Integrations.Kinds.UptimeKuma do
  @moduledoc """
  Kind `uptime_kuma` (12 §10.1, #247): Uptime Kuma 2.x both ways. Kuma has no REST admin API, so Ket manages no
  monitors.

    * `alert_source`: a Kuma "Webhook" notification posts to the install's inbound URL with Basic auth. A monitor that
      goes down opens an incident keyed by its id, up resolves it, maintenance resolves it without a notification,
      pending (a retry) changes nothing. Kuma's test and certificate-expiry messages have no heartbeat: they reach
      only the env's `webhooks.receive:<name>` handlers.
    * `event_source`: a public status page (`url` + `status_page`) is read every `poll_interval_s` into
      `imported_aggregates`: `uptime.up` (1 or 0; pending and maintenance are left out) and `uptime.ping` per monitor and
      check. The page also resolves an incident whose monitor has been up since (a lost "up" webhook); it never
      opens one.
    * `status_target`: `heartbeat/2` reports Ket's health to a Kuma Push monitor (`push_url`), every
      `push_interval_s`. When Ket is down altogether, the missing push is what Kuma alerts on.
  """
  @behaviour Ket.Integrations.Kind

  alias Ket.Integrations.{AlertSource, Http, Imports}
  alias Ket.Integrations.Imports.Aggregates
  alias Ket.Integrations.Kinds.Channels

  @push ~r"\Ahttps?://[^\s?#]+/api/push/[A-Za-z0-9_-]{1,64}(?:\?\S*)?\z"
  @down 0
  @up 1
  @maintenance 3

  @impl true
  def meta,
    do: %{
      title: "Uptime Kuma",
      category: :status,
      description:
        "Monitor alerts in as incidents, a status page's history on dashboards, Ket's health out to a push monitor.",
      inbound: [scheme: :basic],
      docs: "docs/admin/integrations/uptime-kuma.md"
    }

  @impl true
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "push_url" =>
          Map.merge(Channels.secret_url("Push URL"), %{
            "description" => "From a Kuma monitor of type Push: Ket reports its health there"
          }),
        "push_interval_s" => %{
          "type" => "integer",
          "title" => "Push every (seconds)",
          "description" => "At most the heartbeat interval of the push monitor",
          "minimum" => 60,
          "maximum" => 86_400,
          "default" => 60
        },
        "url" =>
          Map.merge(Channels.url("Uptime Kuma URL"), %{
            "description" => "Needed for a status page",
            "examples" => ["https://status.example.com"]
          }),
        "status_page" => %{
          "type" => "string",
          "title" => "Status page slug",
          "description" => "A published status page: its monitors' history is imported",
          "pattern" => "^[a-z0-9][a-z0-9-]{0,99}$"
        },
        "env_id" => Imports.config_properties()["env_id"],
        "poll_interval_s" => %{
          "type" => "integer",
          "title" => "Read the status page every (seconds)",
          "minimum" => 60,
          "maximum" => 3600,
          "default" => 60
        },
        "severity" => AlertSource.severity_property("critical"),
        "forward" => AlertSource.forward_property(),
        "timeout_ms" => %{
          "type" => "integer",
          "title" => "Timeout (ms)",
          "minimum" => 500,
          "maximum" => 30_000,
          "default" => 10_000
        }
      }
    }

  @impl true
  def capabilities, do: ["alert_source", "event_source", "status_target"]

  @impl true
  def validate(config, creds) do
    push = creds["push_url"]

    cond do
      config["status_page"] != nil and config["url"] == nil ->
        {:error, "a status page needs the Uptime Kuma URL (url)"}

      push != nil and not (push =~ @push) and not String.contains?(push, "ket-secret.invalid") ->
        {:error,
         "the push URL looks like https://kuma.example.com/api/push/<token>: copy it from a monitor of type Push"}

      true ->
        :ok
    end
  end

  @impl true
  def poll_interval_s(config, _credential_keys),
    do: if(page?(config), do: config["poll_interval_s"] || 60)

  defp page?(config), do: config["url"] != nil and config["status_page"] != nil

  @impl true
  def test(inst, _opts) do
    with {:ok, monitors} <- if(page?(inst.config), do: page(inst), else: {:ok, nil}),
         :ok <- pushed(inst) do
      {:ok,
       %{
         inbound: true,
         status_page_monitors: monitors && map_size(monitors),
         push: inst.credentials["push_url"] != nil
       }}
    end
  end

  defp pushed(%{credentials: %{"push_url" => _}} = inst),
    do: heartbeat(inst, %{up?: true, text: "Ket test", ping_ms: 0})

  defp pushed(_inst), do: :ok

  @impl true
  def health(inst, _opts) do
    push = push_health(inst)

    if "event_source" in (inst.provides || []) and page?(inst.config),
      do: page_health(inst, push),
      else: push
  end

  # the last push's outcome outlives its settings: it counts only while a push is set up
  defp push_health(inst) do
    if "status_target" in (inst.provides || []) and inst.credentials["push_url"] != nil do
      case (inst.cursor || %{})["push_error"] do
        nil -> :ok
        error -> {:error, error}
      end
    else
      :skip
    end
  end

  # a `failing` install is not polled: a refused push alone must not stop the page's import
  defp page_health(inst, push) do
    case {page(inst), push} do
      {{:ok, _}, {:error, m}} -> {:degraded, m}
      {{:ok, _}, _} -> :ok
      {error, _} -> error
    end
  end

  # --- Ket's health out ---------------------------------------------------------------------------------------------

  @impl true
  def heartbeat(inst, beat) do
    query =
      URI.encode_query(%{
        "status" => if(beat.up?, do: "up", else: "down"),
        "msg" => String.slice(beat.text, 0, 200),
        "ping" => beat.ping_ms
      })

    # the URL Kuma shows already carries sample parameters
    [url | _] = String.split(inst.credentials["push_url"] || "", "?")

    case Http.json("GET", url <> "?" <> query, [], "", timeout(inst)) do
      {:ok, 200, %{"ok" => true}} -> :ok
      {:ok, _, %{"ok" => false, "msg" => m}} when is_binary(m) -> {:error, "Uptime Kuma: #{m}"}
      {:ok, s, _} -> {:error, "Uptime Kuma answered HTTP #{s} to the push"}
      {:error, m} -> {:error, "Uptime Kuma push: #{m}"}
    end
  end

  # --- alerts in ----------------------------------------------------------------------------------------------------

  @impl true
  def receive(inst, %{body: body}, _opts) do
    case Jason.decode(body) do
      {:ok, %{"heartbeat" => hb} = payload} when is_map(hb) or is_nil(hb) ->
        incidents = AlertSource.record(inst, "uptime_kuma", entries(inst, payload), payload)
        {:ok, %{incidents: length(incidents)}}

      _ ->
        {:error, "not an Uptime Kuma notification"}
    end
  end

  defp entries(inst, %{"heartbeat" => %{"status" => status} = hb} = p) do
    monitor = if is_map(p["monitor"]), do: p["monitor"], else: %{}

    with id when is_integer(id) or is_binary(id) <- hb["monitorID"] || monitor["id"],
         state when state != nil <- state(status) do
      name = if is_binary(monitor["name"]), do: monitor["name"], else: "Monitor #{id}"
      msg = hb["msg"] || p["msg"]

      [
        {state,
         %{
           dedup_key: key(inst, id),
           title: "#{AlertSource.cut(name)} is down",
           summary: if(is_binary(msg), do: AlertSource.cut(msg)),
           severity: inst.config["severity"] || "critical",
           labels:
             AlertSource.strings(%{
               "monitor" => name,
               "monitor_id" => id,
               "type" => monitor["type"],
               "url.monitor" => monitor["url"],
               "hostname" => monitor["hostname"]
             })
         }}
      ]
    else
      _ -> []
    end
  end

  defp entries(_inst, _payload), do: []

  defp state(@down), do: :firing
  defp state(@up), do: :resolved
  defp state(@maintenance), do: :quiet
  defp state(_pending), do: nil

  # monitor ids are per Kuma server: the install is part of the key
  defp key(inst, id), do: "uptime_kuma:#{inst.id}:#{id}"

  # --- the status page ----------------------------------------------------------------------------------------------

  @impl true
  def sync(inst, args, opts) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()
    seen = (args.cursor || %{})["seen"] || %{}

    with true <- page?(inst.config) || {:error, "set the Uptime Kuma URL and a status page slug"},
         {:ok, env_id} <- Imports.env_id(inst),
         {:ok, monitors} <- page(inst),
         {:ok, names} <- names(inst),
         rows =
           for({id, beats} <- monitors, b <- beats, newer?(b, seen[id]), r <- rows(id, b), do: r),
         :ok <- Aggregates.write(inst, env_id, rows) do
      last = for {id, [_ | _] = beats} <- monitors, into: %{}, do: {id, ms(List.last(beats).at)}
      healed = heal(inst, monitors)

      {:ok, %{"rows" => length(rows), "monitors" => map_size(monitors), "resolved" => healed},
       (args.cursor || %{})
       |> Map.merge(%{
         "pulled_at" => ms(now),
         "seen" => last,
         "names" => %{"monitor" => names}
       })}
    end
  end

  defp newer?(_beat, nil), do: true
  defp newer?(beat, seen), do: ms(beat.at) > seen

  defp rows(id, %{status: status} = b) when status in [@down, @up] do
    row = %{at: b.at, seconds: 60, dims: %{"monitor" => id}}
    up = Map.merge(row, %{metric: "uptime.up", value: status})

    if status == @up and is_number(b.ping),
      do: [up, Map.merge(row, %{metric: "uptime.ping", value: b.ping})],
      else: [up]
  end

  defp rows(_id, _beat), do: []

  # an up webhook that never arrived: the page shows the monitor up after the incident's last "down"
  defp heal(inst, monitors) do
    up =
      for {id, [_ | _] = beats} <- monitors,
          %{status: s, at: at} = List.last(beats),
          s in [@up, @maintenance],
          into: %{},
          do: {key(inst, id), at}

    AlertSource.settle(inst, fn i ->
      at = up[i.dedup_key]
      at != nil and DateTime.compare(at, i.last_eval_at || i.started_at) == :gt
    end)
  end

  # `%{monitor id => [%{status, at, ping}]}`, oldest beat first (Kuma keeps the last 100 on the page)
  defp page(inst) do
    with {:ok, body} <- get(inst, "/api/status-page/heartbeat/") do
      case body do
        %{"heartbeatList" => %{} = list} ->
          {:ok,
           Map.new(list, fn {id, beats} ->
             {id, beats |> List.wrap() |> Enum.flat_map(&beat/1)}
           end)}

        _ ->
          {:error, "unexpected reply: is this an Uptime Kuma server?"}
      end
    end
  end

  # times are UTC without a zone: "2026-12-22 09:15:02.113"
  defp beat(%{"status" => s, "time" => t} = b) when is_integer(s) and is_binary(t) do
    case NaiveDateTime.from_iso8601(t) do
      {:ok, at} -> [%{status: s, at: DateTime.from_naive!(at, "Etc/UTC"), ping: b["ping"]}]
      _ -> []
    end
  end

  defp beat(_), do: []

  defp names(inst) do
    with {:ok, body} <- get(inst, "/api/status-page/") do
      groups = if is_map(body), do: List.wrap(body["publicGroupList"]), else: []

      {:ok,
       for %{"monitorList" => list} <- groups,
           %{"id" => id, "name" => name} <- List.wrap(list),
           is_binary(name),
           into: %{} do
         {to_string(id), AlertSource.cut(name)}
       end}
    end
  end

  defp get(inst, path) do
    url = String.trim_trailing(inst.config["url"], "/") <> path <> inst.config["status_page"]

    case Http.json("GET", url, [], "", timeout(inst)) do
      {:ok, 200, body} ->
        {:ok, body}

      {:ok, 404, _} ->
        {:error, "Uptime Kuma has no published status page #{inst.config["status_page"]}"}

      {:ok, s, _} ->
        {:error, "Uptime Kuma answered HTTP #{s}"}

      {:error, m} ->
        {:error, "Uptime Kuma: #{m}"}
    end
  end

  defp timeout(inst), do: inst.config["timeout_ms"] || 10_000
  defp ms(at), do: DateTime.to_unix(at, :millisecond)
end
