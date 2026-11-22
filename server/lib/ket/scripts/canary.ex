defmodule Ket.Scripts.Canary do
  @moduledoc """
  Canary health and the automatic rollout (03 §9.5), the logic of `Ket.Scripts.Jobs.CanaryMonitor` and the
  `scripts.canary_status` Op.

  The window is the last 10 minutes of `script_invocations` (from the canary's creation when that is later), per
  version. The policy is the deployment's `auto_rollback` over `defaults/0`:

    * fewer than `min_invocations` canary invocations: hold (no verdict, no step);
    * canary error rate > `max(stable × max_error_rate_x, stable + 1 %)`: **rollback**;
    * stable has `min_invocations` too and canary p99 > stable p99 × `p99_x` (and more than `p99_floor_us` above
      it, so microsecond noise never rolls back): **rollback**;
    * otherwise, with `steps` (percents) and `step_every_s` elapsed since `rollout_at` (else `inserted_at`): the next
      step above the current share, and at 100 % the **promotion** (the canary becomes stable).

  `enabled: false` turns the monitor off for that canary (manual steps through `scripts.promote` still work).
  """
  alias Ket.Repo
  alias Ket.Scripts.{Deployment, Deployments}
  alias Ket.Scripts.Observe.Read

  @window_s 600
  @defaults %{
    "enabled" => true,
    "max_error_rate_x" => 2,
    "min_invocations" => 200,
    "p99_x" => 2,
    "p99_floor_us" => 1_000,
    "steps" => [],
    "step_every_s" => 600
  }
  @empty %{n: 0, errors: 0, err: +0.0, p99_us: 0}

  @doc "The policy defaults an `auto_rollback` map is merged over."
  def defaults, do: @defaults

  @doc "The effective policy of a deployment's `auto_rollback`."
  def policy(auto), do: Map.merge(@defaults, auto || %{})

  @doc """
  Checks the canary `dpl_id` and applies the verdict (actor `system`). `{:ok, outcome}`: `:hold` (watch on),
  `:rolled_back`, `{:stepped, bp}`, `:promoted`, `:off` (monitor disabled) or `:done` (not an active canary any more).
  `opts`: `:now`, `:stats` (per-version stats instead of ClickHouse), `:conn`, `:database`.
  """
  def check(dpl_id, opts \\ []) do
    case Repo.get(Deployment, dpl_id) do
      %Deployment{track: :canary, branch: "", status: :active} = d ->
        with {:ok, st} <- status(d, opts), do: apply_verdict(d, st, opts)

      # a paused or quarantined canary may be resumed: keep watching
      %Deployment{track: :canary, branch: "", status: s} when s in [:paused, :quarantined] ->
        {:ok, :hold}

      _ ->
        {:ok, :done}
    end
  end

  defp apply_verdict(_d, %{action: a}, _opts) when a in [:hold, :off], do: {:ok, a}

  defp apply_verdict(d, st, opts),
    do: Deployments.canary_act(d, st.action, st.reason, opts[:now] || DateTime.utc_now())

  @doc """
  The verdict on canary `d` now, without applying it: `%{action, reason, policy, canary, stable, since,
  next_step_at}` where `action` is `:hold | :off | :rollback | {:step, bp} | :promote` and `canary` / `stable`
  are `%{version_id, n, errors, err, p99_us}` (`stable` nil without a stable deployment of another version).
  """
  def status(%Deployment{} = d, opts \\ []) do
    now = opts[:now] || DateTime.utc_now()
    p = policy(d.auto_rollback)
    stable = Deployments.live(d.env_id, d.script_id, :stable)
    since = Enum.max([DateTime.add(now, -@window_s), d.inserted_at], DateTime)

    sv =
      if stable && stable.script_version_id != d.script_version_id, do: stable.script_version_id

    with {:ok, stats} <- stats(d, since, opts) do
      c = Map.get(stats, d.script_version_id, @empty)
      s = (sv && Map.get(stats, sv)) || @empty
      clock = d.rollout_at || d.inserted_at
      {action, reason} = verdict(p, c, s, d.rollout_bp, clock, now)

      {:ok,
       %{
         action: action,
         reason: reason,
         policy: p,
         canary: Map.put(c, :version_id, d.script_version_id),
         stable: sv && Map.put(s, :version_id, sv),
         since: since,
         next_step_at: if(p["steps"] != [], do: DateTime.add(clock, p["step_every_s"]))
       }}
    end
  end

  defp stats(d, since, opts) do
    case opts[:stats] do
      nil -> Read.version_stats(d.env_id, d.script_id, since, opts)
      st -> {:ok, st}
    end
  end

  @doc """
  The pure verdict (03 §9.5) for policy `p`, canary and stable stats (`%{n, err, p99_us}`), the canary's share `bp`
  and its step clock: `{action, reason}`.
  """
  def verdict(%{"enabled" => false}, _c, _s, _bp, _clock, _now),
    do: {:off, "the canary monitor is off for this deployment"}

  def verdict(p, c, s, bp, clock, now) do
    min = p["min_invocations"]
    limit = max(s.err * p["max_error_rate_x"], s.err + 0.01)

    cond do
      c.n < min ->
        {:hold, "#{c.n} of #{min} canary invocations in the window"}

      c.err > limit ->
        {:rollback, "error rate #{pct(c.err)} over #{pct(limit)} (stable #{pct(s.err)})"}

      s.n >= min and c.p99_us > s.p99_us * p["p99_x"] and c.p99_us > s.p99_us + p["p99_floor_us"] ->
        {:rollback, "p99 #{c.p99_us} us over #{p["p99_x"]}x stable #{s.p99_us} us"}

      true ->
        step(p, bp, clock, now)
    end
  end

  defp step(%{"steps" => []}, _bp, _clock, _now), do: {:hold, "healthy; no rollout steps"}

  defp step(p, bp, clock, now) do
    next = p["steps"] |> Enum.map(&(&1 * 100)) |> Enum.sort() |> Enum.find(&(&1 > bp))

    cond do
      DateTime.diff(now, clock) < p["step_every_s"] ->
        {:hold, "healthy; next step #{p["step_every_s"]} s after the last one"}

      next == nil and bp < 10_000 ->
        {:hold, "healthy; at the last rollout step"}

      next == nil or next >= 10_000 ->
        {:promote, "healthy at #{bp / 100} %"}

      true ->
        {{:step, next}, "healthy at #{bp / 100} %"}
    end
  end

  defp pct(x), do: :erlang.float_to_binary(x * 100.0, decimals: 1) <> " %"
end
