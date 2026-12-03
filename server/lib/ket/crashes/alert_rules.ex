defmodule Ket.Crashes.AlertRules do
  @moduledoc """
  Crash alert rules (06 §2.10): env-level `crash_alert_rules` rows, validated here, and `get/1`, the compiled
  per-env snapshot (kind `:crash_alerts`) the alert evaluator reads: the enabled rules, the `crash.report`
  invocation filter (`Ket.Crashes.Settings.report_filter/1`) and the env's project, org and slugs. Cached per node
  for 10 s in a table owned by `Ket.Crashes.Janitor`, cleared at once on every node by `changed/1` and by a crash
  settings change; without the table every read goes to the app DB.

  A rule (string keys):

    * `match`: `any` (default) or `all` of `conditions` (1..10): `new_issue`, `regression`,
      `frequency {count, window_s}` (occurrences ≥ count in the last window_s), `users {count, window_s}` (unique
      users), `priority_at_least {priority}` (the occurrence priority after hooks), `issue_escalating` (the last
      hour ≥ 3× the issue's hourly 7-day baseline and ≥ 5 occurrences); windows 60..86400 s;
    * `filters` (≤ 20, all must hold for the occurrence): `level {in}`, `client {in}` (slugs), `release {in}`,
      `tag {key, value}`, `handled {value}`;
    * `actions` (1..10): `discord {url | url_secret, mention?, attach?}`, `slack {url | url_secret}` or
      `slack {token_secret, channel}`, `email {to}`, `webhook {url | url_secret, secret?}` (signing secret),
      `pagerduty {routing_key_secret, severity?}`, `msteams {url | url_secret}`, `script {script, job}` (runs the
      deployed script's `jobs.run:<job>` handler with the alert as the job args, 12 §4.3 `script_job`),
      `integration {integration}` (or `{integration}` alone: a `notification_channel` integration by name, 12 §4.1);
      `*_secret` fields name project secrets (`Ket.Secrets`), resolved when the alert is sent;
    * `action_interval_s` (60..604800, default 1800): each (rule, issue, action) fires at most once per interval;
    * `digest` (`hour | day | week` or null): the rule's email actions send one digest of the new issues per
      window instead of one mail per alert (the other actions still fire per alert);
    * `enabled` (default true).
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Alerts.SMTP
  alias Ket.Crashes.{AlertRule, Settings}
  alias Ket.{Error, Repo}

  @table :ket_crash_alert_rules
  @topic "ket:crash_alert_rules"
  @ttl_ms 10_000
  @conditions ~w(new_issue regression frequency users priority_at_least issue_escalating)
  @levels ~w(debug info warning error fatal)
  @digests ~w(hour day week)
  @severities ~w(critical error warning info)
  @secret ~r/\A[A-Za-z_][A-Za-z0-9_-]{0,63}\z/
  @integration ~r/\A[A-Za-z0-9][A-Za-z0-9_\-]{0,62}\z/
  @script ~r/\A[a-z0-9][a-z0-9_-]{0,62}\z/
  @job ~r/\A[A-Za-z0-9][A-Za-z0-9_.:-]{0,119}\z/
  @max_rules 200

  @doc "The digest window units."
  def digests, do: @digests

  # -- CRUD

  @doc "A page of the env's rules, oldest first (`limit`/`after`)."
  @spec list(String.t(), keyword()) ::
          {:ok, {[AlertRule.t()], String.t() | nil}} | {:error, term()}
  def list(env_id, opts) do
    from(r in AlertRule, where: r.env_id == ^env_id)
    |> Repo.Page.query([asc: :id], opts[:limit], opts[:after])
  end

  @doc "One rule of the env, or `not_found`."
  @spec fetch(String.t(), String.t()) :: {:ok, AlertRule.t()} | {:error, Error.t()}
  def fetch(env_id, id) do
    with {:ok, _} <- Ket.ID.decode(id, "alr"),
         %AlertRule{} = r <- Repo.get_by(AlertRule, id: id, env_id: env_id) do
      {:ok, r}
    else
      _ -> {:error, Error.new(:not_found, "alert rule not found")}
    end
  end

  @doc "Creates a rule in `target` (`%{env_id, project_id}`) from `params` (see the moduledoc)."
  @spec create(map(), map(), String.t() | nil) :: {:ok, AlertRule.t()} | {:error, Error.t()}
  def create(target, params, created_by) do
    count = Repo.aggregate(from(r in AlertRule, where: r.env_id == ^target.env_id), :count)

    with :ok <-
           if(count < @max_rules,
             do: :ok,
             else: invalid("at most #{@max_rules} rules per environment")
           ),
         {:ok, attrs} <- validate(stringify(params), target.project_id) do
      now = DateTime.utc_now()

      rule =
        Repo.insert!(
          struct(
            AlertRule,
            Map.merge(attrs, %{env_id: target.env_id, created_by: created_by, digest_sent_at: now})
          )
        )

      changed(target.env_id)
      {:ok, rule}
    end
  end

  @doc "Changes the given fields of a rule (the result is validated whole)."
  @spec update(map(), String.t(), map()) :: {:ok, AlertRule.t(), map()} | {:error, Error.t()}
  def update(target, id, params) do
    with {:ok, rule} <- fetch(target.env_id, id),
         merged = Map.merge(view_fields(rule), stringify(params)),
         {:ok, attrs} <- validate(merged, target.project_id) do
      changes = for {k, v} <- attrs, Map.get(rule, k) != v, into: %{}, do: {k, v}

      changes =
        if Map.has_key?(changes, :digest),
          do: Map.put(changes, :digest_sent_at, DateTime.utc_now()),
          else: changes

      rule = rule |> Ecto.Changeset.change(changes) |> Repo.update!()
      changed(target.env_id)
      {:ok, rule, changes}
    end
  end

  @doc "Deletes a rule."
  @spec delete(String.t(), String.t()) :: {:ok, AlertRule.t()} | {:error, Error.t()}
  def delete(env_id, id) do
    with {:ok, rule} <- fetch(env_id, id) do
      Repo.delete!(rule)
      changed(env_id)
      {:ok, rule}
    end
  end

  @doc """
  The delivery history of rule `rule_id`: its `Ket.Crashes.Jobs.Notify` jobs (one per action and alert), newest
  first, `limit` per page after job id `after`, while Oban keeps them (`Ket.Jobs.Prune`). `{jobs, next}`.
  """
  @spec deliveries(String.t(), pos_integer(), integer() | nil) ::
          {[Oban.Job.t()], integer() | nil}
  def deliveries(rule_id, limit, after_id) do
    q =
      from(j in Oban.Job,
        where: j.worker == "Ket.Crashes.Jobs.Notify",
        order_by: [desc: j.id],
        limit: ^(limit + 1)
      )

    q = if after_id, do: from(j in q, where: j.id < ^after_id), else: q

    # the rule in the args, per dialect (jsonb on Postgres, JSON text on the SQLite family)
    q =
      if Repo.dialect() == :postgres,
        do: from(j in q, where: fragment("?->>'rule_id'", j.args) == ^rule_id),
        else: from(j in q, where: fragment("json_extract(?, '$.rule_id')", j.args) == ^rule_id)

    jobs = Repo.all(q)

    if length(jobs) > limit,
      do: {Enum.take(jobs, limit), Enum.at(jobs, limit - 1).id},
      else: {jobs, nil}
  end

  defp view_fields(r),
    do: %{
      "name" => r.name,
      "match" => r.match,
      "conditions" => r.conditions,
      "filters" => r.filters,
      "actions" => r.actions,
      "action_interval_s" => r.action_interval_s,
      "digest" => r.digest,
      "enabled" => r.enabled
    }

  # -- validation

  @doc """
  Validates 0..10 channel actions (the `actions` shape above) of `project_id` for another notifier (anomaly
  findings, digests); errors name `field`. `{:ok, actions}` normalized.
  """
  @spec validate_actions(term(), String.t(), String.t()) :: {:ok, [map()]} | {:error, Error.t()}
  def validate_actions(actions, project_id, field),
    do: list(actions, 0, 10, field, &action(stringify(&1), project_id))

  defp validate(p, project_id) do
    with {:ok, name} <- name(p["name"]),
         {:ok, match} <- one_of(p["match"] || "any", ~w(any all), "match"),
         {:ok, conditions} <- list(p["conditions"], 1, 10, "conditions", &condition/1),
         {:ok, filters} <- list(p["filters"] || [], 0, 20, "filters", &filter/1),
         {:ok, actions} <- list(p["actions"], 1, 10, "actions", &action(&1, project_id)),
         {:ok, interval} <- int(p["action_interval_s"] || 1800, 60, 604_800, "action_interval_s"),
         {:ok, digest} <- digest(p["digest"]),
         {:ok, enabled} <- bool(Map.get(p, "enabled", true), "enabled") do
      {:ok,
       %{
         name: name,
         match: match,
         conditions: conditions,
         filters: filters,
         actions: actions,
         action_interval_s: interval,
         digest: digest,
         enabled: enabled
       }}
    end
  end

  defp name(n) when is_binary(n) and byte_size(n) in 1..200, do: {:ok, n}
  defp name(_), do: invalid("name must be 1..200 bytes")

  defp digest(nil), do: {:ok, nil}
  defp digest(d), do: one_of(d, @digests, "digest")

  defp list(l, min, max, field, fun) when is_list(l) and length(l) in min..max//1 do
    Enum.reduce_while(Enum.with_index(l), {:ok, []}, fn {item, i}, {:ok, acc} ->
      case fun.(item) do
        {:ok, v} -> {:cont, {:ok, [v | acc]}}
        {:error, %Error{message: m}} -> {:halt, invalid("#{field}[#{i}]: #{m}")}
      end
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      e -> e
    end)
  end

  defp list(_l, min, max, field, _fun),
    do: invalid("#{field} must be a list of #{min}..#{max} items")

  defp condition(%{"type" => t} = c) when t in ~w(frequency users) do
    with {:ok, n} <- int(c["count"], 1, 10_000_000, "count"),
         {:ok, w} <- int(c["window_s"], 60, 86_400, "window_s"),
         do: {:ok, %{"type" => t, "count" => n, "window_s" => w}}
  end

  defp condition(%{"type" => "priority_at_least"} = c) do
    with {:ok, p} <- int(c["priority"], 1, 5, "priority"),
         do: {:ok, %{"type" => "priority_at_least", "priority" => p}}
  end

  defp condition(%{"type" => t}) when t in @conditions, do: {:ok, %{"type" => t}}
  defp condition(_), do: invalid("type must be one of #{Enum.join(@conditions, ", ")}")

  defp filter(%{"type" => "level", "in" => l}) do
    if is_list(l) and l != [] and Enum.all?(l, &(&1 in @levels)),
      do: {:ok, %{"type" => "level", "in" => l}},
      else: invalid("level filter needs in: a non-empty list of #{Enum.join(@levels, ", ")}")
  end

  defp filter(%{"type" => t, "in" => l}) when t in ~w(client release) do
    if is_list(l) and length(l) in 1..50 and
         Enum.all?(l, &(is_binary(&1) and byte_size(&1) in 1..200)),
       do: {:ok, %{"type" => t, "in" => l}},
       else: invalid("#{t} filter needs in: 1..50 strings")
  end

  defp filter(%{"type" => "tag", "key" => k, "value" => v})
       when is_binary(k) and byte_size(k) in 1..32 and is_binary(v) and byte_size(v) <= 200,
       do: {:ok, %{"type" => "tag", "key" => k, "value" => v}}

  defp filter(%{"type" => "handled", "value" => v}) when is_boolean(v),
    do: {:ok, %{"type" => "handled", "value" => v}}

  defp filter(_),
    do:
      invalid(
        "filter must be level {in}, client {in}, release {in}, tag {key, value} or handled {value}"
      )

  defp action(%{"type" => "discord"} = a, p) do
    with {:ok, target} <- target(a, p),
         {:ok, mention} <- optional(a["mention"], ~w(everyone here), "mention"),
         {:ok, attach} <- bool(Map.get(a, "attach", true), "attach"),
         do:
           {:ok,
            Map.merge(target, %{"type" => "discord", "mention" => mention, "attach" => attach})}
  end

  defp action(%{"type" => "slack", "token_secret" => _} = a, p) do
    with {:ok, s} <- secret(a["token_secret"], p, "token_secret"),
         true <-
           (is_binary(a["channel"]) and byte_size(a["channel"]) in 1..80) or
             invalid("channel is required") do
      {:ok, %{"type" => "slack", "token_secret" => s, "channel" => a["channel"]}}
    end
  end

  defp action(%{"type" => t} = a, p) when t in ~w(slack msteams) do
    with {:ok, target} <- target(a, p), do: {:ok, Map.put(target, "type", t)}
  end

  defp action(%{"type" => "webhook"} = a, p) do
    with {:ok, target} <- target(a, p),
         {:ok, signing} <- optional_secret(a["secret"], p, "secret"),
         do: {:ok, Map.merge(target, %{"type" => "webhook", "secret" => signing})}
  end

  defp action(%{"type" => "email", "to" => to}, _p) do
    if is_list(to) and length(to) in 1..50 and Enum.all?(to, &SMTP.address?/1),
      do: {:ok, %{"type" => "email", "to" => to}},
      else: invalid("email needs to: 1..50 addresses")
  end

  defp action(%{"type" => "pagerduty"} = a, p) do
    with {:ok, s} <- secret(a["routing_key_secret"], p, "routing_key_secret"),
         {:ok, sev} <- optional(a["severity"], @severities, "severity"),
         do: {:ok, %{"type" => "pagerduty", "routing_key_secret" => s, "severity" => sev}}
  end

  defp action(%{"type" => "script"} = a, _p) do
    cond do
      not (is_binary(a["script"]) and Regex.match?(@script, a["script"])) ->
        invalid("script must be a script slug")

      not (is_binary(a["job"]) and Regex.match?(@job, a["job"])) ->
        invalid("job must name the script's jobs.run:<job> handler")

      true ->
        {:ok, %{"type" => "script", "script" => a["script"], "job" => a["job"]}}
    end
  end

  # 12 §4.1: a notification_channel integration of the org, project or env, by name
  defp action(%{"type" => "integration"} = a, _p) do
    if is_binary(a["integration"]) and Regex.match?(@integration, a["integration"]),
      do: {:ok, %{"type" => "integration", "integration" => a["integration"]}},
      else: invalid("integration must name an integration")
  end

  defp action(%{"integration" => _} = a, p) when not is_map_key(a, "type"),
    do: action(Map.put(a, "type", "integration"), p)

  defp action(_a, _p),
    do:
      invalid(
        "type must be one of discord, slack, email, webhook, pagerduty, msteams, script, integration"
      )

  # a webhook-like target: a plain http(s) url or the name of a secret holding it
  defp target(%{"url_secret" => s}, p) when is_binary(s) do
    with {:ok, s} <- secret(s, p, "url_secret"), do: {:ok, %{"url_secret" => s}}
  end

  defp target(%{"url" => url}, _p) when is_binary(url) and byte_size(url) <= 2000 do
    case Ket.Egress.parse(url) do
      {:ok, _} -> {:ok, %{"url" => url}}
      _ -> invalid("url must be an http(s) URL")
    end
  end

  defp target(_a, _p), do: invalid("url or url_secret is required")

  defp optional_secret(nil, _p, _field), do: {:ok, nil}
  defp optional_secret(s, p, field), do: secret(s, p, field)

  defp secret(name, project_id, field) do
    cond do
      not (is_binary(name) and Regex.match?(@secret, name)) ->
        invalid("#{field} must be a secret name")

      match?({:ok, _}, Ket.Secrets.get(project_id, name)) ->
        {:ok, name}

      true ->
        invalid("#{field}: no secret named #{name} in this project")
    end
  end

  defp optional(nil, _allowed, _field), do: {:ok, nil}
  defp optional(v, allowed, field), do: one_of(v, allowed, field)

  defp one_of(v, allowed, field) do
    if v in allowed,
      do: {:ok, v},
      else: invalid("#{field} must be one of #{Enum.join(allowed, ", ")}")
  end

  defp int(n, min, max, _field) when is_integer(n) and n >= min and n <= max, do: {:ok, n}
  defp int(_n, min, max, field), do: invalid("#{field} must be an integer #{min}..#{max}")

  defp bool(b, _field) when is_boolean(b), do: {:ok, b}
  defp bool(_b, field), do: invalid("#{field} must be a boolean")

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}

  defp stringify(%{} = m) when not is_struct(m),
    do: Map.new(m, fn {k, v} -> {to_string(k), stringify(v)} end)

  defp stringify(l) when is_list(l), do: Enum.map(l, &stringify/1)
  defp stringify(v), do: v

  # -- the compiled snapshot

  @doc """
  The `:crash_alerts` snapshot of `env_id`: `%{rules: [rule], filter, env_id, project_id, org_id, links}` (rules
  as maps with atom keys), nil for an unknown env; cached per node for 10 s. App DB unreachable: no rules (2 s).
  """
  @spec get(String.t()) :: map() | nil
  def get(env_id) do
    now = System.monotonic_time(:millisecond)

    case lookup(env_id) do
      {v, expires} when expires > now -> v
      _ -> load(env_id, now)
    end
  end

  defp lookup(env_id) do
    case :ets.lookup(@table, env_id) do
      [{_, v, expires}] -> {v, expires}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp load(env_id, now) do
    put_cache(env_id, snapshot(env_id), now + @ttl_ms)
  rescue
    e ->
      Logger.warning("crash alert rules of #{env_id} unavailable: #{Exception.message(e)}")
      put_cache(env_id, nil, now + 2_000)
  end

  defp snapshot(env_id) do
    with {:ok, _} <- Ket.ID.decode(env_id, "env"),
         %{} = env <- Ket.Tenancy.get_environment(env_id),
         %{} = project <- Ket.Tenancy.get_project(env.project_id) do
      org = Ket.Tenancy.get_org(project.org_id)

      rules =
        Repo.all(from(r in AlertRule, where: r.env_id == ^env_id and r.enabled, order_by: r.id))

      %{
        env_id: env_id,
        project_id: env.project_id,
        org_id: project.org_id,
        slug: project.slug,
        filter: Settings.report_filter(env.settings),
        link: link(org && org.slug, project.slug, env.slug),
        rules: Enum.map(rules, &compile/1)
      }
    else
      _ -> nil
    end
  end

  @doc "A rule as the evaluator reads it."
  @spec compile(AlertRule.t()) :: map()
  def compile(r),
    do: %{
      id: r.id,
      name: r.name,
      match: r.match,
      conditions: r.conditions,
      filters: r.filters,
      actions: r.actions,
      interval: r.action_interval_s,
      digest: r.digest
    }

  # the dashboard's issue page (`KET_PUBLIC_URL`), nil without one
  defp link(org, project, env) do
    case Keyword.get(Application.get_env(:ket, :boot, []), :public_url) do
      base when is_binary(base) and is_binary(org) ->
        String.trim_trailing(base, "/") <> "/#{org}/#{project}/#{env}/issues/"

      _ ->
        nil
    end
  end

  defp put_cache(env_id, v, expires) do
    :ets.insert(@table, {env_id, v, expires})
    v
  rescue
    ArgumentError -> v
  end

  @doc false
  def create, do: :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])

  @doc false
  def topic, do: @topic

  @doc "Drops the cached snapshot of `env_id` on this node."
  @spec invalidate(String.t()) :: :ok
  def invalidate(env_id) do
    :ets.delete(@table, env_id)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "After the outermost commit: clears `env_id`'s snapshot on every node."
  @spec changed(String.t()) :: :ok
  def changed(env_id) do
    Repo.after_commit(fn ->
      invalidate(env_id)
      Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:crash_alert_rules, env_id})
    end)
  end
end
