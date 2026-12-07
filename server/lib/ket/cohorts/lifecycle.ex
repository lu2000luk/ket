defmodule Ket.Cohorts.Lifecycle do
  @moduledoc """
  The seven built-in lifecycle cohorts (05 §12.4): dynamic cohorts with keys `$new`, `$activated`, `$engaged`,
  `$at_risk`, `$dormant`, `$resurrected` and `$churned`, created in every project by the 15-minute cohort cron
  (`Ket.Cohorts.ensure_lifecycle/1`), so every env materializes them. Their definitions are editable (the key is
  fixed, they cannot be deleted); activity is "a day with any event" (`Ket.Cohorts.Definition` `activity` rules).

  As built (#217), the defaults of 05 §12.4 in rules:

    * `$activated`: the activation event is `$identify` (sign-up); editing the cohort's rule is the env setting;
    * `$at_risk`: engaged (>= 3 active days) in the 28 days before the last 14, and <= 1 active day in the last 14;
    * `$resurrected`: active today, inactive the 30 days before, and active at some point before that.

  The person trait `$lifecycle` (a user property; templates `traits.lifecycle`, CRM sync) is the user's segment
  without `$`, one value per user in the priority order of `segments/0` (resurrected, new, at risk, engaged,
  dormant, churned, activated); a user in none has it unset.
  """

  @doc "`[{key, name, definition}]` in `$lifecycle` priority order."
  @spec segments() :: [{String.t(), String.t(), map}]
  def segments do
    [
      {"$resurrected", "Resurrected users",
       all([act("gte", 1, 1, 0), act("eq", 0, 30, 1), act("gte", 1, 1000, 31)])},
      {"$new", "New users", all([%{"scope" => "activity", "op" => "first", "days" => 7}])},
      {"$at_risk", "At-risk users", all([act("gte", 3, 28, 14), act("lte", 1, 14, 0)])},
      {"$engaged", "Engaged users", all([act("gte", 3, 14, 0)])},
      {"$dormant", "Dormant users", all([act("eq", 0, 30, 0), act("gte", 1, 90, 0)])},
      {"$churned", "Churned users", all([act("eq", 0, 90, 0)])},
      {"$activated", "Activated users",
       all([
         %{
           "scope" => "behavior",
           "op" => "first_seen_within",
           "event" => "$identify",
           "within_days" => 7
         }
       ])}
    ]
  end

  @doc "The lifecycle cohort keys."
  @spec keys() :: [String.t()]
  def keys, do: for({k, _, _} <- segments(), do: k)

  @doc "The `$lifecycle` trait value of a lifecycle key (`$at_risk` -> `at_risk`)."
  @spec trait(String.t()) :: String.t()
  def trait("$" <> name), do: name

  defp all(rules), do: %{"match" => "all", "rules" => rules}

  defp act(op, n, days, 0), do: %{"scope" => "activity", "op" => op, "value" => n, "days" => days}

  defp act(op, n, days, offset),
    do: %{
      "scope" => "activity",
      "op" => op,
      "value" => n,
      "days" => days,
      "offset_days" => offset
    }
end
