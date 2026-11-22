defmodule Ket.Feedback.Clusters do
  @moduledoc """
  Feedback clusters (06 §3.4, Ops `feedback_clusters.*`): rows of `feedback_clusters` and the vector math the AI
  triage of `Ket.AI.FeedbackTriage` runs on them.

    * Online assignment (`assign/5`): the env's open centroids are loaded once per batch and held in memory; an
      embedded feedback row joins the most similar cluster when the cosine similarity is at least the env's
      `cluster_threshold` (default 0.82), else it starts a new cluster titled from its triage summary. Centroids are
      running means. The clusters and the rows' `cluster_id` are written in one transaction.
    * Recluster (`recluster/3`, nightly): centroids are recomputed from the members' stored embeddings, clusters
      whose centroids are at least 0.9 similar merge into the larger one (status `merged`, `merged_into_id`), sizes
      are recounted.
    * Titles: a cluster needs a (re)generated title when it is new or its size moved more than 20 % since the last
      title (`needs_title?/1`), unless a member edited the title (`title_edited`).

  Issue links are set by a member (`link_issue/3`); nothing links automatically.
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.Error
  alias Ket.Feedback.{Cluster, Entry}
  alias Ket.Repo

  @merge_similarity 0.9
  @retitle 0.2
  @max_title 200
  @max_summary 2_000
  @max_candidates 1_000

  @doc "A page of `env_id`'s clusters, newest first; `status` (open, closed, merged; default open and closed)."
  @spec list(String.t(), map()) :: {:ok, {[Cluster.t()], String.t() | nil}} | {:error, Error.t()}
  def list(env_id, filters) do
    q = from(c in Cluster, where: c.env_id == ^env_id)

    q =
      case filters[:status] do
        nil -> where(q, [c], c.status != "merged")
        s -> where(q, [c], c.status == ^s)
      end

    Repo.Page.query(q, [desc: :id], filters[:limit], filters[:after])
  end

  @doc "One cluster of `env_id`, or not_found."
  @spec get(String.t(), String.t()) :: {:ok, Cluster.t()} | {:error, Error.t()}
  def get(env_id, id) do
    with {:ok, _} <- Ket.ID.decode(id, "fcl"),
         %Cluster{} = c <- Repo.get_by(Cluster, id: id, env_id: env_id) do
      {:ok, c}
    else
      _ -> {:error, Error.new(:not_found, "no such feedback cluster")}
    end
  end

  @doc "The JSON view of a cluster (never the centroid)."
  @spec render(Cluster.t()) :: map()
  def render(%Cluster{} = c),
    do: %{
      id: c.id,
      env_id: c.env_id,
      title: c.title,
      summary: c.summary,
      size: c.size,
      status: c.status,
      title_edited: c.title_edited,
      issue_id: c.issue_id,
      merged_into_id: c.merged_into_id,
      inserted_at: c.inserted_at,
      updated_at: c.updated_at
    }

  @doc """
  Edits `title` (then kept: `title_edited`), `summary` or `status` (open, closed) of a cluster.
  `{:ok, {old, new}}`.
  """
  @spec update(String.t(), String.t(), map()) ::
          {:ok, {Cluster.t(), Cluster.t()}} | {:error, Error.t()}
  def update(env_id, id, patch) do
    with {:ok, c} <- get(env_id, id),
         {:ok, changes} <- changes(patch),
         {:ok, new} <- c |> Ecto.Changeset.change(stamp(changes)) |> Repo.update(),
         do: {:ok, {c, new}}
  end

  defp changes(patch) do
    Enum.reduce_while(patch, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      case change(k, v) do
        {:ok, kv} -> {:cont, {:ok, Map.merge(acc, kv)}}
        e -> {:halt, e}
      end
    end)
  end

  defp change(:title, v) when is_binary(v) and byte_size(v) in 1..@max_title,
    do: {:ok, %{title: v, title_edited: true}}

  defp change(:summary, nil), do: {:ok, %{summary: nil}}

  defp change(:summary, v) when is_binary(v) and byte_size(v) <= @max_summary,
    do: {:ok, %{summary: v}}

  defp change(:status, v) when v in ~w(open closed), do: {:ok, %{status: v}}

  defp change(k, _v),
    do: {:error, Error.new(:invalid_input, "invalid #{k}", %{reason: to_string(k)})}

  @doc "Links a cluster to an issue (`iss_` id) or, with nil, unlinks it. `{:ok, {old, new}}`."
  @spec link_issue(String.t(), String.t(), String.t() | nil) ::
          {:ok, {Cluster.t(), Cluster.t()}} | {:error, Error.t()}
  def link_issue(env_id, id, issue_id) do
    with {:ok, c} <- get(env_id, id),
         :ok <- issue(issue_id),
         {:ok, new} <-
           c |> Ecto.Changeset.change(stamp(%{issue_id: issue_id})) |> Repo.update(),
         do: {:ok, {c, new}}
  end

  defp issue(nil), do: :ok

  defp issue(v) do
    case Ket.ID.decode(v, "iss") do
      {:ok, _} -> :ok
      _ -> {:error, Error.new(:invalid_input, "issue_id is an iss_ id", %{reason: "issue_id"})}
    end
  end

  defp stamp(changes), do: Map.put(changes, :updated_at, DateTime.utc_now())

  # -- vector math

  @doc "The cosine similarity of two vectors of the same length (0.0 when either is zero or they differ in length)."
  @spec cosine([number()], [number()]) :: float()
  def cosine(a, b) when length(a) == length(b) and a != [] do
    {dot, na, nb} =
      Enum.zip_reduce(a, b, {0.0, 0.0, 0.0}, fn x, y, {d, p, q} ->
        {d + x * y, p + x * x, q + y * y}
      end)

    if na == 0 or nb == 0, do: 0.0, else: dot / :math.sqrt(na * nb)
  end

  def cosine(_a, _b), do: 0.0

  @doc "The element-wise mean of vectors of the same length (`[]` for none)."
  @spec mean([[number()]]) :: [float()]
  def mean([]), do: []

  def mean([first | _] = vs) do
    n = length(vs)
    zero = List.duplicate(0.0, length(first))

    vs
    |> Enum.reduce(zero, fn v, acc -> Enum.zip_with(acc, v, &(&1 + &2)) end)
    |> Enum.map(&(&1 / n))
  end

  # the centroid of `n` members after adding `v`
  defp running([], _n, v), do: Enum.map(v, &(&1 / 1))
  defp running(c, n, v), do: Enum.zip_with(c, v, &((&1 * n + &2) / (n + 1)))

  defp weighted(c1, n1, c2, n2) when n1 + n2 > 0,
    do: Enum.zip_with(c1, c2, &((&1 * n1 + &2 * n2) / (n1 + n2)))

  defp weighted(c1, _n1, _c2, _n2), do: c1

  @doc "Whether a cluster needs a generated title: new, or its size moved over 20 %, and not edited by a member."
  @spec needs_title?(Cluster.t()) :: boolean()
  def needs_title?(%Cluster{title_edited: true}), do: false
  def needs_title?(%Cluster{titled_size: 0}), do: true

  def needs_title?(%Cluster{size: s, titled_size: t}),
    do: abs(s - t) / t > @retitle

  # -- online assignment

  @doc """
  Assigns `items` (`[{entry, vector, seed_title}]`, the entries of `env_id`) to clusters of embedding `model`
  under `threshold`, in one transaction; returns the touched clusters.
  """
  @spec assign(
          String.t(),
          String.t(),
          [{Entry.t(), [float()], String.t()}],
          number(),
          DateTime.t()
        ) ::
          {:ok, [Cluster.t()]} | {:error, term()}
  def assign(env_id, model, items, threshold, now \\ DateTime.utc_now()) do
    # shortcut: only the most recently updated open clusters are candidates, bounding memory and the cosine scan
    # when untrusted feedback spawns many singletons; a vector index would lift this.
    open =
      Repo.all(
        from(c in Cluster,
          where: c.env_id == ^env_id and c.status == "open" and c.embedding_model == ^model,
          order_by: [desc: c.updated_at],
          limit: @max_candidates,
          select:
            struct(c, [
              :id,
              :env_id,
              :size,
              :titled_size,
              :title_edited,
              :centroid,
              :embedding_model,
              :status
            ])
        )
      )

    sizes = Map.new(open, &{&1.id, &1.size})

    {clusters, members, touched} =
      Enum.reduce(items, {open, [], MapSet.new()}, fn {e, v, seed}, {cs, ms, t} ->
        {cs, id} = place(cs, v, seed, env_id, model, threshold, now)
        {cs, [{e.id, id} | ms], MapSet.put(t, id)}
      end)

    changed = Enum.filter(clusters, &(&1.id in touched))

    Repo.transact(fn ->
      Enum.each(changed, &save(&1, now, sizes))

      for {fid, cid} <- members,
          do: Repo.update_all(from(e in Entry, where: e.id == ^fid), set: [cluster_id: cid])

      {:ok, changed}
    end)
  end

  defp place(clusters, v, seed, env_id, model, threshold, now) do
    best =
      clusters
      |> Enum.map(&{&1, cosine(&1.centroid, v)})
      |> Enum.max_by(&elem(&1, 1), fn -> nil end)

    case best do
      {c, sim} when sim >= threshold ->
        joined = %{c | centroid: running(c.centroid, c.size, v), size: c.size + 1}
        {Enum.map(clusters, &if(&1.id == c.id, do: joined, else: &1)), c.id}

      _ ->
        c = %Cluster{
          id: Ket.ID.generate("fcl"),
          env_id: env_id,
          title: title(seed),
          size: 1,
          centroid: Enum.map(v, &(&1 / 1)),
          embedding_model: model,
          inserted_at: now,
          updated_at: now
        }

        {[c | clusters], c.id}
    end
  end

  defp title(seed) when is_binary(seed) and seed != "", do: String.slice(seed, 0, 80)
  defp title(_), do: "Untitled cluster"

  # a cluster built in memory is inserted; a loaded one is updated
  defp save(%Cluster{__meta__: %{state: :built}} = c, _now), do: Repo.insert!(c)

  defp save(c, now),
    do:
      Repo.update_all(from(x in Cluster, where: x.id == ^c.id),
        set: [centroid: c.centroid, size: c.size, updated_at: now]
      )

  # online assignment adds its own joins to the stored size, so an overlapping run does not lose increments
  defp save(%Cluster{__meta__: %{state: :built}} = c, now, _sizes), do: save(c, now)

  defp save(c, now, sizes),
    do:
      Repo.update_all(from(x in Cluster, where: x.id == ^c.id),
        set: [centroid: c.centroid, updated_at: now],
        inc: [size: c.size - Map.get(sizes, c.id, c.size)]
      )

  @doc """
  Recounts clusters `ids` after members were deleted (erasure): sizes become the live member count and a generated
  title is redone at the next recluster; a cluster left without members is closed and its text cleared.
  """
  @spec recount([String.t()]) :: :ok
  def recount(ids) do
    now = DateTime.utc_now()

    for id <- Enum.uniq(ids), id != nil do
      n =
        Repo.aggregate(
          from(e in Entry, where: e.cluster_id == ^id and is_nil(e.deleted_at)),
          :count
        )

      Repo.update_all(from(c in Cluster, where: c.id == ^id), set: recount_set(n, now))
    end

    :ok
  end

  defp recount_set(0, now),
    do: [
      size: 0,
      titled_size: 0,
      title: "Untitled cluster",
      summary: nil,
      title_edited: false,
      status: "closed",
      updated_at: now
    ]

  defp recount_set(n, now), do: [size: n, titled_size: 0, updated_at: now]

  @doc "Stores a generated title and summary (skipped when a member edited the title meanwhile)."
  @spec set_title(String.t(), String.t(), String.t() | nil) :: :ok
  def set_title(id, title, summary) do
    Repo.update_all(
      from(c in Cluster, where: c.id == ^id and c.title_edited == false),
      set: [
        title: title |> String.replace(<<0>>, "") |> String.slice(0, @max_title),
        summary: summary && summary |> String.replace(<<0>>, "") |> String.slice(0, @max_summary),
        titled_size: current_size(id),
        updated_at: DateTime.utc_now()
      ]
    )

    :ok
  end

  defp current_size(id), do: Repo.one(from(c in Cluster, where: c.id == ^id, select: c.size)) || 0

  @doc "The triage summaries (or message starts) of up to `n` members of a cluster, newest first."
  @spec samples(String.t(), pos_integer()) :: [String.t()]
  def samples(cluster_id, n) do
    Repo.all(
      from(e in Entry,
        where: e.cluster_id == ^cluster_id and is_nil(e.deleted_at),
        order_by: [desc: e.id],
        limit: ^n,
        select: {e.ai_summary, e.message}
      )
    )
    |> Enum.map(fn {s, m} -> s || String.slice(m || "", 0, 200) end)
  end

  # -- recluster

  @doc """
  Recomputes the open clusters of `env_id` (embedding `model`) from the members' stored embeddings: centroids,
  merges at similarity ≥ 0.9 (into the larger cluster), sizes. `centroid` maps a cluster's member ids to the mean of
  their embeddings (`{:ok, vector | nil}`; an error or nil keeps the old centroid), or is a `%{fbk_id => vector}`
  map. Returns the open clusters that need a title afterwards.
  """
  @spec recluster(
          String.t(),
          String.t(),
          %{String.t() => [float()]} | ([String.t()] -> {:ok, [float()] | nil} | {:error, term()})
        ) :: {:ok, [Cluster.t()]}
  def recluster(env_id, model, %{} = vectors),
    do:
      recluster(env_id, model, fn ids ->
        {:ok, for(id <- ids, v = vectors[id], v != nil, do: v) |> mean() |> nil_if_empty()}
      end)

  def recluster(env_id, model, centroid) when is_function(centroid, 1) do
    now = DateTime.utc_now()

    clusters =
      Repo.all(
        from(c in Cluster,
          where: c.env_id == ^env_id and c.status == "open" and c.embedding_model == ^model
        )
      )

    members = members(env_id)
    fresh = Enum.map(clusters, &refresh(&1, Map.get(members, &1.id, []), centroid))
    {kept, merges} = merge(Enum.sort_by(fresh, & &1.size, :desc))

    {:ok, _} =
      Repo.transact(fn ->
        Enum.each(merges, &merge_into(&1, now))
        Enum.each(kept, &save(&1, now))
        {:ok, :done}
      end)

    {:ok, Enum.filter(kept, &(&1.size > 0 and needs_title?(&1)))}
  end

  # cluster id => member feedback ids
  defp members(env_id),
    do:
      Repo.all(
        from(e in Entry,
          where: e.env_id == ^env_id and not is_nil(e.cluster_id) and is_nil(e.deleted_at),
          select: {e.cluster_id, e.id}
        )
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

  defp refresh(c, ids, centroid) do
    v =
      case ids != [] && centroid.(ids) do
        {:ok, [_ | _] = v} -> v
        _ -> c.centroid
      end

    %{c | centroid: v, size: length(ids)}
  end

  defp nil_if_empty([]), do: nil
  defp nil_if_empty(v), do: v

  defp merge_into({from_id, into_id}, now) do
    Repo.update_all(from(e in Entry, where: e.cluster_id == ^from_id), set: [cluster_id: into_id])

    Repo.update_all(from(c in Cluster, where: c.id == ^from_id),
      set: [status: "merged", merged_into_id: into_id, size: 0, updated_at: now]
    )
  end

  # greedy, largest first: a cluster merges into the first kept one at similarity ≥ 0.9
  defp merge(sorted) do
    {kept, merges} =
      Enum.reduce(sorted, {[], []}, fn c, {kept, merges} ->
        case Enum.find(kept, &(cosine(&1.centroid, c.centroid) >= @merge_similarity)) do
          nil ->
            {kept ++ [c], merges}

          into ->
            grown = %{
              into
              | centroid: weighted(into.centroid, into.size, c.centroid, c.size),
                size: into.size + c.size
            }

            {Enum.map(kept, &if(&1.id == into.id, do: grown, else: &1)),
             [{c.id, into.id} | merges]}
        end
      end)

    {kept, Enum.reverse(merges)}
  end
end
