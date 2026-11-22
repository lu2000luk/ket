defmodule Ket.Git.Object do
  @moduledoc """
  Git objects (SHA-1 only, 03 §21.5): ids, parsing and encoding of commits, trees and tags, the links a reachability
  walk follows, and `check/2`, the fsck subset every pushed object passes before it is stored.

  Types are atoms `:commit | :tree | :blob | :tag` (pack codes 1–4). Ids are 20-byte binaries; `hex/1` and
  `from_hex/1` convert.
  """

  @type type :: :commit | :tree | :blob | :tag
  @type sha :: <<_::160>>

  @codes %{commit: 1, tree: 2, blob: 3, tag: 4}
  @types Map.new(@codes, fn {k, v} -> {v, k} end)
  @zero <<0::160>>

  @doc "The all-zero id git uses for a missing ref side."
  def zero, do: @zero

  def code(type), do: Map.fetch!(@codes, type)
  def type(code), do: Map.fetch(@types, code)

  @doc "The object id of `body` as `type`."
  @spec sha(type(), iodata()) :: sha()
  # SHA-1 object ids are the git object format, not a security primitive
  # sobelow_skip ["Crypto.WeakHash"]
  def sha(type, body) do
    :crypto.hash(:sha, [
      Atom.to_string(type),
      " ",
      Integer.to_string(IO.iodata_length(body)),
      0,
      body
    ])
  end

  @spec hex(sha()) :: String.t()
  def hex(sha), do: Base.encode16(sha, case: :lower)

  @doc "A 40-character hex id (either case) as 20 bytes."
  @spec from_hex(term()) :: {:ok, sha()} | :error
  def from_hex(hex) when is_binary(hex) and byte_size(hex) == 40,
    do: Base.decode16(hex, case: :mixed)

  def from_hex(_), do: :error

  # -- commits ------------------------------------------------------------------------------------------------------

  @doc """
  Parses a commit: `%{tree, parents, author, committer, time, message, headers}` (`time` = committer unix seconds,
  `headers` the other header lines, e.g. `gpgsig`, kept verbatim).
  """
  @spec parse_commit(binary()) :: {:ok, map()} | {:error, String.t()}
  def parse_commit(body) do
    {head, message} = split_message(body)

    with {:ok, fields} <- headers(head),
         {:ok, tree} <- one_sha(fields, "tree"),
         {:ok, parents} <- shas(fields, "parent"),
         [author] <- values(fields, "author"),
         [committer] <- values(fields, "committer") do
      {:ok,
       %{
         tree: tree,
         parents: parents,
         author: author,
         committer: committer,
         time: ident_time(committer),
         message: message,
         headers: Enum.reject(fields, fn {k, _} -> k in ~w(tree parent author committer) end)
       }}
    else
      {:error, _} = e -> e
      _ -> {:error, "commit needs exactly one author and one committer"}
    end
  end

  @doc "Encodes a commit from `%{tree, parents, author, committer, message}` (idents as `Name <email> time tz`)."
  @spec encode_commit(map()) :: binary()
  def encode_commit(c) do
    IO.iodata_to_binary([
      "tree ",
      hex(c.tree),
      "\n",
      for(p <- c.parents, do: ["parent ", hex(p), "\n"]),
      "author ",
      c.author,
      "\ncommitter ",
      c.committer,
      "\n\n",
      c.message
    ])
  end

  @doc "A git identity line value: `Name <email> <unix seconds> +0000`."
  @spec ident(String.t(), String.t(), integer()) :: String.t()
  def ident(name, email, unix), do: "#{clean(name)} <#{clean(email)}> #{unix} +0000"

  defp clean(s), do: String.replace(s, ["<", ">", "\n", "\0"], "")

  @doc "The unix seconds of an identity value (0 when unparsable)."
  def ident_time(ident) do
    case Regex.run(~r/> (-?\d+) [+-]\d{4}\z/, ident) do
      [_, t] -> String.to_integer(t)
      _ -> 0
    end
  end

  # -- trees --------------------------------------------------------------------------------------------------------

  @doc "Tree entries `[{mode, name, sha}]` in stored order (`mode` the octal string, e.g. `100644`, `40000`)."
  @spec parse_tree(binary()) :: {:ok, [{String.t(), binary(), sha()}]} | {:error, String.t()}
  def parse_tree(body), do: tree_entries(body, [])

  defp tree_entries(<<>>, acc), do: {:ok, Enum.reverse(acc)}

  defp tree_entries(bin, acc) do
    with [mode, rest] <- :binary.split(bin, " "),
         [name, <<sha::binary-20, rest::binary>>] <- :binary.split(rest, <<0>>),
         true <- mode =~ ~r/\A[0-7]{5,6}\z/ do
      tree_entries(rest, [{mode, name, sha} | acc])
    else
      _ -> {:error, "malformed tree entry"}
    end
  end

  @doc "Encodes tree entries (any order) in git's order: by name, a subtree compared as `name/`."
  @spec encode_tree([{String.t(), binary(), sha()}]) :: binary()
  def encode_tree(entries) do
    entries
    |> Enum.sort_by(&sort_key/1)
    |> Enum.map(fn {mode, name, sha} -> [mode, " ", name, 0, sha] end)
    |> IO.iodata_to_binary()
  end

  defp sort_key({"40000", name, _}), do: name <> "/"
  defp sort_key({_, name, _}), do: name

  @doc "The object type a tree entry mode points at (`:commit` for a submodule gitlink)."
  def mode_type("40000"), do: :tree
  def mode_type("160000"), do: :commit
  def mode_type(_), do: :blob

  # -- tags ---------------------------------------------------------------------------------------------------------

  @doc "Parses an annotated tag: `%{object, type, tag, tagger, message}`."
  @spec parse_tag(binary()) :: {:ok, map()} | {:error, String.t()}
  def parse_tag(body) do
    {head, message} = split_message(body)

    with {:ok, fields} <- headers(head),
         {:ok, object} <- one_sha(fields, "object"),
         [type] <- values(fields, "type"),
         {:ok, type} <- tag_type(type),
         [tag] <- values(fields, "tag") do
      {:ok,
       %{
         object: object,
         type: type,
         tag: tag,
         tagger: List.first(values(fields, "tagger")),
         message: message
       }}
    else
      {:error, _} = e -> e
      _ -> {:error, "tag needs one object, type and tag line"}
    end
  end

  defp tag_type(t) when t in ~w(commit tree blob tag), do: {:ok, String.to_existing_atom(t)}
  defp tag_type(_), do: {:error, "bad tag type"}

  # -- links and checks ---------------------------------------------------------------------------------------------

  @doc """
  The objects `body` refers to, as `[{expected_type, sha}]`: a commit's tree and parents, a tree's entries (gitlinks
  left out: submodule commits live elsewhere), a tag's object. `{:error, _}` for an unparsable body.
  """
  @spec links(type(), binary()) :: {:ok, [{type(), sha()}]} | {:error, String.t()}
  def links(:blob, _), do: {:ok, []}

  def links(:commit, body) do
    with {:ok, c} <- parse_commit(body),
         do: {:ok, [{:tree, c.tree} | Enum.map(c.parents, &{:commit, &1})]}
  end

  def links(:tree, body) do
    with {:ok, entries} <- parse_tree(body),
         do: {:ok, for({mode, _, sha} <- entries, mode != "160000", do: {mode_type(mode), sha})}
  end

  def links(:tag, body) do
    with {:ok, t} <- parse_tag(body), do: {:ok, [{t.type, t.object}]}
  end

  # 100664 is the legacy group-writable file mode: git's fsck only notes it (badFilemode is INFO)
  @modes ~w(100644 100755 100664 120000 40000 160000)

  @doc """
  The fsck subset (03 §21.5): commits and tags parse; tree entries have a known mode, a name without `/` or NUL that
  is not `.`, `..` or `.git` (any case), and are sorted without duplicates. Blobs always pass.
  """
  @spec check(type(), binary()) :: :ok | {:error, String.t()}
  def check(:blob, _), do: :ok
  def check(:commit, body), do: ok(parse_commit(body))
  def check(:tag, body), do: ok(parse_tag(body))

  def check(:tree, body) do
    with {:ok, entries} <- parse_tree(body),
         :ok <- each_entry(entries) do
      keys = Enum.map(entries, &sort_key/1)
      names = Enum.map(entries, &elem(&1, 1))

      # a file `a` and a directory `a` sort apart (`a` < `a/`) but are still a duplicate name
      if keys == Enum.sort(keys) and keys == Enum.dedup(keys) and
           length(names) == length(Enum.uniq(names)),
         do: :ok,
         else: {:error, "tree entries are not sorted or repeat a name"}
    end
  end

  defp each_entry(entries) do
    Enum.find_value(entries, :ok, fn {mode, name, _} ->
      cond do
        mode not in @modes -> {:error, "tree entry with bad mode #{mode}"}
        name in ["", ".", ".."] -> {:error, "tree entry with a reserved name"}
        String.downcase(name) == ".git" -> {:error, "tree entry named .git"}
        String.contains?(name, ["/", <<0>>]) -> {:error, "tree entry name with a slash"}
        true -> nil
      end
    end)
  end

  defp ok({:ok, _}), do: :ok
  defp ok(error), do: error

  # -- header parsing -----------------------------------------------------------------------------------------------

  defp split_message(body) do
    case :binary.split(body, "\n\n") do
      [head, message] -> {head, message}
      [head] -> {String.trim_trailing(head, "\n"), ""}
    end
  end

  # header lines `key value`; a line starting with a space continues the previous value (gpgsig, mergetag)
  defp headers(""), do: {:ok, []}

  defp headers(head) do
    head
    |> String.split("\n")
    |> Enum.reduce_while({:ok, []}, fn
      " " <> cont, {:ok, [{k, v} | acc]} ->
        {:cont, {:ok, [{k, v <> "\n" <> cont} | acc]}}

      line, {:ok, acc} ->
        case :binary.split(line, " ") do
          [k, v] when k != "" -> {:cont, {:ok, [{k, v} | acc]}}
          _ -> {:halt, {:error, "malformed header line"}}
        end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp values(fields, key), do: for({^key, v} <- fields, do: v)

  defp one_sha(fields, key) do
    case values(fields, key) do
      [hex] -> sha_value(hex, key)
      _ -> {:error, "needs exactly one #{key} line"}
    end
  end

  defp shas(fields, key) do
    fields
    |> values(key)
    |> Enum.reduce_while({:ok, []}, fn hex, {:ok, acc} ->
      case sha_value(hex, key) do
        {:ok, sha} -> {:cont, {:ok, [sha | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  # git writes lowercase hex; anything else is a malformed object
  defp sha_value(hex, key) do
    if hex =~ ~r/\A[0-9a-f]{40}\z/,
      do: from_hex(hex),
      else: {:error, "bad #{key} id"}
  end
end
