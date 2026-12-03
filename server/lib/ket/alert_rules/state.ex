defmodule Ket.AlertRules.State do
  @moduledoc """
  The state machine of one (rule, group) (12 §4.2), pure: `step/4` takes the rule, the open incident (or nil),
  the observation (`{:value, v}` or `:no_data`) and `now`, and returns what to do:

    * `:none`: nothing open and the condition is false;
    * `{:open, :pending | :firing}`: a new incident (`firing` at once when `for_s` is 0);
    * `:fire`: a pending incident held for `for_s`;
    * `:clear`: a pending incident whose condition went false before it fired (dropped silently);
    * `:resolve`: a firing incident clean for `resolve_after` evaluations;
    * `{:stay, ok_count}`: keep the state, with the clean-evaluation count to store.

  No data follows the rule's `no_data`: `keep` (no change), `ok` (counts as false), `alert` (counts as true).
  Flapping (`flapping?/2`): more than 4 transitions in the last hour.
  """
  alias Ket.AlertRules.{Incident, Rule}

  @flap_window 3600
  @flap_max 4

  @doc "The condition of `rule` for an observation: true, false or `:keep`."
  @spec condition(Rule.t(), {:value, number()} | :no_data) :: boolean() | :keep
  def condition(%Rule{no_data: nd}, :no_data), do: if(nd == :keep, do: :keep, else: nd == :alert)
  def condition(%Rule{op: op, threshold: t}, {:value, v}), do: compare(op, v, t)

  @doc "`v op t`."
  @spec compare(String.t(), number(), number()) :: boolean()
  def compare(">", v, t), do: v > t
  def compare(">=", v, t), do: v >= t
  def compare("<", v, t), do: v < t
  def compare("<=", v, t), do: v <= t
  def compare("==", v, t), do: v == t
  def compare("!=", v, t), do: v != t

  @doc "The next step of one (rule, group); see the moduledoc."
  @spec step(Rule.t(), Incident.t() | nil, {:value, number()} | :no_data, DateTime.t()) ::
          :none
          | {:open, :pending | :firing}
          | :fire
          | :clear
          | :resolve
          | {:stay, non_neg_integer()}
  def step(rule, incident, obs, now), do: transition(rule, incident, condition(rule, obs), now)

  defp transition(rule, nil, true, _now), do: {:open, opening(rule)}
  defp transition(_rule, nil, _cond, _now), do: :none

  defp transition(rule, %Incident{state: :pending} = i, true, now) do
    if DateTime.diff(now, i.started_at) >= rule.for_s, do: :fire, else: {:stay, 0}
  end

  defp transition(_rule, %Incident{state: :pending}, false, _now), do: :clear
  defp transition(_rule, %Incident{state: :pending}, :keep, _now), do: {:stay, 0}
  defp transition(_rule, %Incident{state: :firing}, true, _now), do: {:stay, 0}

  defp transition(rule, %Incident{state: :firing} = i, false, _now) do
    n = i.ok_count + 1
    if n >= rule.resolve_after, do: :resolve, else: {:stay, n}
  end

  defp transition(_rule, %Incident{state: :firing} = i, :keep, _now), do: {:stay, i.ok_count}
  defp transition(_rule, _i, _cond, _now), do: :none

  @doc "Opening state: `firing` at once when the rule has no `for_s`."
  @spec opening(Rule.t()) :: :pending | :firing
  def opening(%Rule{for_s: 0}), do: :firing
  def opening(_rule), do: :pending

  @doc "`transitions` (unix seconds) with `now` added, trimmed to the flapping window."
  @spec push([integer()], DateTime.t()) :: [integer()]
  def push(transitions, now) do
    t = DateTime.to_unix(now)
    Enum.filter([t | transitions || []], &(&1 > t - @flap_window))
  end

  @doc "True when `transitions` hold more than 4 transitions within the hour before `now`."
  @spec flapping?([integer()], DateTime.t()) :: boolean()
  def flapping?(transitions, now) do
    t = DateTime.to_unix(now)
    Enum.count(transitions || [], &(&1 > t - @flap_window)) > @flap_max
  end

  @doc "True when a flapping incident has had no transition for 30 min (it notifies its state again)."
  @spec stable?([integer()], DateTime.t()) :: boolean()
  def stable?([], _now), do: true
  def stable?(transitions, now), do: DateTime.to_unix(now) - Enum.max(transitions) >= 1800
end
