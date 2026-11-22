defmodule Ket.Git.Mirror do
  @moduledoc """
  The import step of a linked-remote sync (03 §21.6): the remote commit's subtree at `path_prefix` becomes the root
  tree of a new Ket commit on the local branch (parent = the local head; author from the remote commit; committer
  Ket; message `sync <url>@<sha12>: <subject>` with the trailer `Ket-Remote-Sha: <sha>`). Only the objects of that
  subtree are stored (fsck subset of `Ket.Git.Object.check/2` on its trees); the rest of the fetched pack is dropped.
  """
  alias Ket.Git.{Object, Store}

  @doc """
  Imports remote commit `remote_sha` from fetched `objects` (`%{sha => Pack.object()}`) into project `project_id`.
  `opts`: `prefix`, `parent` (local head or nil), `url`. `{:ok, commit_sha}`, `:unchanged` when the subtree is
  the parent's tree, or `{:error, message}`.
  """
  @spec import(String.t(), map(), Object.sha(), map()) ::
          {:ok, Object.sha()} | :unchanged | {:error, String.t()}
  def import(project_id, objects, remote_sha, opts) do
    short = binary_part(Object.hex(remote_sha), 0, 12)

    with {:ok, c} <- commit(objects, remote_sha, short),
         {:ok, tree} <- subtree(objects, c.tree, opts.prefix, short),
         {:ok, objs} <- closure(objects, [tree], [], MapSet.new()),
         :ok <- store(project_id, objs) do
      if opts.parent && parent_tree(project_id, opts.parent) == tree,
        do: :unchanged,
        else: write(project_id, c, tree, remote_sha, short, opts)
    end
  end

  defp commit(objects, sha, short) do
    with %{type: :commit, body: body} <- Map.get(objects, sha),
         {:ok, c} <- Object.parse_commit(body) do
      {:ok, c}
    else
      _ -> {:error, "the remote did not send commit #{short}"}
    end
  end

  defp subtree(objects, root, prefix, short) do
    prefix
    |> String.split("/", trim: true)
    |> Enum.reduce_while({:ok, root}, fn seg, {:ok, tree} ->
      case child_dir(objects, tree, seg) do
        nil -> {:halt, {:error, "#{prefix} is not a directory in #{short}"}}
        sha -> {:cont, {:ok, sha}}
      end
    end)
  end

  defp child_dir(objects, tree, name) do
    with %{type: :tree, body: body} <- Map.get(objects, tree),
         {:ok, entries} <- Object.parse_tree(body),
         {"40000", _, sha} <- Enum.find(entries, fn {_, n, _} -> n == name end) do
      sha
    else
      _ -> nil
    end
  end

  defp closure(_objects, [], acc, _seen), do: {:ok, acc}

  defp closure(objects, [sha | rest], acc, seen) do
    cond do
      MapSet.member?(seen, sha) ->
        closure(objects, rest, acc, seen)

      o = Map.get(objects, sha) ->
        with :ok <- check(o),
             {:ok, links} <- links(o) do
          closure(
            objects,
            Enum.map(links, &elem(&1, 1)) ++ rest,
            [o | acc],
            MapSet.put(seen, sha)
          )
        end

      true ->
        {:error, "the remote's pack misses object #{Object.hex(sha)}"}
    end
  end

  defp check(%{type: :tree, body: body, sha: sha}) do
    case Object.check(:tree, body) do
      :ok -> :ok
      {:error, reason} -> {:error, "tree #{Object.hex(sha)}: #{reason}"}
    end
  end

  defp check(_), do: :ok

  defp links(%{type: :tree, body: body}), do: Object.links(:tree, body)
  defp links(_), do: {:ok, []}

  defp store(project_id, objs) do
    case Store.put(project_id, objs) do
      :ok -> :ok
      {:error, _} -> {:error, "object storage failed"}
    end
  end

  defp parent_tree(project_id, parent) do
    with {:ok, :commit, body} <- Store.body(project_id, parent),
         {:ok, c} <- Object.parse_commit(body) do
      c.tree
    else
      _ -> nil
    end
  end

  defp write(project_id, c, tree, remote_sha, short, opts) do
    subject = c.message |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 200)

    body =
      Object.encode_commit(%{
        tree: tree,
        parents: List.wrap(opts.parent),
        author: c.author,
        committer: Object.ident("Ket", "ket@ket.invalid", System.os_time(:second)),
        message:
          "sync #{opts.url}@#{short}: #{subject}\n\nKet-Remote-Sha: #{Object.hex(remote_sha)}\n"
      })

    case Store.write(project_id, [{:commit, body}]) do
      {:ok, [sha]} -> {:ok, sha}
      {:error, _} -> {:error, "object storage failed"}
    end
  end
end
