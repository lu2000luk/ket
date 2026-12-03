defmodule Ket.AlertRules.Routing do
  @moduledoc """
  Routes and quiet hours (12 §4.4), pure. A route is `%{"integration" => name, "min_severity" => s,
  "notify_resolved" => bool | nil, "quiet_hours" => qh | nil}`; quiet hours are `%{"tz", "days", "from", "to",
  "mode" => "suppress" | "defer", "except_severity" => [s]}` (`except_severity` defaults to `["critical"]`).
  `from > to` spans midnight: the window starts on a listed day and ends the next morning.
  """
  alias Ket.AlertRules.Rule

  @days ~w(mon tue wed thu fri sat sun)
  @hhmm ~r/\A([01]\d|2[0-3]):([0-5]\d)\z/
  @name ~r/\A[A-Za-z0-9][A-Za-z0-9_\-]{0,62}\z/

  @doc "Validates and normalizes 0..10 routes; errors name the field."
  @spec routes(term(), String.t()) :: {:ok, [map()]} | {:error, String.t()}
  def routes(nil, _field), do: {:ok, []}

  def routes(list, field) when is_list(list) and length(list) <= 10 do
    Enum.reduce_while(list, {:ok, []}, fn r, {:ok, acc} ->
      case route(stringify(r), field) do
        {:ok, r} -> {:cont, {:ok, acc ++ [r]}}
        e -> {:halt, e}
      end
    end)
  end

  def routes(_other, field), do: {:error, "#{field}: a list of at most 10 routes"}

  defp route(%{"integration" => name} = r, field) when is_binary(name) do
    with true <-
           Regex.match?(@name, name) or {:error, "#{field}: integration names an integration"},
         {:ok, sev} <- severity(r["min_severity"] || "warning", field),
         {:ok, nr} <- bool(r["notify_resolved"], field),
         {:ok, qh} <- quiet_hours(r["quiet_hours"]) do
      {:ok,
       %{
         "integration" => name,
         "min_severity" => sev,
         "notify_resolved" => nr,
         "quiet_hours" => qh
       }}
    end
  end

  defp route(_r, field), do: {:error, "#{field}: each route needs integration (a name)"}

  defp severity(s, field) do
    if s in Rule.severities(),
      do: {:ok, s},
      else: {:error, "#{field}: min_severity is one of #{Enum.join(Rule.severities(), ", ")}"}
  end

  defp bool(nil, _f), do: {:ok, nil}
  defp bool(b, _f) when is_boolean(b), do: {:ok, b}
  defp bool(_b, field), do: {:error, "#{field}: notify_resolved is a boolean"}

  @doc "Validates and normalizes quiet hours (nil stays nil)."
  @spec quiet_hours(term()) :: {:ok, map() | nil} | {:error, String.t()}
  def quiet_hours(nil), do: {:ok, nil}

  def quiet_hours(qh) when is_map(qh) do
    qh = stringify(qh)
    tz = qh["tz"] || "Etc/UTC"
    days = qh["days"] || @days
    except = qh["except_severity"] || ["critical"]

    mode = qh["mode"] || "suppress"

    with :ok <- check(match?({:ok, _}, DateTime.shift_zone(DateTime.utc_now(), tz)), "tz"),
         :ok <- check(is_list(days) and days != [] and Enum.all?(days, &(&1 in @days)), "days"),
         :ok <- check(hhmm?(qh["from"]) and hhmm?(qh["to"]), "from"),
         :ok <- check(qh["from"] != qh["to"], "to"),
         :ok <- check(mode in ~w(suppress defer), "mode"),
         :ok <- check(is_list(except) and Enum.all?(except, &(&1 in Rule.severities())), "except") do
      {:ok,
       %{
         "tz" => tz,
         "days" => Enum.filter(@days, &(&1 in days)),
         "from" => qh["from"],
         "to" => qh["to"],
         "mode" => mode,
         "except_severity" => except
       }}
    end
  end

  def quiet_hours(_qh), do: {:error, "quiet_hours is an object"}

  defp hhmm?(v), do: is_binary(v) and Regex.match?(@hhmm, v)

  defp check(true, _what), do: :ok
  defp check(false, what), do: {:error, qh_error(what)}

  defp qh_error("tz"), do: "quiet_hours.tz is not a known time zone"
  defp qh_error("days"), do: "quiet_hours.days lists #{Enum.join(@days, ", ")}"
  defp qh_error("from"), do: "quiet_hours.from and to are HH:MM"
  defp qh_error("to"), do: "quiet_hours.from and to differ"
  defp qh_error("mode"), do: "quiet_hours.mode is suppress or defer"
  defp qh_error("except"), do: "quiet_hours.except_severity lists severities"

  @doc """
  `nil` when a notification of `severity` goes out at `now` under quiet hours `qh`, else the mode that holds it
  back (`"suppress"` or `"defer"`).
  """
  @spec held(map() | nil, String.t(), DateTime.t()) :: nil | String.t()
  def held(nil, _severity, _now), do: nil

  def held(qh, severity, now) do
    if severity not in (qh["except_severity"] || ["critical"]) and inside?(qh, now),
      do: qh["mode"] || "suppress",
      else: nil
  end

  @doc "True when `now` falls inside the quiet hours `qh`."
  @spec inside?(map(), DateTime.t()) :: boolean()
  def inside?(qh, now) do
    local = DateTime.shift_zone!(now, qh["tz"] || "Etc/UTC")
    t = local.hour * 60 + local.minute
    from = minutes(qh["from"])
    to = minutes(qh["to"])
    days = qh["days"] || @days
    today = day(local)
    yesterday = day(DateTime.add(local, -86_400))

    if from < to,
      do: today in days and t >= from and t < to,
      else: (today in days and t >= from) or (yesterday in days and t < to)
  end

  defp minutes(<<h::binary-2, ":", m::binary-2>>),
    do: String.to_integer(h) * 60 + String.to_integer(m)

  defp day(dt), do: Enum.at(@days, Date.day_of_week(dt) - 1)

  @doc """
  The routes a notification of an incident goes to: the rule's own, else `defaults`; each with its effective
  quiet hours (the route's, else `quiet`) and `notify_resolved` (default `default_resolved`).
  """
  @spec effective([map()], [map()], map() | nil, boolean()) :: [map()]
  def effective(rule_routes, defaults, quiet, default_resolved) do
    routes = if rule_routes in [nil, []], do: defaults || [], else: rule_routes

    for r <- routes do
      r
      |> Map.put("quiet_hours", r["quiet_hours"] || quiet)
      |> Map.put(
        "notify_resolved",
        if(is_nil(r["notify_resolved"]), do: default_resolved, else: r["notify_resolved"])
      )
      |> Map.put_new("min_severity", "warning")
    end
  end

  @doc "True when a notification of `severity` passes the route's `min_severity`."
  @spec passes?(map(), String.t()) :: boolean()
  def passes?(route, severity),
    do: Rule.rank(severity) >= Rule.rank(route["min_severity"] || "warning")

  defp stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp stringify(other), do: other
end
