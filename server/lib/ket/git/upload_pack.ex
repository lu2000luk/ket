defmodule Ket.Git.UploadPack do
  @moduledoc """
  The fetch side of smart HTTP, protocol v2 only (gitprotocol-v2; git ≥ 2.26 uses it by default):

  - `advertise/0`: the capability advertisement (`ls-refs=unborn`, `fetch=shallow`, `server-option`,
    `object-format=sha1`).
  - `ls-refs`: `peel`, `symrefs`, `unborn`, `ref-prefix`.
  - `fetch`: `want` (tips of visible refs only), `have`, `done`, `thin-pack`, `ofs-delta` (accepted: packs never use
    deltas), `no-progress`, `include-tag`, `shallow`, `deepen <n>`, `deepen-relative`, `deepen-since <unix>`. Unsupported:
    `deepen-not`, `filter`, `want-ref` (answered with `ERR`).

  Packs carry the stored deflated objects unchanged (03 §21.2) on side-band 1, progress on side-band 2.
  """
  alias Ket.Git.{Object, Pack, PktLine, Ref, Store, Walk}

  @caps [
    "version 2",
    "agent=ket/1",
    "ls-refs=unborn",
    "fetch=shallow",
    "server-option",
    "object-format=sha1"
  ]
  @max_lines 200_000
  @chunk 400

  @doc "The v2 capability advertisement answered on `info/refs?service=git-upload-pack`."
  @spec advertise() :: iodata()
  def advertise, do: [Enum.map(@caps, &PktLine.line/1), PktLine.flush()]

  @doc """
  Answers one v2 request `body` for `project`'s `repo`, `refs` being the refs the caller may see. Returns an
  enumerable of iodata (a fetch streams its pack).
  """
  @spec handle(map(), Ket.Git.Repository.t(), [Ref.t()], binary()) :: Enumerable.t()
  def handle(project, repo, refs, body) do
    with {:ok, caps, :delim, rest} <- PktLine.read_section(body, 64),
         {:ok, args, :flush, _} <- PktLine.read_section(rest, @max_lines) do
      command(caps, args, project, repo, refs)
    else
      # a request without arguments (`command=ls-refs` + flush) is valid
      {:ok, caps, :flush, _} -> command(caps, [], project, repo, refs)
      _ -> error("malformed request")
    end
  end

  defp command(caps, args, project, repo, refs) do
    cond do
      "command=ls-refs" in caps -> [ls_refs(args, project, repo, refs)]
      "command=fetch" in caps -> fetch(args, project, refs)
      true -> error("unknown command")
    end
  end

  defp error(msg), do: [PktLine.line("ERR " <> msg)]

  # -- ls-refs ------------------------------------------------------------------------------------------------------

  defp ls_refs(args, project, repo, refs) do
    prefixes = for "ref-prefix " <> p <- args, do: p
    want? = fn name -> prefixes == [] or Enum.any?(prefixes, &String.starts_with?(name, &1)) end
    shown = Enum.filter(refs, &want?.(&1.name))
    peeled = if "peel" in args, do: peeled(project.id, shown), else: %{}
    head = if want?.("HEAD"), do: head_line(args, repo, refs), else: []

    lines =
      head ++
        for r <- shown do
          case Map.get(peeled, r.name) do
            nil -> [Object.hex(r.sha), " ", r.name]
            target -> [Object.hex(r.sha), " ", r.name, " peeled:", Object.hex(target)]
          end
        end

    [Enum.map(lines, &PktLine.line/1), PktLine.flush()]
  end

  # HEAD is the default branch; `unborn` reports it while that branch does not exist yet (an empty repo)
  defp head_line(args, repo, refs) do
    head_ref = "refs/heads/" <> repo.default_branch
    symrefs? = "symrefs" in args
    target = if symrefs?, do: [" symref-target:", head_ref], else: []

    case Enum.find(refs, &(&1.name == head_ref)) do
      nil -> if "unborn" in args and symrefs?, do: [["unborn HEAD" | target]], else: []
      ref -> [[Object.hex(ref.sha), " HEAD" | target]]
    end
  end

  defp peeled(project_id, refs) do
    tags = for %{name: "refs/tags/" <> _} = r <- refs, do: r
    bodies = Store.bodies(project_id, Enum.map(tags, & &1.sha))

    for r <- tags,
        {:tag, body} <- [Map.get(bodies, r.sha)],
        {:ok, t} <- [Object.parse_tag(body)],
        into: %{},
        do: {r.name, t.object}
  end

  # -- fetch --------------------------------------------------------------------------------------------------------

  defp fetch(args, project, refs) do
    with {:ok, req} <- fetch_args(args),
         :ok <- tips_only(req.wants, refs) do
      respond(req, project, refs)
    else
      {:error, msg} -> error(msg)
    end
  end

  defp fetch_args(args) do
    Enum.reduce_while(
      args,
      {:ok,
       %{
         wants: [],
         haves: [],
         shallow: [],
         done: false,
         deepen: nil,
         relative: false,
         progress: true,
         tags: false
       }},
      fn
        arg, {:ok, acc} ->
          case fetch_arg(arg, acc) do
            {:ok, acc} -> {:cont, {:ok, acc}}
            {:error, _} = e -> {:halt, e}
          end
      end
    )
  end

  defp fetch_arg("want " <> hex, acc), do: with_sha(hex, &%{acc | wants: [&1 | acc.wants]})
  defp fetch_arg("have " <> hex, acc), do: with_sha(hex, &%{acc | haves: [&1 | acc.haves]})
  defp fetch_arg("shallow " <> hex, acc), do: with_sha(hex, &%{acc | shallow: [&1 | acc.shallow]})
  defp fetch_arg("done", acc), do: {:ok, %{acc | done: true}}
  defp fetch_arg("no-progress", acc), do: {:ok, %{acc | progress: false}}
  defp fetch_arg("include-tag", acc), do: {:ok, %{acc | tags: true}}
  defp fetch_arg(arg, acc) when arg in ["thin-pack", "ofs-delta"], do: {:ok, acc}

  defp fetch_arg("deepen " <> n, acc) do
    case Integer.parse(n) do
      {n, ""} when n > 0 -> {:ok, %{acc | deepen: {:depth, n}}}
      _ -> {:error, "bad deepen"}
    end
  end

  defp fetch_arg("deepen-relative", acc), do: {:ok, %{acc | relative: true}}

  defp fetch_arg("deepen-since " <> ts, acc) do
    case Integer.parse(ts) do
      {ts, ""} -> {:ok, %{acc | deepen: {:since, ts}}}
      _ -> {:error, "bad deepen-since"}
    end
  end

  defp fetch_arg(arg, _acc) do
    {:error,
     "unsupported fetch argument #{arg |> String.split(" ") |> hd() |> String.slice(0, 40)}"}
  end

  defp with_sha(hex, fun) do
    case Object.from_hex(hex) do
      {:ok, sha} -> {:ok, fun.(sha)}
      :error -> {:error, "bad object id"}
    end
  end

  # wants must be tips of refs the caller may see (git's allowTipSHA1InWant), so hidden env refs stay hidden
  defp tips_only([], _refs), do: {:error, "no wants"}

  defp tips_only(wants, refs) do
    tips = MapSet.new(refs, & &1.sha)

    case Enum.find(wants, &(not MapSet.member?(tips, &1))) do
      nil -> :ok
      sha -> {:error, "not our ref #{Object.hex(sha)}"}
    end
  end

  defp respond(req, project, refs) do
    common = Store.existing(project.id, req.haves) |> MapSet.to_list()

    if not req.done and common == [],
      do: [[PktLine.line("acknowledgments"), PktLine.line("NAK"), PktLine.flush()]],
      else: packfile(req, project, refs, common)
  end

  defp packfile(req, project, refs, common) do
    load = &Store.bodies(project.id, &1)
    plan = Walk.plan(load, Enum.uniq(req.wants), common, req.shallow, deepen(req))
    send = if req.tags, do: include_tags(plan.send, refs, load), else: plan.send

    progress =
      if req.progress,
        do: [PktLine.side_band(2, "Enumerating objects: #{MapSet.size(send)}, done.\n")],
        else: []

    Stream.concat([
      [[acks(req, common), shallow_info(req, plan), PktLine.line("packfile"), progress]],
      send |> pack(project.id) |> Stream.map(&PktLine.side_band(1, &1)),
      [PktLine.flush()]
    ])
  end

  defp deepen(%{deepen: {:depth, n}, relative: true}), do: {:relative, n}
  defp deepen(req), do: req.deepen

  # after `done` there is no acknowledgments section; otherwise the common haves and `ready`
  defp acks(%{done: true}, _common), do: []

  defp acks(_req, common),
    do: [
      PktLine.line("acknowledgments"),
      Enum.map(common, &PktLine.line("ACK " <> Object.hex(&1))),
      PktLine.line("ready"),
      PktLine.delim()
    ]

  defp shallow_info(req, plan) do
    if req.deepen || plan.unshallow != [],
      do: [
        PktLine.line("shallow-info"),
        Enum.map(plan.shallow, &PktLine.line("shallow " <> Object.hex(&1))),
        Enum.map(plan.unshallow, &PktLine.line("unshallow " <> Object.hex(&1))),
        PktLine.delim()
      ],
      else: []
  end

  # annotated tags (and tags of tags) whose target is being sent
  defp include_tags(send, refs, load) do
    tags = for %Ref{name: "refs/tags/" <> _, sha: s} <- refs, not MapSet.member?(send, s), do: s
    bodies = if tags == [], do: %{}, else: load.(tags)

    Enum.reduce(tags, send, fn s, acc ->
      with {:tag, body} <- Map.get(bodies, s),
           {:ok, t} <- Object.parse_tag(body),
           true <- MapSet.member?(send, t.object) do
        MapSet.put(acc, s)
      else
        _ -> acc
      end
    end)
  end

  @doc "A pack of the stored objects `send` of `project_id`, as a stream (also what `Ket.Git.Client.push/5` sends)."
  @spec pack(MapSet.t(), String.t()) :: Enumerable.t()
  def pack(send, project_id) do
    shas = MapSet.to_list(send)

    entries =
      shas
      |> Stream.chunk_every(@chunk)
      |> Stream.flat_map(fn chunk ->
        rows = Store.rows(project_id, chunk)

        for sha <- chunk do
          row = Map.fetch!(rows, sha)
          {:ok, type} = Object.type(row.type)
          {type, row.size, Store.zdata!(row)}
        end
      end)

    Pack.stream(entries, length(shas))
  end
end
