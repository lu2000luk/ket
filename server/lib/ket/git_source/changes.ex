defmodule Ket.GitSource.Changes do
  @moduledoc """
  What a Ket commit changes, for the forge (14 §7.3): the files two trees differ in (the forge commit APIs) and, for a
  source with a path prefix, the commit that puts Ket's tree at that prefix of the forge's.
  """
  alias Ket.Git.{Object, Store}

  @type change :: %{
          path: String.t(),
          mode: String.t(),
          sha: Object.sha() | nil,
          old: Object.sha() | nil
        }

  @doc """
  The files that differ between trees `old` and `new` (either may be nil) of the project, below `prefix`: `sha` nil
  is a deletion, `old` nil a new file. A file that became a directory (or back) is a deletion and new files.
  """
  @spec files(String.t(), Object.sha() | nil, Object.sha() | nil, String.t()) :: [change()]
  def files(_pid, same, same, _prefix), do: []

  def files(pid, old, new, prefix) do
    a = entries(pid, old)
    b = entries(pid, new)

    (Map.keys(a) ++ Map.keys(b))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(&entry(pid, a[&1], b[&1], join(prefix, &1)))
  end

  defp entry(_pid, same, same, _path), do: []

  defp entry(pid, a, b, path) do
    case {dir(a), dir(b)} do
      {nil, nil} ->
        [%{path: path, mode: mode(b) || mode(a), sha: sha(b), old: sha(a)}]

      {old, new} ->
        # a file on either side of a directory goes first, so its path is free
        List.wrap(if a && !old, do: %{path: path, mode: mode(a), sha: nil, old: sha(a)}) ++
          files(pid, old, new, path) ++
          List.wrap(if b && !new, do: %{path: path, mode: mode(b), sha: sha(b), old: nil})
    end
  end

  defp dir({"40000", sha}), do: sha
  defp dir(_), do: nil
  defp mode({m, _}), do: m
  defp mode(nil), do: nil
  defp sha({_, s}), do: s
  defp sha(nil), do: nil

  defp entries(_pid, nil), do: %{}

  defp entries(pid, tree) do
    {:ok, :tree, body} = Store.body(pid, tree)
    parse(body)
  end

  defp parse(body) do
    {:ok, items} = Object.parse_tree(body)
    Map.new(items, fn {m, n, s} -> {n, {m, s}} end)
  end

  defp join("", name), do: name
  defp join(prefix, name), do: prefix <> "/" <> name

  @doc """
  The root tree of forge tree `root` with `tree` at `prefix`, from the fetched `objects`: `{sha, [{:tree, body}]}`
  (the new trees on the way down).
  """
  @spec graft(map(), Object.sha() | nil, String.t(), Object.sha()) ::
          {Object.sha(), [{:tree, binary()}]}
  def graft(objects, root, prefix, tree),
    do: put(objects, root, String.split(prefix, "/", trim: true), tree)

  defp put(_objects, _at, [], tree), do: {tree, []}

  defp put(objects, at, [seg | rest], tree) do
    entries =
      case at && Map.get(objects, at) do
        %{type: :tree, body: body} -> parse(body)
        _ -> %{}
      end

    {child, trees} = put(objects, dir(entries[seg]), rest, tree)
    all = Map.put(entries, seg, {"40000", child})
    body = Object.encode_tree(for {n, {m, s}} <- all, do: {m, n, s})
    {Object.sha(:tree, body), [{:tree, body} | trees]}
  end

  @doc "The commit `sha` parsed, or nil."
  @spec commit(String.t(), Object.sha() | nil) :: map() | nil
  def commit(_pid, nil), do: nil

  def commit(pid, sha) do
    with {:ok, :commit, body} <- Store.body(pid, sha),
         {:ok, c} <- Object.parse_commit(body),
         do: c,
         else: (_ -> nil)
  end

  @doc "The tree of commit `sha`, or nil."
  @spec tree(String.t(), Object.sha() | nil) :: Object.sha() | nil
  def tree(pid, sha), do: with(%{tree: t} <- commit(pid, sha), do: t)
end
