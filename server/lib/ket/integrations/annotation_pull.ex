defmodule Ket.Integrations.AnnotationPull do
  @moduledoc """
  The pull half of the two-way Grafana annotation sync (22 §21, `Ket.Integrations.Annotations`): Grafana has no
  annotation webhooks, so a `grafana` install with `annotation_source` whose `annotations` setting is `pull` or `both`
  is polled every `poll_interval_s` (`Ket.Integrations.start_due_pulls/1`) over the last `annotation_window_days`.

  `pull/4` reads Ket's synced rows **before** Grafana, so a push that lands in between can never look like an edit,
  then for each annotation:

    * known (by its Grafana id): a three-way merge by field against `seen`, the content both sides agreed on last.
      A field changed only in Grafana is taken; changed on both sides, the later edit wins (`updated` against the
      row's `updated_at`), and a winning edit of Ket is pushed.
    * tagged `ket:id:` but unknown here: the copy of another install or Ket, never imported (no echo).
    * else new: a row of kind and source `grafana` in the install's project, for its env when it is an env install.

  A synced row missing from the answer is asked for by id before anything is dropped: a changed tag filter, dashboard
  or window is not a deletion. Grafana answers 404 → `Ket.Integrations.Annotations.gone/2`. But a token that lost its
  read access may get the same 404: when several are gone and nothing else of their dashboard (or of the organization)
  can be read, the run fails and says so, unless a member started it (`confirmed`).
  """
  alias Ket.Annotations
  alias Ket.Annotations.Annotation
  alias Ket.Integrations.Annotations, as: Sync
  alias Ket.Integrations.Kinds.Grafana

  # Grafana has no paging: a full answer is split into two windows
  @page 1000
  @min_window_ms 60_000
  # shortcut: at most 50 missing rows are asked for by id per run, picked at random; the next runs take the rest
  @max_checks 50

  @zero %{read: 0, created: 0, updated: 0, deleted: 0, hidden: 0, skipped: 0}

  @doc """
  Pulls `from`..`to` into `inst`'s project. `{:ok, stats}`; a push-only install reads nothing. Options: `page` (items a
  request), `confirmed` (take every 404 for a deletion).
  """
  @spec pull(map(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def pull(inst, from, to, opts \\ []) do
    cond do
      not Sync.pulls?(inst.config) or "annotation_source" not in (inst.provides || []) ->
        {:ok, @zero}

      is_nil(inst.project_id) ->
        {:error,
         "an organization integration cannot pull annotations: it has no project to put them in. " <>
           "Add the Grafana integration in the project's or environment's settings"}

      true ->
        rows = Annotations.synced(inst.project_id, inst.id, from, to)
        tags = inst.config["annotation_tags"] || []
        # Ket's own come back too, for their edits
        ask = if tags == [], do: [], else: ["ket" | tags]

        with {:ok, items} <- read(inst, ms(from), ms(to), ask, opts[:page] || @page),
             do: merge_all(inst, rows, items, tags, opts[:confirmed] == true)
    end
  end

  defp read(inst, from, to, tags, page) do
    case Grafana.list_annotations(inst, from, to, tags, page) do
      {:ok, items} when length(items) >= page and to - from > @min_window_ms ->
        mid = div(from + to, 2)

        with {:ok, a} <- read(inst, from, mid, tags, page),
             {:ok, b} <- read(inst, mid, to, tags, page),
             do: {:ok, Enum.uniq_by(a ++ b, & &1["id"])}

      other ->
        other
    end
  end

  defp merge_all(inst, rows, items, tags, confirmed?) do
    known = for a <- rows, id = a.grafana[inst.id]["grafana_id"], into: %{}, do: {id, a}
    stats = %{@zero | read: length(items)}

    stats =
      Enum.reduce(items, stats, fn item, acc ->
        count(acc, one(inst, known[item["id"]], item, tags))
      end)

    ids = MapSet.new(items, & &1["id"])

    checked =
      known
      |> Enum.reject(fn {id, a} -> id in ids or not tracked?(a, inst) end)
      |> Enum.take_random(@max_checks)
      |> Enum.map(fn {id, a} -> {a, Grafana.get_annotation(inst, id)} end)

    {gone, left} = Enum.split_with(checked, &match?({_, :gone}, &1))

    if confirmed? or length(gone) < 2 or readable?(inst, items, left) do
      {:ok, missing_all(inst, checked, stats, tags)}
    else
      missing_all(inst, left, stats, tags)
      {:error, lost(length(gone))}
    end
  end

  defp missing_all(inst, checked, stats, tags),
    do:
      Enum.reduce(checked, stats, fn {a, answer}, acc ->
        count(acc, missing(inst, a, answer, tags))
      end)

  # the token still reads something where the missing ones were
  defp readable?(inst, items, left) do
    Enum.any?(left, &match?({_, {:ok, _}}, &1)) or
      Enum.any?(items, &(dash(inst.config) != nil or dash_of(&1) in [nil, ""]))
  end

  defp lost(n) do
    "#{n} synced annotations are missing in Grafana and no other can be read there, so Ket did not delete or hide " <>
      "them: the token may have lost its read access. Give its service account annotations:read on the dashboard " <>
      "(or on the organization's annotations). If they were deleted in Grafana, run Sync now to apply it in Ket"
  end

  defp count(stats, what) when is_map_key(stats, what), do: Map.update!(stats, what, &(&1 + 1))
  defp count(stats, _same), do: stats

  # rows pushed to (or read from) the dashboard the install is set to now, and not already found deleted
  defp tracked?(a, inst) do
    st = a.grafana[inst.id]
    st["deleted"] != true and not Sync.claimed?(st) and st["dash"] == dash(inst.config)
  end

  defp dash(config),
    do: if(config["dashboard_uid"] in [nil, ""], do: nil, else: config["dashboard_uid"])

  defp one(inst, nil, item, tags) do
    case ket_id(item) do
      nil -> stranger(inst, item, tags)
      id -> moved(inst, Annotations.fetch(id), item)
    end
  end

  defp one(inst, a, item, _tags), do: merge(inst, a, item)

  defp ket_id(item) do
    Enum.find_value(item["tags"] || [], fn
      "ket:id:" <> id -> id
      _ -> nil
    end)
  end

  defp stranger(inst, item, tags) do
    ref = "#{inst.id}:#{item["id"]}"

    cond do
      tags != [] and not Enum.any?(item["tags"] || [], &(&1 in tags)) -> :skipped
      a = Annotations.imported(inst.project_id, ref) -> moved(inst, a, item)
      true -> create(inst, ref, item)
    end
  end

  # a row that Ket has outside the window: its state was read after Grafana's answer, so ask Grafana again
  defp moved(inst, a, item) do
    with %{grafana: %{} = states} <- a,
         %{"grafana_id" => gid} <- states[inst.id],
         true <- gid == item["id"],
         {:ok, now} <- Grafana.get_annotation(inst, gid) do
      merge(inst, a, now)
    else
      _ -> :skipped
    end
  end

  defp create(inst, ref, item) do
    seen = Sync.seen(item)
    state = Sync.state(inst, item["id"], seen, dash_of(item), item["panelId"])

    attrs =
      Map.merge(Sync.times(seen["at"]), %{
        env_id: inst.env_id,
        text: seen["text"],
        tags: Enum.take(seen["tags"], Annotation.max_tags()),
        source_ref: ref,
        created_by: author(item)
      })

    case Annotations.import_row(inst.project_id, inst.id, attrs, state) do
      {:ok, _} -> :created
      _ -> :skipped
    end
  end

  defp dash_of(item), do: item["dashboardUID"]
  defp author(%{"login" => l}) when is_binary(l) and l != "", do: String.slice(l, 0, 200)
  defp author(_item), do: nil

  defp merge(inst, a, item) do
    st = a.grafana[inst.id]
    remote = Sync.seen(item)
    base = st["seen"] || %{}
    theirs = for {k, v} <- remote, base[k] != v, do: k

    if theirs == [] or Sync.claimed?(st) do
      :same
    else
      take = theirs -- kept(inst, a, item, base)
      if theirs -- take != [], do: Sync.queue(inst.id, a, %{})
      if take == [], do: :same, else: apply_edit(inst, a, st, remote, take)
    end
  end

  # the fields Ket changed since `base` too, when its edit is the later one
  defp kept(inst, a, item, base) do
    if ms(a.updated_at) > (item["updated"] || 0),
      do: for({k, v} <- Sync.content(a, inst), base[k] != v, do: k),
      else: []
  end

  defp apply_edit(inst, a, st, remote, take) do
    done =
      Annotations.sync(a.id, inst.id, fn row, now ->
        if now == st,
          do:
            {:ok, Map.put(st, "seen", Map.merge(st["seen"] || %{}, Map.take(remote, take))),
             Sync.attrs(row, inst, remote, take)},
          else: {:error, :moved_on}
      end)

    if match?({:ok, _}, done), do: :updated, else: :skipped
  end

  defp missing(inst, a, answer, tags) do
    case answer do
      :gone ->
        Sync.gone(a, inst.id)

      {:ok, item} ->
        # an imported row mirrors what the filter selects
        if a.source == "grafana" and tags != [] and
             not Enum.any?(item["tags"] || [], &(&1 in tags)),
           do: Sync.gone(a, inst.id),
           else: merge(inst, a, item)

      _ ->
        :skipped
    end
  end

  defp ms(%DateTime{} = t), do: DateTime.to_unix(t, :millisecond)
end
