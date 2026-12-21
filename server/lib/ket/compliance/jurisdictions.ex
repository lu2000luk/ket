defmodule Ket.Compliance.Jurisdictions do
  @moduledoc """
  The jurisdictions of data subject requests (14 §14.1, §14.3) and the default time to answer each request type:
  `gdpr` (EEA), `uk_gdpr`, `ch_fadp`, `ccpa` (California), `us_state` (other US states with a comprehensive law), `lgpd`
  (Brazil), `pipeda` (Canada), `other`. Defaults, not legal advice: a form overrides them per type and jurisdiction, a
  request its `deadline_at`.

  A sale opt-out and a limit on sensitive information are due in 15 business days (Cal. Code Regs. tit. 11 §7026(f),
  §7027(g)), an appeal in 45 days, a manual request in 30.
  """

  @days %{
    "gdpr" => 30,
    "uk_gdpr" => 30,
    "ch_fadp" => 30,
    "ccpa" => 45,
    "us_state" => 45,
    "lgpd" => 15,
    "pipeda" => 30,
    "other" => 30
  }
  @names ~w(gdpr uk_gdpr ch_fadp ccpa us_state lgpd pipeda other)
  @eea ~w(AT BE BG HR CY CZ DK EE FI FR DE GR HU IE IT LV LT LU MT NL PL PT RO SK SI ES SE IS LI NO
          AX GF GP MQ RE YT BL MF PM)

  @doc "The jurisdiction names."
  @spec names() :: [String.t()]
  def names, do: @names

  @doc "The default time to answer `type` under `jurisdiction`: its `days`, and whether they are `business` days."
  @spec default(String.t(), String.t()) :: map()
  def default(type, _j) when type in ~w(opt_out_sale limit_sensitive),
    do: %{"days" => 15, "business" => true}

  def default("appeal", _j), do: %{"days" => 45, "business" => false}
  def default("manual", _j), do: %{"days" => 30, "business" => false}
  def default(_type, j), do: %{"days" => Map.get(@days, j, 30), "business" => false}

  @doc """
  When `type` received at `from` is due under `jurisdiction`. `overrides` is a form's
  `%{type => %{jurisdiction => %{"days", "business"}}}`. Business days skip Saturday and Sunday (UTC), not holidays,
  so a deadline is never later than the law's.
  """
  @spec deadline(String.t(), String.t(), DateTime.t(), map()) :: DateTime.t()
  def deadline(type, jurisdiction, from, overrides \\ %{}) do
    rule = get_in(overrides, [type, jurisdiction]) || default(type, jurisdiction)
    days = rule["days"]

    if rule["business"],
      do: add_business(from, days),
      else: DateTime.add(from, days, :day)
  end

  defp add_business(at, 0), do: at

  defp add_business(at, n) do
    at = DateTime.add(at, 1, :day)
    add_business(at, if(Date.day_of_week(DateTime.to_date(at)) in 1..5, do: n - 1, else: n))
  end

  @doc "When `dsr.overdue` is due for a `deadline`: `due_soon` 7 days before it (when still ahead) and `overdue` at it."
  @spec notices(DateTime.t(), DateTime.t()) :: [{String.t(), DateTime.t()}]
  def notices(deadline, now) do
    soon = DateTime.add(deadline, -7, :day)

    if(DateTime.compare(soon, now) == :gt, do: [{"due_soon", soon}], else: []) ++
      [{"overdue", deadline}]
  end

  @doc "The jurisdiction of a request region (`DE`, `US-CA`), `other` when unknown."
  @spec of_region(String.t() | nil) :: String.t()
  def of_region("US-CA"), do: "ccpa"
  def of_region("US" <> _), do: "us_state"
  def of_region(nil), do: "other"

  def of_region(region) do
    case region |> String.split("-") |> hd() do
      c when c in @eea -> "gdpr"
      c when c in ~w(GB UK JE GG IM) -> "uk_gdpr"
      "CH" -> "ch_fadp"
      "BR" -> "lgpd"
      "CA" -> "pipeda"
      _ -> "other"
    end
  end
end
