defmodule Ket.Crashes.Jobs.Notify do
  @moduledoc """
  Sends one crash alert through one action of a rule (06 §2.10, queue `webhooks`, 5 attempts on the Oban backoff).
  Inserted by `Ket.Crashes.Alerts` with `unique: [period: action_interval_s, keys: [:rule_id, :issue_id, :action]]`,
  so each (rule, issue, action) sends at most once per interval. Args: `env_id`, `rule_id`, `issue_id`, `action`
  (index into the rule's actions), `event` (`trigger` | `resolve`) and the alert's snapshot (`short_id`, `title`,
  `culprit`, `level`, `priority`, `release`, `client`, `crash_id`, `reasons`, `occurrences_24h`, `users_24h`,
  `link`, `content`: the crash's fullContent cut to 64 KiB, attached to Discord as `crash.txt`; only Discord actions
  without `attach: false` carry it, as job args outlive erasure and retention). The rule is re-read: a deleted or disabled rule, or a removed action, cancels the job.
  `*_secret` fields are resolved from the env's secret values when the job runs. An `integration` action sends
  through that integration (`Ket.Integrations.deliver/3`). A `script` action runs the
  script's `jobs.run:<job>` handler from inside this job (12 §4.3 `script_job`, `Ket.Scripts.Dispatch.run_job/4`,
  logged as an invocation) with ctx `{user: null, job: {id, name, args: <the alert's data>, enqueuedAt},
  invocation: {attempt}}`; a failed or missing handler fails the job, so it retries and shows in the rule's
  delivery history (`crash_alert_rules.deliveries`).
  """
  use Oban.Worker, queue: :webhooks, max_attempts: 5

  alias Ket.Alerts.Channels
  alias Ket.Crashes.AlertRule
  alias Ket.Repo
  alias Ket.Scripts.Dispatch

  @secrets [
    {"url_secret", "url"},
    {"token_secret", "token"},
    {"routing_key_secret", "routing_key"},
    {"secret", "secret"}
  ]

  @impl Oban.Worker
  def perform(
        %Oban.Job{args: %{"rule_id" => rid, "action" => i, "env_id" => env_id} = args} = job
      ) do
    with %AlertRule{enabled: true} = rule <- Repo.get(AlertRule, rid),
         %{} = action <- Enum.at(rule.actions, i),
         %{} = env <- Ket.Tenancy.get_environment(env_id) do
      deliver(action, env.project_id, env_id, message(args, rule.name, action),
        trigger_id: "alert:#{job.id}",
        attempt: job.attempt,
        enqueued_at: job.inserted_at && DateTime.to_unix(job.inserted_at, :millisecond)
      )
    else
      _ -> {:cancel, "the rule, its action or the environment is gone"}
    end
  end

  @doc """
  Resolves `action`'s secrets in `env_id` and sends `msg` (`Ket.Alerts.Channels.deliver/2`); a `script` action
  runs the script's `jobs.run:<job>` handler with `msg.data` as the job args. Opts (script actions):
  `:trigger_id` (stable across retries, default a fresh one), `:attempt`, `:enqueued_at` (epoch ms).
  """
  @spec deliver(map(), String.t(), String.t(), map(), keyword()) :: :ok | {:error, String.t()}
  def deliver(action, project_id, env_id, msg, opts \\ [])

  def deliver(%{"type" => "script"} = a, _project_id, env_id, msg, opts),
    do: script(a, env_id, msg, opts)

  # 12 §4.1: a notification_channel integration visible in the env (env, project or org install)
  def deliver(%{"type" => "integration", "integration" => name}, project_id, env_id, msg, _opts) do
    with %{} = p <- Ket.Tenancy.get_project(project_id),
         :ok <-
           Ket.Integrations.deliver(
             %{org_id: p.org_id, project_id: project_id, env_id: env_id},
             name,
             msg
           ) do
      :ok
    else
      nil -> {:error, "the project is gone"}
      {:error, %{message: m}} -> {:error, m}
    end
  end

  def deliver(action, project_id, env_id, msg, _opts) do
    with {:ok, a} <- resolve(action, project_id, env_id), do: Channels.deliver(a, msg)
  end

  # resolve events are a PagerDuty concern
  defp script(_a, _env_id, %{action: :resolve}, _opts), do: :ok

  defp script(%{"script" => slug, "job" => name}, env_id, msg, opts) do
    hook = "jobs.run:" <> name
    trigger = opts[:trigger_id] || "alert:" <> Ecto.UUID.generate()

    ctx = fn ->
      %{
        user: nil,
        job: %{
          id: trigger,
          name: name,
          args: msg.data,
          enqueuedAt: opts[:enqueued_at] || System.os_time(:millisecond)
        },
        invocation: %{attempt: opts[:attempt] || 1}
      }
    end

    case Dispatch.run_job(env_id, hook, ctx, trigger_id: trigger, script: slug) do
      {:ok, _} -> :ok
      :none -> {:error, "script #{slug} has no live #{hook} handler in this environment"}
      {:error, e} -> {:error, "script #{slug} failed: #{script_failure(e)}"}
    end
  end

  defp script_failure(%{details: %{status: s}}) when not is_nil(s), do: to_string(s)
  defp script_failure(%{message: m}), do: m

  defp resolve(action, project_id, env_id) do
    Enum.reduce_while(@secrets, {:ok, action}, fn {from, to}, {:ok, a} ->
      case secret(a[from], project_id, env_id) do
        :none -> {:cont, {:ok, a}}
        {:ok, v} -> {:cont, {:ok, a |> Map.delete(from) |> Map.put(to, v)}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp secret(name, project_id, env_id) when is_binary(name) do
    case Ket.Secrets.value(project_id, env_id, name) do
      {:ok, v} -> {:ok, v}
      _ -> {:error, "secret #{name} has no value in this environment"}
    end
  end

  defp secret(_name, _project_id, _env_id), do: :none

  @doc "The channel message of an alert's args for `action` of the rule named `rule_name`."
  @spec message(map(), String.t(), map()) :: map()
  def message(args, rule_name, action) do
    resolve? = args["event"] == "resolve"
    head = "#{args["short_id"]} #{args["title"]}"

    text =
      if resolve? do
        "The issue was resolved · rule #{rule_name}"
      else
        [
          "#{args["level"]} · priority #{args["priority"]} · #{Enum.join(args["reasons"] || [], ", ")}",
          args["culprit"],
          details(args),
          "#{args["occurrences_24h"]} events, #{args["users_24h"]} users in the last 24 h · rule #{rule_name}"
        ]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join("\n")
      end

    %{
      title: if(resolve?, do: "Resolved: " <> head, else: head),
      text: text,
      url: args["link"],
      severity: severity(args["priority"]),
      dedup_key: args["issue_id"],
      file: file(args, action),
      data: data(args, rule_name),
      action: if(resolve?, do: :resolve, else: :trigger)
    }
  end

  defp details(args) do
    [{"release", args["release"]}, {"client", args["client"]}]
    |> Enum.reject(fn {_, v} -> v in [nil, ""] end)
    |> Enum.map_join(" · ", fn {k, v} -> "#{k} #{v}" end)
  end

  defp file(%{"content" => c}, %{"type" => "discord"} = a) when is_binary(c) and c != "" do
    if a["attach"] == false, do: nil, else: {"crash.txt", c}
  end

  defp file(_args, _action), do: nil

  defp severity(5), do: "critical"
  defp severity(4), do: "error"
  defp severity(3), do: "warning"
  defp severity(_), do: "info"

  defp data(args, rule_name),
    do: %{
      "type" => if(args["event"] == "resolve", do: "crash.issue_resolved", else: "crash.alert"),
      "env_id" => args["env_id"],
      "rule" => %{"id" => args["rule_id"], "name" => rule_name},
      "issue" => %{
        "id" => args["issue_id"],
        "short_id" => args["short_id"],
        "title" => args["title"],
        "culprit" => args["culprit"],
        "priority" => args["priority"],
        "level" => args["level"]
      },
      "crash" => %{
        "id" => args["crash_id"],
        "release" => args["release"],
        "client" => args["client"]
      },
      "reasons" => args["reasons"] || [],
      "occurrences_24h" => args["occurrences_24h"],
      "users_24h" => args["users_24h"],
      "link" => args["link"]
    }
end
