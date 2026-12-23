defmodule Ket.Cloudflare.Monitors do
  @moduledoc """
  Tracked workers, traffic zones and the usage of accounts as KRM monitors (28 §15.1, §19 idea 8): `platform =
  'cloudflare'`, `group_key = 'cloudflare:<account id>'`, without agent, token or config editor. `platform_ref`: `kind`
  (`worker` | `zone` | `account`), `integration_id`, `account_id`, and `script_name` (`modified_on`, `version`,
  `crons`) or `zone_id` and `zone`.

  - Names: `cf.<script>`, `cf.zone.<zone>` and `cf.account.<id>`, with a numeric suffix when taken.
  - **State** follows the data: `online` while the worker exists or has requests, `degraded` while its error ratio of
    the last 15 minutes is over its limit (5 % unless the worker sets its own) or the last run of one of its Cron
    Triggers is missing (`Ket.Cloudflare.Crons`), `retired` once it is missing from the
    account's script list for 24 hours, untracked, or its connection is gone or off. Never `offline`: a worker without
    traffic is not down. `krm.statusChanged` fires as for every monitor.
  - Retired monitors are deleted after `KET_CLOUDFLARE_RETIRED_KEEP_DAYS`; their series keep their own retention.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Cloudflare.Workers
  alias Ket.Integrations.Integration
  alias Ket.Krm
  alias Ket.Krm.Monitor
  alias Ket.Railway.Monitors, as: Platform
  alias Ket.Repo

  @platform "cloudflare"
  @absent_ms 24 * 3_600_000

  @type item :: %{
          required(:kind) => String.t(),
          required(:id) => String.t(),
          required(:account) => String.t(),
          required(:env_id) => String.t(),
          optional(atom()) => term()
        }

  @doc "The Cloudflare monitors of an env: `%{{kind, account id, script name or zone id} => monitor}`."
  @spec index(String.t()) :: %{{String.t(), String.t(), String.t()} => Monitor.t()}
  def index(env_id) do
    from(m in Monitor, where: m.env_id == ^env_id and m.platform == @platform)
    |> Repo.all()
    |> Map.new(&{ref_key(&1.platform_ref || %{}), &1})
  end

  defp ref_key(%{"kind" => "zone"} = ref), do: {"zone", ref["account_id"], ref["zone_id"]}
  defp ref_key(%{"kind" => "account", "account_id" => id}), do: {"account", id, id}
  defp ref_key(ref), do: {"worker", ref["account_id"], ref["script_name"]}

  @doc "The monitor of `item` (a tracked worker or zone of `install`), created on first sight."
  @spec ensure(map(), item(), Integration.t()) :: {:ok, Monitor.t()} | {:error, term()}
  def ensure(index, item, install) do
    ref = %{
      "kind" => item.kind,
      "integration_id" => install.id,
      "account_id" => item.account
    }

    ref =
      case item do
        %{kind: "zone"} -> Map.merge(ref, %{"zone_id" => item.id, "zone" => item.name})
        %{kind: "account"} -> ref
        _ -> Map.put(ref, "script_name", item.script)
      end

    case index[ref_key(ref)] do
      nil -> create(item, ref, install.org_id)
      m -> {:ok, put_ref(m, ref)}
    end
  end

  defp create(item, ref, org_id) do
    {name, what} =
      case item.kind do
        "zone" -> {"cf.zone." <> Platform.slug(item.name), "zone #{item.name}"}
        "account" -> {"cf.account." <> Platform.slug(item.id), "account #{item.id}, usage"}
        "worker" -> {"cf." <> Platform.slug(item.script), "Worker #{item.script}"}
      end

    case Platform.target(item.env_id) do
      %{org_id: ^org_id} = target ->
        Krm.create_monitor(
          target,
          %{
            name: Platform.unique_name(item.env_id, name),
            description: "Cloudflare #{what}",
            platform: @platform,
            platform_ref: ref,
            group_key: "cloudflare:" <> item.account
          },
          @platform
        )

      _ ->
        {:error,
         Ket.Error.new(
           :not_found,
           "The environment #{item.env_id} is not one of this organization, so #{what} has no place for its " <>
             "metrics. Choose another with cloudflare_workers.track or the connection's env_id."
         )}
    end
  end

  @doc "Merges `ref` into a monitor's `platform_ref`."
  @spec put_ref(Monitor.t(), map()) :: Monitor.t()
  def put_ref(m, ref) do
    merged = Map.merge(m.platform_ref || %{}, ref)

    if merged == m.platform_ref,
      do: m,
      else: m |> Ecto.Changeset.change(platform_ref: merged) |> Repo.update!()
  end

  @doc """
  Sets a worker monitor's state (see the moduledoc) from `facts`: `present` (in the script list; nil when unknown),
  `seen_ms` (last in the list or with requests), `ratio` and its `limit`, `late` (`{cron, ms}` of a run that did not
  arrive). A disabled monitor stays disabled.
  """
  @spec follow(Monitor.t(), map(), integer()) :: {:ok, Monitor.t()}
  def follow(%Monitor{enabled: false} = m, _facts, _now), do: {:ok, m}

  def follow(m, facts, now) do
    cond do
      facts.present == false and now - (facts.seen_ms || 0) > @absent_ms ->
        Krm.set_state(m, "retired", "cloudflare: not in the account's script list for 24 hours")

      is_float(facts.ratio) and facts.ratio > facts.limit ->
        Krm.set_state(m, "degraded", "cloudflare: #{percent(facts.ratio)} errors in 15 minutes")

      match?({_, _}, facts[:late]) ->
        {cron, ms} = facts.late
        at = ms |> div(1000) |> DateTime.from_unix!() |> Calendar.strftime("%H:%M UTC")
        Krm.set_state(m, "degraded", "cloudflare: the #{at} run of #{cron} did not arrive")

      true ->
        Krm.set_state(m, "online", "cloudflare: running")
    end
  end

  defp percent(r), do: "#{Float.round(r * 100, 1)} %"

  @doc """
  Retires every Cloudflare monitor that none of `installs` tracks in its env: an untracked worker or zone, one that
  moved to another env, or one whose connection is gone or off (leave it out of `installs`). `only`: just the monitors
  of that install.
  """
  @spec retire_untracked([Integration.t()], String.t() | nil) :: :ok
  def retire_untracked(installs, only \\ nil) do
    tracked = for i <- installs, t <- Workers.monitored(i), into: MapSet.new(), do: key(i.id, t)

    for m <- Repo.all(from(m in Monitor, where: m.platform == @platform and m.state != "retired")),
        ref = m.platform_ref || %{},
        only == nil or ref["integration_id"] == only,
        not MapSet.member?(tracked, monitor_key(ref, m.env_id)),
        do: Krm.set_state(m, "retired", "cloudflare: not tracked")

    :ok
  end

  defp key(install_id, t), do: {install_id, t.kind, t.id, t.env_id}

  defp monitor_key(%{"kind" => "zone"} = ref, env_id),
    do: {ref["integration_id"], "zone", ref["zone_id"], env_id}

  defp monitor_key(%{"kind" => "account"} = ref, env_id),
    do: {ref["integration_id"], "account", ref["account_id"], env_id}

  defp monitor_key(ref, env_id),
    do: {ref["integration_id"], "worker", "#{ref["account_id"]}/#{ref["script_name"]}", env_id}

  @doc "Deletes monitors retired more than `KET_CLOUDFLARE_RETIRED_KEEP_DAYS` ago; returns how many."
  @spec delete_retired(DateTime.t()) :: non_neg_integer()
  def delete_retired(now) do
    keep = Ket.Cloudflare.setting(:cloudflare_retired_keep_days)
    Platform.delete_retired(now, keep, @platform)
  end
end
