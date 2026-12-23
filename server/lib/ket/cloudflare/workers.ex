defmodule Ket.Cloudflare.Workers do
  @moduledoc """
  The workers and zones a `cloudflare` install tracks as KRM monitors (28 §15.1), kept in its config:

    * `workers`: `"<account id>/<script name>"`, at most `KET_CLOUDFLARE_MAX_WORKERS`; `worker_envs` (worker → Ket env,
      else the install's `env_id`) and `worker_error_ratios` (worker → the error ratio that shows `degraded`);
    * `traffic_zones`: zone ids whose end-user requests are read (off by default), in the install's env.

  `track/4` and `untrack/2` back `cloudflare_workers.track` and `.untrack`; the zones and the pace (`budget_share`,
  `metrics_every_s`) are set with `integrations.update`.
  """
  alias Ket.Cloudflare
  alias Ket.Cloudflare.{Client, Monitors, Poller}
  alias Ket.Error
  alias Ket.Integrations
  alias Ket.Integrations.Integration

  @error_ratio 0.05
  @script ~r/\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,254}\z/

  @doc "The error ratio over which a worker shows `degraded` unless it sets its own."
  def default_error_ratio, do: @error_ratio

  @doc """
  What install `i` tracks: `[%{kind: "worker", id, account, script, env_id, error_ratio} | %{kind: "zone", id,
  env_id}]`. Workers of an account the install no longer uses, and items without an env, are left out.
  """
  @spec tracked(Integration.t()) :: [map()]
  def tracked(%Integration{config: cfg} = i) do
    accounts = cfg["account_ids"] || []

    workers =
      for id <- Enum.uniq(cfg["workers"] || []),
          [account, script] <- [String.split(id, "/", parts: 2)],
          account in accounts,
          env_id = env(i, id) do
        ratio = (cfg["worker_error_ratios"] || %{})[id] || @error_ratio

        %{
          kind: "worker",
          id: id,
          account: account,
          script: script,
          env_id: env_id,
          error_ratio: ratio
        }
      end

    zones =
      for id <- Enum.uniq(cfg["traffic_zones"] || []),
          env_id = env(i, nil),
          do: %{kind: "zone", id: id, env_id: env_id}

    workers ++ zones
  end

  @doc """
  What of install `i` has a monitor: `tracked/1` and, for the usage of `Ket.Cloudflare.Usage`, each account with a
  tracked worker (`%{kind: "account", id, account, env_id}`), in the install's env, else its first worker's.
  """
  @spec monitored(Integration.t()) :: [map()]
  def monitored(i) do
    tracked = tracked(i)

    accounts =
      for %{kind: "worker"} = w <- tracked do
        %{kind: "account", id: w.account, account: w.account, env_id: env(i, nil) || w.env_id}
      end

    tracked ++ Enum.uniq_by(accounts, & &1.id)
  end

  defp env(i, id), do: (i.config["worker_envs"] || %{})[id] || i.config["env_id"] || i.env_id

  @doc """
  Tracks worker `attrs.script` of `attrs.account_id` (needed only when the install uses several accounts), or changes
  a tracked one: `env_id`, `error_ratio`, `backfill_days` (default 7, 0 = none; for a newly tracked worker).
  `scripts`: the account's script names when Cloudflare answered (`scripts/2`), so a mistyped name is refused.
  `{:ok, install, worker id, changes}`.
  """
  @spec track(Integration.t(), map(), [String.t()] | nil, integer()) ::
          {:ok, Integration.t(), String.t(), map()} | {:error, Error.t()}
  def track(%Integration{} = i, attrs, scripts, now) do
    with {:ok, {i, id, new?, before}} <- Integrations.with_lock(i, &put(&1, attrs, scripts)) do
      worker = Enum.find(tracked(i), &(&1.id == id))
      i = if before && before.env_id != worker.env_id, do: moved(i, id), else: i
      i = if new?, do: history(i, id, attrs[:backfill_days] || 7, now), else: i
      Poller.enqueue(i.id)
      {:ok, i, id, %{worker: [before, worker]}}
    end
  end

  defp put(i, attrs, scripts) do
    with {:ok, account} <- account(i, attrs[:account_id]),
         :ok <- script(attrs.script, account, scripts),
         id = account <> "/" <> attrs.script,
         old = i.config["workers"] || [],
         new? = id not in old,
         :ok <- room(old, new?),
         :ok <- has_env(i, id, attrs[:env_id]),
         :ok <- Cloudflare.own_env(attrs[:env_id], i.org_id),
         before = Enum.find(tracked(i), &(&1.id == id)),
         {:ok, i, _} <- save(i, changes(i, id, attrs, old)),
         do: {:ok, {i, id, new?, before}}
  end

  # the new env's monitor starts its own series, the old one's retires
  defp moved(i, id) do
    i = Poller.forget(i, [id])
    Monitors.retire_untracked([i], i.id)
    i
  end

  defp history(i, _id, 0, _now), do: i
  defp history(i, id, days, now), do: Poller.backfill(i, [id], days, now)

  defp changes(i, id, attrs, old) do
    put = fn key, v ->
      map = i.config[key] || %{}
      if v == nil, do: map, else: Map.put(map, id, v)
    end

    %{
      "workers" => Enum.uniq(old ++ [id]),
      "worker_envs" => put.("worker_envs", attrs[:env_id]),
      "worker_error_ratios" => put.("worker_error_ratios", attrs[:error_ratio])
    }
  end

  @doc "Stops tracking a worker: its monitor retires, its backfill stops; stored metrics stay until their retention."
  @spec untrack(Integration.t(), map()) ::
          {:ok, Integration.t(), String.t(), map()} | {:error, Error.t()}
  def untrack(%Integration{} = i, attrs) do
    with {:ok, {i, id}} <- Integrations.with_lock(i, &remove(&1, attrs)) do
      i = Poller.forget(i, [id])
      Monitors.retire_untracked([i], i.id)
      {:ok, i, id, %{worker: [id, nil]}}
    end
  end

  defp remove(i, attrs) do
    with {:ok, account} <- account(i, attrs[:account_id]),
         {:ok, id} <- worker(i, account <> "/" <> attrs.script) do
      drop = fn key -> Map.delete(i.config[key] || %{}, id) end

      config = %{
        "workers" => List.delete(i.config["workers"], id),
        "worker_envs" => drop.("worker_envs"),
        "worker_error_ratios" => drop.("worker_error_ratios")
      }

      with {:ok, i, _} <- save(i, config), do: {:ok, {i, id}}
    end
  end

  @doc "`{:ok, id}` when `id` (`<account id>/<script name>`) is tracked, else what to do."
  @spec worker(Integration.t(), String.t()) :: {:ok, String.t()} | {:error, Error.t()}
  def worker(i, id) do
    if id in (i.config["workers"] || []),
      do: {:ok, id},
      else:
        {:error,
         Error.new(
           :not_found,
           "The Worker #{id} is not tracked. Track it with cloudflare_workers.track; " <>
             "cloudflare_metrics.streams lists the tracked ones."
         )}
  end

  @doc "The account a call means: the given one when the install uses it, else the install's only account."
  @spec account(Integration.t(), String.t() | nil) :: {:ok, String.t()} | {:error, Error.t()}
  def account(i, id) do
    ids = i.config["account_ids"] || []

    cond do
      id in ids ->
        {:ok, id}

      id == nil and length(ids) == 1 ->
        {:ok, hd(ids)}

      id == nil ->
        invalid(
          "account_needed",
          "This connection uses #{length(ids)} accounts, so say which one the Worker is in: account_id is one of " <>
            "#{Enum.join(ids, ", ")}."
        )

      true ->
        invalid(
          "unknown_account",
          "This connection does not use account #{id}. Its accounts: #{Enum.join(ids, ", ")}. Add one with " <>
            "cloudflare.connect (id, account_ids)."
        )
    end
  end

  defp script(name, account, scripts) do
    cond do
      not (name =~ @script) ->
        invalid(
          "bad_script",
          "script is the Worker's name as Cloudflare shows it: letters, digits, _ . and -, at most 255 characters."
        )

      is_list(scripts) and name not in scripts ->
        {:error,
         Error.new(
           :not_found,
           "Account #{account} has no Worker named #{name}.#{suggestions(name, scripts)} Names are case sensitive.",
           %{reason: "unknown_worker"}
         )}

      true ->
        :ok
    end
  end

  defp suggestions(_name, []), do: " It has no Workers at all."

  defp suggestions(name, scripts) do
    near = scripts |> Enum.sort_by(&String.jaro_distance(&1, name), :desc) |> Enum.take(5)
    " Close names: #{Enum.join(near, ", ")}."
  end

  defp room(_old, false), do: :ok

  defp room(old, true) do
    max = Cloudflare.setting(:cloudflare_max_workers)

    if length(old) < max,
      do: :ok,
      else:
        {:error,
         Error.new(
           :conflict,
           "This connection already tracks #{length(old)} Workers, the most KET_CLOUDFLARE_MAX_WORKERS allows. " <>
             "Untrack one, or raise the limit.",
           %{reason: "max_workers", limit: max}
         )}
  end

  defp has_env(i, id, env_id) do
    if env_id || env(i, id),
      do: :ok,
      else:
        invalid(
          "env_needed",
          "Say which environment gets the Worker's metrics: pass env_id, or set the connection's env_id once with " <>
            "integrations.update."
        )
  end

  @doc """
  The script names of `account` at Cloudflare, or nil when Cloudflare did not answer or the token may not list them:
  tracking then goes on without the check.
  """
  @spec scripts(Integration.t(), String.t()) :: [String.t()] | nil
  def scripts(i, account) do
    with {:ok, %{credentials: %{"token" => token}}} <- Integrations.resolved(i, i.env_id),
         {:ok, rows, _} <-
           Client.request(token, "GET", ["accounts", account, "workers", "scripts"]) do
      for %{"id" => name} <- List.wrap(rows), do: name
    else
      _ -> nil
    end
  end

  # the install's own level, so `Integrations.update/3` changes the install itself
  defp save(i, config) do
    scope = %{org_id: i.org_id, project_id: i.project_id, env_id: i.env_id}
    Integrations.update(scope, i.id, %{config: config})
  end

  defp invalid(reason, message),
    do: {:error, Error.new(:invalid_input, message, %{reason: reason})}
end
