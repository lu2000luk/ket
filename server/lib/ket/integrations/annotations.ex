defmodule Ket.Integrations.Annotations do
  @moduledoc """
  Chart annotations (`Ket.Annotations`) kept in step with Grafana (12 §7.4, 22 §21): the push half. The pull half is
  `Ket.Integrations.AnnotationPull`. The install setting `annotations` is the direction: `push` (default), `pull` or
  `both`.

  Every change of an annotation (`[:ket, :annotations, :changed]`, `handle_change/4`) queues one
  `Ket.Integrations.Jobs.Annotate` job per `annotation_sink` install that shows it or already has it. The job
  (`push/1`) is level-triggered: it reads the row as it is now and makes Grafana match, so retries, duplicates and
  out-of-order jobs are harmless.

    * **Rows of Ket** (project-wide, of a kind in `annotation_kinds`): created with the tags `ket`,
      `ket:<env slug>`, `ket:<kind>`, `ket:id:<ann_id>`, the row's and the install's extra `tags`; later changes
      `PATCH` only the fields that changed; hidden, deleted or no longer selected rows are deleted in Grafana.
      Before a create, Grafana is searched for the `ket:id:` tag, so a retry after a lost answer never duplicates.
    * **Rows of Grafana** (`source` `grafana`, pulled): an edit made in Ket goes back to its Grafana id when the
      direction is `both`. Hiding or deleting one in Ket leaves Grafana's alone: its owner is Grafana.
    * A row Grafana no longer has: Ket's own is hidden (`hidden_by` `grafana`, state `deleted`), Grafana's is
      deleted. Unhiding creates it in Grafana again.

  A push that keeps failing waits for the next hour instead of being dropped, and so does one for a disabled install
  that has the row: the waiting job is what knows the Grafana id of a deleted row. Every run also queues the rows
  that no longer match Grafana (`sync/3`).

  State per install (`annotations.grafana`): `grafana_id`, `seen` (the content both sides agreed on last: `text`,
  `at` `[ms, ms | nil]`, `tags`; the base of the three-way merge), `dash` (the dashboard uid), `url` (where it shows
  in Grafana), `deleted`, `claim` (one job at a time per row and install).

  `annotate/3` posts a one-off annotation without a row: incidents outside an environment (organization and instance
  alert rules), which have no project chart to be on.
  """
  require Logger

  alias Ket.Annotations
  alias Ket.Annotations.Annotation
  alias Ket.Integrations
  alias Ket.Integrations.{AnnotationPull, Integration, Kinds}
  alias Ket.Integrations.Jobs.Annotate
  alias Ket.Integrations.Kinds.Grafana
  alias Ket.{Repo, Tenancy}

  @handler "ket-integrations-annotations"
  @kinds Annotation.kinds() -- ["grafana"]
  @default_kinds @kinds -- ["ai_routing"]
  @max_text 2000
  # Grafana refuses more (its `annotation_tags` limit, 500 bytes by default)
  @max_tag_bytes 500
  @claim_ms 60_000

  @doc "The annotation kinds an install may push."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "The kinds pushed when the install names none: all but `ai_routing`, which is off by default (22 §19)."
  @spec default_kinds() :: [String.t()]
  def default_kinds, do: @default_kinds

  @doc "True when an install's (merged) `config` pushes annotations of `kind`."
  @spec wants?(map(), String.t()) :: boolean()
  def wants?(config, kind), do: pushes?(config) and kind in (list(config) || @default_kinds)

  defp list(%{"annotation_kinds" => [_ | _] = l}), do: l
  defp list(_config), do: nil

  @doc "Whether the direction in `config` includes the push."
  def pushes?(config), do: config["annotations"] in [nil, "push", "both"]

  @doc "Whether the direction in `config` includes the pull."
  def pulls?(config), do: config["annotations"] in ["pull", "both"]

  @doc false
  # a child spec entry: attaches the handler once per node, then exits
  def attach do
    :telemetry.detach(@handler)

    :telemetry.attach(@handler, [:ket, :annotations, :changed], &__MODULE__.handle_change/4, nil)

    :ignore
  end

  @doc false
  def handle_change(_event, _measurements, %{annotation: a} = meta, _config) do
    on_change(meta.op, a, meta[:by])
  rescue
    # a raising handler would be detached by :telemetry: log and keep listening
    e -> Logger.warning("annotation sync failed: #{Exception.message(e)}")
  end

  @doc """
  Queues the pushes of a changed (`:upserted`) or `:deleted` annotation: to every install that shows it and every
  install that has it, but not to `by`, the install the change came from.
  """
  @spec on_change(:upserted | :deleted, Annotation.t(), String.t() | nil) :: :ok
  def on_change(:deleted, a, by) do
    for {int, %{"grafana_id" => gid} = st} <- a.grafana || %{},
        int != by and a.source != "grafana" and st["deleted"] != true,
        do: queue(int, a, %{"delete" => gid})

    :ok
  end

  def on_change(:upserted, a, by) do
    (sinks(a) ++ Map.keys(a.grafana || %{}))
    |> Enum.uniq()
    |> Enum.reject(&(&1 == by))
    |> Enum.each(&queue(&1, a, %{}))
  end

  @doc "Queues the push of row `a` to install `int`."
  @spec queue(String.t(), Annotation.t(), map()) :: :ok
  def queue(int, a, extra) do
    {:ok, _} = int |> args(a) |> Map.merge(extra) |> Annotate.row()
    :ok
  end

  defp args(int, a), do: %{"int" => int, "ann" => a.id, "env" => a.env_id}

  # the installs `a` shows in. A row for every env reaches the env installs too, whatever their name shadows
  defp sinks(%{source: "grafana"}), do: []

  defp sinks(a) do
    case Tenancy.get_project(a.project_id) do
      nil ->
        []

      p ->
        target = %{org_id: p.org_id, project_id: p.id, env_id: a.env_id}

        for %{row: i, overridden_by: by} <- Integrations.list(target),
            is_nil(by) or (is_nil(a.env_id) and i.project_id != nil),
            i.enabled and sink?(i.provides),
            do: i.id
    end
  end

  defp sink?(provides), do: "annotation_sink" in (provides || [])

  # --- the job -----------------------------------------------------------------------------------------------------

  @doc """
  One queued job: a row's push (`ann`, or the deletion of its Grafana id `delete`) or a one-off `annotation`. A deleted
  install drops it, a disabled one too unless Grafana has the row. `{:snooze, s}` while another job of the same row
  and install runs, and for a disabled install.
  """
  @spec push(map()) :: :ok | {:snooze, pos_integer()} | {:error, String.t()}
  def push(%{"int" => id} = args) do
    with %Integration{deleted_at: nil} = i <- Repo.get(Integration, id),
         {:ok, inst} <- Integrations.resolved(i, args["env"]) do
      run(args, inst)
    else
      {:error, _disabled} -> if in_grafana?(args), do: {:snooze, Annotate.wait_s()}, else: :ok
      _ -> :ok
    end
  end

  defp in_grafana?(%{"delete" => _}), do: true

  defp in_grafana?(%{"ann" => id, "int" => int}) do
    a = Annotations.fetch(id)
    a != nil and there?((a.grafana || %{})[int])
  end

  defp in_grafana?(_one_off), do: false

  defp there?(st), do: st["grafana_id"] != nil and st["deleted"] != true

  defp run(%{"annotation" => ann, "kind" => kind}, inst) do
    if wants?(inst.config, kind) and sink?(inst.provides),
      do: result(Integrations.guarded(inst, fn -> one_off(inst, ann) end)),
      else: :ok
  end

  defp run(%{"delete" => gid}, inst),
    do: result(Integrations.guarded(inst, fn -> Grafana.delete_annotation(inst, gid) end))

  defp run(%{"ann" => id}, inst) do
    a = Annotations.fetch(id)

    if a && (is_map_key(a.grafana || %{}, inst.id) or wanted?(a, inst)),
      do: claimed(Annotations.sync(id, inst.id, &claim/2), inst),
      else: :ok
  end

  defp claimed({:ok, a}, inst), do: pushed(a, inst)
  defp claimed({:error, :busy}, _inst), do: {:snooze, 5}
  defp claimed({:error, _gone}, _inst), do: :ok

  defp result({:error, msg}), do: {:error, to_string(msg)}
  defp result(_ok), do: :ok

  defp one_off(inst, ann) do
    {:ok, mod} = Kinds.fetch(inst.kind)
    mod.annotate(inst, ann, [])
  end

  defp claim(_a, st) do
    if claimed?(st),
      do: {:error, :busy},
      else: {:ok, Map.put(st || %{}, "claim", System.system_time(:millisecond)), %{}}
  end

  @doc "Whether a push of the row with sync state `st` runs now; an older claim is of a job that died."
  @spec claimed?(map() | nil) :: boolean()
  def claimed?(st),
    do: is_integer(st["claim"]) and System.system_time(:millisecond) - st["claim"] < @claim_ms

  # the HTTP calls run outside the row's lock, between the claim and the store of what they did
  defp pushed(a, inst) do
    st = Map.delete(a.grafana[inst.id], "claim")

    case Integrations.guarded(inst, fn -> act(a, st, inst) end) do
      {:ok, new, attrs} ->
        store(a, new, attrs, inst)

      :gone ->
        gone(a, inst.id)
        :ok

      {:error, msg} ->
        Annotations.sync(a.id, inst.id, fn _a, _st -> {:ok, some(st), %{}} end)
        {:error, to_string(msg)}
    end
  end

  defp store(a, new, attrs, inst) do
    case Annotations.sync(a.id, inst.id, fn _a, _st -> {:ok, some(new), attrs} end) do
      {:ok, _} ->
        :ok

      # deleted in Ket while the create was on its way: nobody else knows this Grafana id
      {:error, :gone} when a.source != "grafana" and is_map_key(new, "grafana_id") ->
        result(
          Integrations.guarded(inst, fn -> Grafana.delete_annotation(inst, new["grafana_id"]) end)
        )

      {:error, _} ->
        :ok
    end
  end

  defp some(st) when st == %{}, do: nil
  defp some(st), do: st

  # what Grafana needs so that it matches the row
  defp act(%{source: "grafana"} = a, st, inst) do
    if st["grafana_id"] && a.hidden_at == nil && pushes?(inst.config),
      do: patch(a, st, inst),
      else: {:ok, st, %{}}
  end

  defp act(a, st, inst) do
    case {wanted?(a, inst), there?(st)} do
      {true, true} -> patch(a, st, inst)
      {true, false} -> create(a, inst)
      {false, true} -> remove(st, inst)
      {false, false} -> {:ok, st, %{}}
    end
  end

  defp wanted?(a, inst) do
    a.scope == "project" and a.hidden_at == nil and sink?(inst.provides) and
      wants?(inst.config, a.kind) and in_env?(a, inst)
  end

  # `inst.env_id` is the row's env for an org or project install (`resolved/2`)
  defp in_env?(%{env_id: env}, inst), do: env == nil or inst.env_id in [nil, env]

  defp create(a, inst) do
    want = content(a, inst)

    with {:ok, nil} <- Grafana.find_annotation(inst, "ket:id:" <> a.id),
         {:ok, gid} <- Grafana.create_annotation(inst, want) do
      {:ok, state(inst, gid, want, inst.config["dashboard_uid"], nil), %{}}
    else
      {:ok, %{"id" => gid} = found} ->
        patch(a, state(inst, gid, seen(found), found["dashboardUID"], found["panelId"]), inst)

      error ->
        error
    end
  end

  defp patch(a, st, inst) do
    want = content(a, inst)

    case Map.reject(want, fn {k, v} -> st["seen"][k] == v end) do
      same when same == %{} ->
        {:ok, st, %{}}

      changed ->
        with :ok <- Grafana.patch_annotation(inst, st["grafana_id"], changed),
             do: {:ok, Map.put(st, "seen", want), %{}}
    end
  end

  defp remove(st, inst) do
    case Grafana.delete_annotation(inst, st["grafana_id"]) do
      :ok -> {:ok, %{}, %{}}
      error -> error
    end
  end

  @doc """
  Grafana no longer has install `int`'s copy of row `a`: a row of Ket is hidden and marked, a row of Grafana is
  deleted. `:hidden`, `:deleted` or `:none`.
  """
  @spec gone(Annotation.t(), String.t()) :: :hidden | :deleted | :none
  def gone(%{source: "grafana"} = a, int) do
    case Annotations.delete(a, int) do
      {:ok, _} -> :deleted
      _ -> :none
    end
  end

  def gone(a, int) do
    done =
      Annotations.sync(a.id, int, fn row, st ->
        hide =
          if row.hidden_at, do: %{}, else: %{hidden_at: DateTime.utc_now(), hidden_by: "grafana"}

        {:ok, st |> Kernel.||(%{}) |> Map.delete("claim") |> Map.put("deleted", true), hide}
      end)

    if match?({:ok, _}, done), do: :hidden, else: :none
  end

  # --- content -----------------------------------------------------------------------------------------------------

  @doc "The sync state of Grafana annotation `gid` with the agreed content `seen`."
  @spec state(map(), integer(), map(), String.t() | nil, integer() | nil) :: map()
  def state(inst, gid, seen, dash, panel) do
    dash = if dash in [nil, ""], do: nil, else: dash

    %{
      "grafana_id" => gid,
      "seen" => seen,
      "dash" => dash,
      "url" => Grafana.annotation_url(inst, seen["at"], dash, panel)
    }
  end

  @doc "Row `a` as Grafana gets it from `inst`: `text`, `at` (`[start ms, end ms | nil]`) and `tags`."
  @spec content(Annotation.t(), map()) :: map()
  # tags are sorted here and in `seen/1`, so their order is never an edit
  def content(a, inst) do
    start = ms(a.starts_at)
    stop = a.ends_at && not a.open && ms(a.ends_at)

    %{
      "text" => a.text,
      "at" => [start, if(stop && stop > start, do: stop)],
      "tags" => Enum.sort(tags(a, inst))
    }
  end

  defp tags(%{source: "grafana"} = a, _inst), do: a.tags

  defp tags(a, inst) do
    # `env`: put there by `catch_up/3`, one read for all its rows
    env = a.env_id && Map.get_lazy(inst, :env, fn -> Tenancy.get_environment(a.env_id) end)

    own =
      ["ket"] ++
        if(env, do: ["ket:" <> env.slug], else: []) ++ ["ket:" <> a.kind, "ket:id:" <> a.id]

    fit(own, Enum.uniq((inst.config["tags"] || []) ++ a.tags) -- own)
  end

  # `own` and as many of the others as Grafana takes, in order
  defp fit(own, others) do
    {tags, _} =
      Enum.reduce(others, {own, size(own)}, fn t, {acc, n} ->
        n = n + byte_size(t) + 3
        if n <= @max_tag_bytes, do: {acc ++ [t], n}, else: {acc, n}
      end)

    tags
  end

  defp size(tags), do: Enum.sum_by(tags, &(byte_size(&1) + 3))

  @doc "A Grafana annotation (its API's shape) as `content/2` has it: text and tags cut to what a row takes."
  @spec seen(map()) :: map()
  def seen(item) do
    start = item["time"] || 0
    stop = item["timeEnd"]

    text =
      item["text"] |> to_string() |> String.trim() |> String.slice(0, Annotation.max_text())

    %{
      "text" => if(text == "", do: "(no text)", else: text),
      "at" => [start, if(is_integer(stop) and stop > start, do: stop)],
      "tags" =>
        Enum.sort(for(t <- item["tags"] || [], is_binary(t), t = Annotation.tag(t), do: t))
    }
  end

  @doc """
  The row attributes of the `seen/1` fields `fields` of an annotation edited in Grafana. A row of Ket keeps only the
  member's tags (not `ket…` and the install's extra ones); the times of an open range are Ket's.
  """
  @spec attrs(Annotation.t(), map(), map(), [String.t()]) :: map()
  def attrs(a, inst, remote, fields) do
    Enum.reduce(fields, %{}, fn
      "text", acc ->
        Map.put(acc, :text, remote["text"])

      "at", acc ->
        if a.open, do: acc, else: Map.merge(acc, times(remote["at"]))

      "tags", acc ->
        Map.put(acc, :tags, Enum.take(own_tags(a, inst, remote["tags"]), Annotation.max_tags()))
    end)
  end

  @doc "`starts_at` and `ends_at` of an `at` pair."
  @spec times([integer() | nil]) :: map()
  def times([start, stop]), do: %{starts_at: at(start), ends_at: stop && at(stop)}

  defp own_tags(%{source: "grafana"}, _inst, tags), do: tags

  defp own_tags(a, inst, tags) do
    extra = (inst.config["tags"] || []) -- a.tags
    Enum.reject(tags, &(&1 == "ket" or String.starts_with?(&1, "ket:") or &1 in extra))
  end

  defp at(ms), do: DateTime.from_unix!(ms * 1000, :microsecond)
  defp ms(%DateTime{} = dt), do: DateTime.to_unix(dt, :millisecond)

  # --- one-off annotations -----------------------------------------------------------------------------------------

  @doc """
  Queues the one-off annotation `ann` (`text`, optional `tags`, `at` and `until` DateTimes) of `kind` for every
  install visible from `scope` (`org_id`, `project_id`, `env_id`) that provides `annotation_sink` and wants the
  kind. Always `:ok`.
  """
  @spec annotate(map(), String.t(), map()) :: :ok
  def annotate(%{org_id: org} = scope, kind, ann) when is_binary(org) and kind in @kinds do
    payload = %{
      "time" => ms(ann[:at] || DateTime.utc_now()),
      "time_end" => ann[:until] && ms(ann[:until]),
      "text" => String.slice(to_string(ann[:text]), 0, @max_text),
      "tags" => Enum.uniq(["ket", "ket:" <> kind | ann[:tags] || []])
    }

    for %{row: i, overridden_by: nil} <- Integrations.list(scope),
        i.enabled and sink?(i.provides) and wants?(i.config, kind),
        do:
          Oban.insert!(
            Annotate.new(%{
              "int" => i.id,
              "env" => scope[:env_id],
              "kind" => kind,
              "annotation" => payload
            })
          )

    :ok
  rescue
    e ->
      Logger.warning("annotations failed: #{Exception.message(e)}")
      :ok
  end

  def annotate(_scope, _kind, _ann), do: :ok

  # --- runs --------------------------------------------------------------------------------------------------------

  @doc """
  One `sync` or `backfill` run of a `grafana` install (`Ket.Integrations.Kind.sync/3`): pulls the window when the
  direction says so, and queues the pushes Grafana is missing (rows from before the install, or changed, hidden or
  shown while it was off or failing), also when the pull failed. A run a member starts (not the live poll, `params`
  `pull`) also retries every waiting push now and confirms deletions the poll held back
  (`Ket.Integrations.AnnotationPull`). `{:ok, stats, cursor}`.
  """
  @spec sync(map(), map(), keyword()) :: {:ok, map(), map()} | {:error, String.t()}
  def sync(inst, %{kind: kind, params: params, cursor: cursor}, _opts) do
    now = DateTime.utc_now()
    {from, to} = window(kind, params, inst.config, now)

    asked? = params["pull"] != true
    pulled = AnnotationPull.pull(inst, from, to, confirmed: asked?)
    if asked?, do: Annotate.hurry(inst.id)
    queued = catch_up(inst, from, to)

    with {:ok, stats} <- pulled do
      {:ok, Map.put(stats, :queued, queued),
       Map.put(cursor || %{}, "pulled_at", DateTime.to_unix(now, :millisecond))}
    end
  end

  defp window(:backfill, %{"from" => from} = p, _config, now) when is_binary(from) do
    {:ok, from, _} = DateTime.from_iso8601(from)

    {from,
     if(p["to"], do: elem(DateTime.from_iso8601(p["to"]), 1), else: DateTime.add(now, 1, :day))}
  end

  defp window(_kind, _params, config, now),
    do:
      {DateTime.add(now, -(config["annotation_window_days"] || 7), :day),
       DateTime.add(now, 1, :day)}

  # shortcut: at most 1000 rows Grafana never had a run, the newest; run it again for more
  defp catch_up(inst, from, to) do
    if pushes?(inst.config) and sink?(inst.provides) do
      row = Repo.get!(Integration, inst.id)

      row
      |> projects()
      |> Enum.flat_map(
        &(Annotations.synced(&1, inst.id, from, to) ++
            Annotations.unsynced(&1, inst.id, from, to, 1000))
      )
      |> Enum.filter(&(row.env_id == nil or &1.env_id in [nil, row.env_id]))
      |> Enum.group_by(& &1.env_id)
      |> Enum.flat_map(fn {env, list} -> stale(list, row, env) end)
      |> Enum.map(&Annotate.catch_up(args(inst.id, &1)))
      |> length()
    else
      0
    end
  end

  # the rows of `env` that Grafana does not have as they are, with the env's own settings (as `push/1` has them)
  defp stale(list, row, env) do
    case Integrations.resolved(row, env) do
      {:ok, inst} ->
        inst = Map.put(inst, :env, env && Tenancy.get_environment(env))
        Enum.filter(list, &stale?(&1, (&1.grafana || %{})[inst.id] || %{}, inst))

      _disabled ->
        []
    end
  end

  # when `act/3` would write
  defp stale?(%{source: "grafana"} = a, st, inst) do
    # a row takes fewer tags than Grafana: the ones it could not take are no edit
    seen = Map.update(st["seen"] || %{}, "tags", [], &Enum.take(&1, Annotation.max_tags()))
    there?(st) and a.hidden_at == nil and pushes?(inst.config) and content(a, inst) != seen
  end

  defp stale?(a, st, inst) do
    if wanted?(a, inst),
      do: not there?(st) or content(a, inst) != st["seen"],
      else: there?(st)
  end

  defp projects(%{project_id: nil, org_id: org}),
    do: org |> Tenancy.list_projects() |> Enum.map(& &1.id)

  defp projects(%{project_id: p}), do: [p]
end
