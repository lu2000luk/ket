defmodule Ket.Integrations.Annotations do
  @moduledoc """
  Annotations pushed to `annotation_sink` installs (the `grafana` kind, 12 §7.4). Kinds: `deploys`, `flags`,
  `releases`, `experiments`, `incidents`; an install sends those in its `events` config (default all).

  Sources, no new producer of events: the internal event bus (`[:ket, :webhooks, :event]`, `handle_event/4`) for
  canary steps, promotions, rollbacks and quarantines, flag rule and rollout changes and experiment start/stop;
  `Ket.Integrations.annotate/3` calls from script deploys and rollbacks (`Ket.Scripts.Deployments`), release
  deploys (`Ket.Crashes.Releases`) and incident transitions (`Ket.AlertRules`: a point when one fires, a region
  `time` … `time_end` when it resolves). Each matching install gets one `Ket.Integrations.Jobs.Annotate` job
  (retries with backoff); a failure here is logged and never fails the change.

  Payload: `%{"time" => ms, "time_end" => ms | nil, "text" => s, "tags" => ["ket", <env slug>, <kind>, …]}`.
  """
  require Logger

  alias Ket.Integrations
  alias Ket.Integrations.Jobs.Annotate

  @handler "ket-integrations-annotations"
  @kinds ~w(deploys flags releases experiments incidents)
  @events %{
    "script.canary_stepped" => {"deploys", "Canary stepped"},
    "script.canary_promoted" => {"deploys", "Canary promoted"},
    "script.canary_rolled_back" => {"deploys", "Canary rolled back"},
    "script.quarantined" => {"deploys", "Script quarantined"},
    "flags.rules_changed" => {"flags", "Flag rules changed"},
    "flag.rollout_halted" => {"flags", "Flag rollout halted"},
    "flag.scheduled_change_failed" => {"flags", "Scheduled flag change failed"},
    "experiment.started" => {"experiments", "Experiment started"},
    "experiment.stopped" => {"experiments", "Experiment stopped"},
    "experiment.concluded" => {"experiments", "Experiment concluded"}
  }
  @max_text 2000

  @doc "The annotation kinds an install may choose."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "The bus event types annotated, with their kind."
  @spec events() :: %{String.t() => String.t()}
  def events, do: Map.new(@events, fn {t, {k, _}} -> {t, k} end)

  @doc "True when an install's (merged) `config` sends annotations of `kind`."
  @spec wants?(map(), String.t()) :: boolean()
  def wants?(config, kind) do
    case config["events"] do
      [_ | _] = list -> kind in list
      _ -> true
    end
  end

  @doc false
  # a child spec entry: attaches the bus handler once per node, then exits
  def attach do
    :telemetry.detach(@handler)
    :telemetry.attach(@handler, [:ket, :webhooks, :event], &__MODULE__.handle_event/4, nil)
    :ignore
  end

  @doc false
  def handle_event(_event, _measurements, meta, _config) do
    on_event(meta)
  rescue
    e -> Logger.warning("annotations failed: #{Exception.message(e)}")
  end

  @doc "One bus event (`%{type, org_id, project_id, env_id, object}`): annotated when its type is one of `events/0`."
  @spec on_event(map()) :: :ok
  def on_event(%{type: type, org_id: org_id} = ev) when is_binary(org_id) do
    case @events[type] do
      {kind, label} ->
        subject = subject(ev[:object])

        annotate(Map.take(ev, [:org_id, :project_id, :env_id]), kind, %{
          text: if(subject, do: "#{label}: #{subject}", else: label),
          tags: [type]
        })

      nil ->
        :ok
    end
  end

  def on_event(_ev), do: :ok

  @doc """
  Queues annotation `ann` (`text`, optional `tags`, `at` and `until` DateTimes) of `kind` for every install visible
  from `scope` (`org_id`, `project_id`, `env_id`; missing ones are looked up from the narrower id) that provides
  `annotation_sink` and wants the kind. Always `:ok`.
  """
  @spec annotate(map(), String.t(), map()) :: :ok
  def annotate(scope, kind, ann) when kind in @kinds do
    with %{org_id: org} = scope when is_binary(org) <- complete(scope),
         [_ | _] = sinks <- sinks(scope, kind) do
      payload = payload(scope, kind, ann)

      Enum.each(sinks, fn i ->
        Oban.insert(
          Annotate.new(%{
            "int" => i.id,
            "env" => scope[:env_id],
            "kind" => kind,
            "annotation" => payload
          })
        )
      end)
    end

    :ok
  rescue
    e ->
      Logger.warning("annotations failed: #{Exception.message(e)}")
      :ok
  end

  defp sinks(scope, kind) do
    for %{row: i, overridden_by: nil} <- Integrations.list(scope),
        i.enabled,
        "annotation_sink" in (i.provides || []),
        wants?(i.config, kind),
        do: i
  end

  defp payload(scope, kind, ann) do
    env = scope[:env_id] && Ket.Tenancy.get_environment(scope[:env_id])

    %{
      "time" => ms(ann[:at] || DateTime.utc_now()),
      "time_end" => ann[:until] && ms(ann[:until]),
      "text" => String.slice(to_string(ann[:text]), 0, @max_text),
      "tags" =>
        Enum.uniq(["ket"] ++ if(env, do: [env.slug], else: []) ++ [kind | ann[:tags] || []])
    }
  end

  defp ms(%DateTime{} = dt), do: DateTime.to_unix(dt, :millisecond)
  defp ms(%NaiveDateTime{} = n), do: n |> DateTime.from_naive!("Etc/UTC") |> ms()

  # an env names its project, a project its org
  defp complete(scope) do
    s = Map.merge(%{org_id: nil, project_id: nil, env_id: nil}, scope)

    s =
      if is_nil(s.project_id) and is_binary(s.env_id),
        do: %{s | project_id: field(Ket.Tenancy.get_environment(s.env_id), :project_id)},
        else: s

    if is_nil(s.org_id) and is_binary(s.project_id),
      do: %{s | org_id: field(Ket.Tenancy.get_project(s.project_id), :org_id)},
      else: s
  end

  defp field(nil, _k), do: nil
  defp field(row, k), do: Map.get(row, k)

  defp subject(%{} = o) do
    Enum.find_value(~w(key slug name script id), fn k ->
      v = o[k] || o[String.to_existing_atom(k)]
      if is_binary(v), do: v
    end)
  end

  defp subject(_o), do: nil
end
