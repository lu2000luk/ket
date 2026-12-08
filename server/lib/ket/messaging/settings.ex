defmodule Ket.Messaging.Settings do
  @moduledoc """
  An environment's messaging settings, `environments.settings["messaging"]` (05 §12):

    * `caps`: frequency caps (§12.1), each `{channel ("*" = any), category, max, per_ms | window}`; `window` is
      `minute | hour | day | week | month | year` (calendar-aligned, UTC). `on_cap`: `drop` (suppressed) or `defer`
      (sent when the cap allows).
    * `quiet_hours` (§12.2): `{channels, from "HH:MM", to "HH:MM", fallback_tz}`; email has none by default.
    * `opt_in_everywhere` (§12.3): topics default to `opted_out` for every user until an explicit opt-in.
    * `postal_address` (§11.4, CAN-SPAM): the sender's postal address, `{{ ket.postal_address }}` in templates.
    * `preference_center` (§11.8): `{logo_url, accent_color}` of the Ket-hosted preference and unsubscribe pages
      (an `https:` image URL; `#rrggbb`).
    * `sto` (22 §7.3): `{events: [{event, weight}]}`, the signal events of broadcast send-time optimization and
      their weights (1–20 events, weight > 0 and ≤ 100; the list is replaced whole).

  Unset keys take `defaults/0`.
  """
  alias Ket.Error
  alias Ket.Messaging.{Providers, QuietHours}

  @windows ~w(minute hour day week month year)
  @categories ~w(marketing transactional operational)
  @time ~r/\A([01]\d|2[0-3]):[0-5]\d\z/
  @max_caps 20

  @defaults %{
    "caps" => [],
    "on_cap" => "drop",
    "quiet_hours" => %{"channels" => [], "from" => "21:00", "to" => "08:00", "fallback_tz" => nil},
    "opt_in_everywhere" => false,
    "postal_address" => nil,
    "preference_center" => %{"logo_url" => nil, "accent_color" => nil},
    "sto" => %{
      "events" => [
        %{"event" => "$message_opened", "weight" => 3},
        %{"event" => "$message_clicked", "weight" => 3},
        %{"event" => "$session_start", "weight" => 1}
      ]
    }
  }

  @doc "The defaults."
  def defaults, do: @defaults

  @doc "The effective settings of `env` (an `environments` row or its `settings` map)."
  @spec get(map() | nil) :: map()
  def get(%{settings: s}), do: get(s)
  def get(%{"messaging" => %{} = m}), do: deep_merge(@defaults, m)
  def get(_), do: @defaults

  @doc "Validates a (partial) settings map and returns it merged over `current`."
  @spec merge(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def merge(current, changes) do
    new = deep_merge(current, stringify(changes))

    case errors(new) do
      [] -> {:ok, new}
      errs -> {:error, Error.new(:invalid_input, "invalid messaging settings", %{errors: errs})}
    end
  end

  defp errors(s) do
    cap_errors(s["caps"]) ++
      if(s["on_cap"] in ~w(drop defer), do: [], else: [err("on_cap", "drop or defer")]) ++
      quiet_errors(s["quiet_hours"]) ++
      if(is_boolean(s["opt_in_everywhere"]),
        do: [],
        else: [err("opt_in_everywhere", "a boolean")]
      ) ++
      postal_errors(s["postal_address"]) ++
      brand_errors(s["preference_center"]) ++ sto_errors(s["sto"])
  end

  defp cap_errors(caps) when is_list(caps) and length(caps) <= @max_caps do
    caps
    |> Enum.with_index()
    |> Enum.flat_map(fn {c, i} ->
      if cap?(c),
        do: [],
        else: [err("caps.#{i}", "{channel, category, max ≥ 1, per_ms ≥ 1000 | window}")]
    end)
  end

  defp cap_errors(_), do: [err("caps", "a list of at most #{@max_caps} caps")]

  defp cap?(%{"channel" => ch, "category" => cat, "max" => max} = c)
       when is_binary(ch) and is_integer(max) and max >= 1 do
    ch in ["*" | Providers.channels()] and cat in @categories and
      ((is_integer(c["per_ms"]) and c["per_ms"] >= 1_000 and c["window"] == nil) or
         (c["window"] in @windows and c["per_ms"] == nil))
  end

  defp cap?(_), do: false

  defp quiet_errors(%{"channels" => chs, "from" => from, "to" => to} = q) when is_list(chs) do
    tz = q["fallback_tz"]

    if(Enum.all?(chs, &(&1 in Providers.channels())),
      do: [],
      else: [err("quiet_hours.channels", "channel names")]
    ) ++
      if(time?(from) and time?(to), do: [], else: [err("quiet_hours", "from/to as HH:MM")]) ++
      if(tz == nil or QuietHours.zone?(tz),
        do: [],
        else: [err("quiet_hours.fallback_tz", "an IANA time zone")]
      )
  end

  defp quiet_errors(_), do: [err("quiet_hours", "{channels, from, to, fallback_tz}")]

  defp postal_errors(nil), do: []
  defp postal_errors(a) when is_binary(a) and byte_size(a) <= 500, do: []
  defp postal_errors(_), do: [err("postal_address", "a string of at most 500 bytes")]

  defp brand_errors(%{"logo_url" => logo, "accent_color" => color}) do
    if(logo == nil or (is_binary(logo) and byte_size(logo) <= 2000 and https?(logo)),
      do: [],
      else: [err("preference_center.logo_url", "an https URL of at most 2000 bytes")]
    ) ++
      if(color == nil or (is_binary(color) and Regex.match?(~r/\A#[0-9a-fA-F]{6}\z/, color)),
        do: [],
        else: [err("preference_center.accent_color", "a #rrggbb color")]
      )
  end

  defp brand_errors(_), do: [err("preference_center", "{logo_url, accent_color}")]

  defp sto_errors(%{"events" => evs}) when is_list(evs) and length(evs) in 1..20 do
    if Enum.all?(evs, &sto_event?/1),
      do: [],
      else: [err("sto.events", "{event (1-200 bytes), weight (> 0, <= 100)} entries")]
  end

  defp sto_errors(_), do: [err("sto", "{events: [{event, weight}]} with 1 to 20 events")]

  defp sto_event?(%{"event" => e, "weight" => w} = m)
       when is_binary(e) and byte_size(e) in 1..200 and is_number(w) and w > 0 and w <= 100,
       do: map_size(m) == 2

  defp sto_event?(_), do: false

  defp https?(url),
    do: match?(%URI{scheme: "https", host: h} when is_binary(h) and h != "", URI.parse(url))

  defp time?(t), do: is_binary(t) and Regex.match?(@time, t)

  defp err(path, what), do: %{path: path, message: "must be #{what}"}

  defp deep_merge(a, b) when is_map(a) and is_map(b),
    do:
      Map.merge(a, b, fn _k, x, y -> if is_map(x) and is_map(y), do: deep_merge(x, y), else: y end)

  defp stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), stringify(v)} end)
  defp stringify(l) when is_list(l), do: Enum.map(l, &stringify/1)
  defp stringify(v), do: v
end
