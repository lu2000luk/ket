defmodule Ket.Git.Walk do
  @moduledoc """
  Reachability over a repository's objects, batched per BFS level. `load` is `fn [sha] -> %{sha => {type, body}}`
  (missing objects are simply absent), e.g. `&Ket.Git.Store.bodies(project_id, &1)`.

  Used for fetch (`plan/5`: what to send, shallow boundaries), push (fast-forward checks) and GC (`closure/3`).
  """
  alias Ket.Git.Object

  @type load :: ([Object.sha()] -> %{Object.sha() => {Object.type(), binary()}})

  @doc """
  Every object reachable from `roots`, roots included. Opts: `stop` (a set never entered: objects the other side has),
  `shallow` (commits whose parents are not followed). Blobs are never loaded.
  """
  @spec closure(load(), [Object.sha()], keyword()) :: MapSet.t()
  def closure(load, roots, opts \\ []) do
    stop = Keyword.get(opts, :stop, MapSet.new())
    shallow = Keyword.get(opts, :shallow, MapSet.new())
    frontier = for sha <- Enum.uniq(roots), not MapSet.member?(stop, sha), do: {:any, sha}
    walk(load, frontier, MapSet.new(), stop, shallow)
  end

  defp walk(_load, [], seen, _stop, _shallow), do: seen

  defp walk(load, frontier, seen, stop, shallow) do
    fresh =
      Enum.uniq_by(Enum.reject(frontier, fn {_, s} -> MapSet.member?(seen, s) end), &elem(&1, 1))

    seen = Enum.reduce(fresh, seen, fn {_, s}, acc -> MapSet.put(acc, s) end)
    loaded = load.(for {t, s} <- fresh, t != :blob, do: s)

    next =
      for {t, sha} <- fresh,
          t != :blob,
          {type, body} <- List.wrap(Map.get(loaded, sha)),
          {:ok, links} <- [Object.links(type, body)],
          link <- follow(type, sha, links, shallow),
          not MapSet.member?(stop, elem(link, 1)),
          not MapSet.member?(seen, elem(link, 1)),
          do: link

    walk(load, next, seen, stop, shallow)
  end

  defp follow(:commit, sha, links, shallow) do
    if MapSet.member?(shallow, sha), do: Enum.filter(links, &(elem(&1, 0) == :tree)), else: links
  end

  defp follow(_type, _sha, links, _shallow), do: links

  @doc """
  The fetch negotiation result (gitprotocol-v2 `fetch`): objects to send for `wants`, given the client's `common`
  haves and its current `client_shallow` commits. `deepen` is nil, `{:depth, n}`, `{:relative, n}` or `{:since, unix}`.
  Returns `%{send: MapSet, shallow: [sha], unshallow: [sha]}`.

  Like git's revision walk, commits are walked newest first from the wants (interesting) and the common haves
  (uninteresting, a mark their parents inherit) until no interesting commit is left, so the cost follows what is
  sent, not the history behind the haves. The trees of the uninteresting parents of sent commits (the edges) are
  what the client is known to have; a tree shared only with an older commit may be sent again (harmless).
  """
  @spec plan(
          load(),
          [Object.sha()],
          [Object.sha()],
          [Object.sha()],
          nil | {:depth | :relative, pos_integer()} | {:since, integer()}
        ) ::
          %{send: MapSet.t(), shallow: [Object.sha()], unshallow: [Object.sha()]}
  def plan(load, wants, common, client_shallow, deepen) do
    client_shallow = MapSet.new(client_shallow)
    {new_shallow, unshallow} = boundary(load, wants, client_shallow, deepen)
    stop_parents = MapSet.union(MapSet.difference(client_shallow, unshallow), new_shallow)

    # an unshallowed commit is on the client: its parents are the new roots
    unshallow_parents =
      for {_, {:commit, body}} <- load.(MapSet.to_list(unshallow)),
          {:ok, c} <- [Object.parse_commit(body)],
          p <- c.parents,
          do: p

    {tags, commits, others} = split(load, wants ++ unshallow_parents, {[], [], []}, 0)

    {sent, edges} =
      commit_walk(load, commits, common, %{client_shallow: client_shallow, stop: stop_parents})

    have = closure(load, edges)
    roots = Enum.map(sent, fn {_, c} -> c.tree end) ++ others

    send =
      load
      |> closure(roots, stop: have)
      |> MapSet.union(MapSet.new(Map.keys(sent) ++ tags))

    %{
      send: send,
      shallow: new_shallow |> MapSet.difference(client_shallow) |> MapSet.to_list(),
      unshallow: MapSet.to_list(unshallow)
    }
  end

  # wants by type: tag objects (sent as they are, their targets split in turn), commits, other objects
  defp split(_load, [], acc, _depth), do: acc
  defp split(_load, _shas, acc, 10), do: acc

  defp split(load, shas, acc, depth) do
    {targets, acc} =
      Enum.reduce(load.(Enum.uniq(shas)), {[], acc}, fn
        {s, {:tag, body}}, {ts, {tags, commits, others}} ->
          ts =
            case Object.parse_tag(body) do
              {:ok, t} -> [t.object | ts]
              _ -> ts
            end

          {ts, {[s | tags], commits, others}}

        {s, {:commit, _}}, {ts, {tags, commits, others}} ->
          {ts, {tags, [s | commits], others}}

        {s, _}, {ts, {tags, commits, others}} ->
          {ts, {tags, commits, [s | others]}}
      end)

    split(load, targets, acc, depth + 1)
  end

  # the commits to send (`%{sha => commit}`) and the trees of the edges; `w` holds the queue (unprocessed shas),
  # `marks` (sha => uninteresting?), `info` (sha => commit | :none) and the processed set
  defp commit_walk(load, wants, common, opts) do
    marks = Map.merge(Map.new(wants, &{&1, false}), Map.new(common, &{&1, true}))

    w = %{
      queue: MapSet.new(Map.keys(marks)),
      marks: marks,
      info: %{},
      done: MapSet.new(),
      sent: %{}
    }

    commit_walk(load, w, opts)
  end

  defp commit_walk(load, w, opts) do
    info =
      case Enum.reject(w.queue, &Map.has_key?(w.info, &1)) do
        [] -> w.info
        missing -> Map.merge(w.info, parse_commits(load, missing))
      end

    w = %{w | info: info, queue: MapSet.filter(w.queue, &(info[&1] != :none))}

    if Enum.all?(w.queue, &w.marks[&1]) do
      edges =
        for {_, c} <- w.sent,
            p <- c.parents,
            w.marks[p] == true,
            %{tree: tree} <- [w.info[p]],
            uniq: true,
            do: tree

      {w.sent, edges}
    else
      sha = Enum.max_by(w.queue, &w.info[&1].time)
      w = %{w | queue: MapSet.delete(w.queue, sha), done: MapSet.put(w.done, sha)}
      commit_walk(load, step(w, sha, w.info[sha], opts), opts)
    end
  end

  # an uninteresting commit passes its mark to its parents (not past a client-shallow commit: the client lacks them)
  defp step(w, sha, c, opts) do
    cond do
      w.marks[sha] and MapSet.member?(opts.client_shallow, sha) ->
        w

      w.marks[sha] ->
        mark(w, Enum.reject(c.parents, &MapSet.member?(w.done, &1)), true)

      MapSet.member?(opts.stop, sha) ->
        %{w | sent: Map.put(w.sent, sha, c)}

      true ->
        w = %{w | sent: Map.put(w.sent, sha, c)}
        mark(w, Enum.reject(c.parents, &Map.has_key?(w.marks, &1)), false)
    end
  end

  defp mark(w, shas, uninteresting?) do
    marks = Enum.reduce(shas, w.marks, &Map.put(&2, &1, uninteresting?))
    %{w | marks: marks, queue: Enum.into(shas, w.queue)}
  end

  defp parse_commits(load, shas) do
    loaded = load.(shas)

    Map.new(shas, fn s ->
      with {:commit, body} <- Map.get(loaded, s),
           {:ok, c} <- Object.parse_commit(body),
           do: {s, c},
           else: (_ -> {s, :none})
    end)
  end

  # the new shallow boundary and the client-shallow commits it lifts
  defp boundary(_load, _wants, _client_shallow, nil), do: {MapSet.new(), MapSet.new()}

  # deepen-relative: `n` more generations below the client's shallow commits (which count as level 1)
  defp boundary(load, _wants, client_shallow, {:relative, n}) do
    {visited, shallow} =
      depth_walk(
        load,
        MapSet.to_list(client_shallow),
        1,
        {:depth, n + 1},
        MapSet.new(),
        MapSet.new()
      )

    {shallow, client_shallow |> MapSet.intersection(visited) |> MapSet.difference(shallow)}
  end

  defp boundary(load, wants, client_shallow, deepen) do
    {visited, shallow} =
      depth_walk(load, peel(load, wants), 1, deepen, MapSet.new(), MapSet.new())

    unshallow =
      client_shallow |> MapSet.intersection(visited) |> MapSet.difference(shallow)

    {shallow, unshallow}
  end

  # tag wants count as the commit they point at
  defp peel(load, shas, depth \\ 0)
  defp peel(_load, shas, 10), do: shas

  defp peel(load, shas, depth) do
    loaded = load.(shas)

    {commits, tags} =
      Enum.split_with(shas, fn s -> match?({:commit, _}, Map.get(loaded, s)) end)

    targets =
      for s <- tags,
          {:tag, body} <- [Map.get(loaded, s)],
          {:ok, t} <- [Object.parse_tag(body)],
          do: t.object

    if targets == [], do: commits, else: commits ++ peel(load, targets, depth + 1)
  end

  defp depth_walk(_load, [], _d, _deepen, visited, shallow), do: {visited, shallow}

  defp depth_walk(load, level, d, deepen, visited, shallow) do
    level = level |> Enum.uniq() |> Enum.reject(&MapSet.member?(visited, &1))
    visited = Enum.into(level, visited)

    commits =
      for {s, {:commit, b}} <- load.(level), {:ok, c} <- [Object.parse_commit(b)], do: {s, c}

    cut? = cut(load, commits, d, deepen)

    {next, shallow} =
      Enum.reduce(commits, {[], shallow}, fn {s, c}, {next, sh} ->
        if cut?.(c), do: {next, MapSet.put(sh, s)}, else: {c.parents ++ next, sh}
      end)

    depth_walk(load, next, d + 1, deepen, visited, shallow)
  end

  # whether a commit of this level becomes a shallow boundary (its parents are not sent)
  defp cut(_load, _commits, d, {:depth, n}), do: &(d >= n and &1.parents != [])

  defp cut(load, commits, _d, {:since, ts}) do
    times = load.(Enum.flat_map(commits, fn {_, c} -> c.parents end))
    &Enum.any?(&1.parents, fn p -> commit_time(Map.get(times, p)) < ts end)
  end

  defp commit_time({:commit, body}) do
    case Object.parse_commit(body) do
      {:ok, c} -> c.time
      _ -> 0
    end
  end

  defp commit_time(_), do: 0

  @doc "Whether commit `old` is an ancestor of (or equal to) `new`, looking at most `limit` commits back."
  @spec ancestor?(load(), Object.sha(), Object.sha(), pos_integer()) :: boolean()
  def ancestor?(load, old, new, limit \\ 100_000),
    do: ancestor(load, old, [new], MapSet.new(), limit)

  defp ancestor(_load, _old, [], _seen, _left), do: false
  defp ancestor(_load, _old, _level, _seen, left) when left <= 0, do: false

  defp ancestor(load, old, level, seen, left) do
    if old in level do
      true
    else
      level = level |> Enum.uniq() |> Enum.reject(&MapSet.member?(seen, &1))
      seen = Enum.into(level, seen)

      parents =
        for {_, {:commit, b}} <- load.(level),
            {:ok, c} <- [Object.parse_commit(b)],
            p <- c.parents,
            do: p

      ancestor(load, old, parents, seen, left - length(level))
    end
  end

  @doc "The commits reachable from `start` (start included), parents only, stopping after about `limit` of them."
  @spec commits(load(), Object.sha(), pos_integer()) :: MapSet.t()
  def commits(load, start, limit), do: commits(load, [start], MapSet.new(), limit)

  defp commits(_load, [], seen, _left), do: seen
  defp commits(_load, _level, seen, left) when left <= 0, do: seen

  defp commits(load, level, seen, left) do
    level = level |> Enum.uniq() |> Enum.reject(&MapSet.member?(seen, &1))

    found =
      for {s, {:commit, b}} <- load.(level), {:ok, c} <- [Object.parse_commit(b)], do: {s, c}

    seen = Enum.into(found, seen, &elem(&1, 0))
    commits(load, Enum.flat_map(found, fn {_, c} -> c.parents end), seen, left - length(found))
  end

  @doc "First-parent history from `start`: up to `limit` `{sha, commit}` pairs, newest first."
  @spec history(load(), Object.sha(), pos_integer()) :: [{Object.sha(), map()}]
  def history(load, start, limit), do: history(load, start, limit, [])

  defp history(_load, nil, _left, acc), do: Enum.reverse(acc)
  defp history(_load, _sha, 0, acc), do: Enum.reverse(acc)

  defp history(load, sha, left, acc) do
    case load.([sha]) do
      %{^sha => {:commit, body}} ->
        {:ok, c} = Object.parse_commit(body)
        history(load, List.first(c.parents), left - 1, [{sha, c} | acc])

      _ ->
        Enum.reverse(acc)
    end
  end
end
