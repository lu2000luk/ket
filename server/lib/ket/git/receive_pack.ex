defmodule Ket.Git.ReceivePack do
  @moduledoc """
  The push side of smart HTTP (gitprotocol-pack, v0; push has no v2): `advertise/2`, `parse/1` of the request
  (commands, capabilities, push options, pack), `ingest/3` (index the pack, fsck, connectivity, store) and
  `report/3` (`report-status`, inside side-band-64k when the client asked for it).

  The ref updates themselves go through `Ket.Git.Apply` (via the `git_refs.update` Op, called by the transport).
  """
  alias Ket.Git.{Object, Pack, PktLine, Store}

  @caps "report-status side-band-64k atomic ofs-delta push-options delete-refs quiet object-format=sha1 agent=ket/1"
  @max_options 32
  @max_option_bytes 1024
  @max_commands 1000

  @doc "The v0 ref advertisement for `git-receive-pack` (`refs`: `[{name, sha}]`), with the service header."
  @spec advertise([{String.t(), Object.sha()}]) :: iodata()
  def advertise(refs) do
    lines =
      case refs do
        [] ->
          [PktLine.line([Object.hex(Object.zero()), " capabilities^{}", 0, @caps])]

        [{name, sha} | rest] ->
          [
            PktLine.line([Object.hex(sha), " ", name, 0, @caps])
            | for({n, s} <- rest, do: PktLine.line([Object.hex(s), " ", n]))
          ]
      end

    [PktLine.line("# service=git-receive-pack"), PktLine.flush(), lines, PktLine.flush()]
  end

  @type command :: %{old: Object.sha() | nil, new: Object.sha() | nil, name: String.t()}
  @type request :: %{
          commands: [command()],
          caps: [String.t()],
          options: [String.t()],
          pack: binary()
        }

  @doc "Parses a receive-pack request body."
  @spec parse(binary()) :: {:ok, request()} | {:error, String.t()}
  def parse(body) do
    with {:ok, lines, :flush, rest} <- PktLine.read_section(body, @max_commands + 64),
         {:ok, commands, caps} <- commands(lines),
         {:ok, options, rest} <- options(rest, caps) do
      {:ok, %{commands: commands, caps: caps, options: options, pack: rest}}
    else
      {:ok, _, :delim, _} -> {:error, "unexpected delimiter"}
      {:error, _} = e -> e
    end
  end

  defp commands(lines) do
    # `shallow <sha>` lines (pushes from shallow clones) come first; the objects they name are ours already
    case Enum.reject(lines, &String.starts_with?(&1, "shallow ")) do
      [] -> {:error, "no commands"}
      cmds when length(cmds) > @max_commands -> {:error, "too many ref updates"}
      [first | rest] -> parse_commands(first, rest)
    end
  end

  # the first command carries the capabilities after a NUL
  defp parse_commands(first, rest) do
    {cmd, caps} =
      case :binary.split(first, <<0>>) do
        [cmd, caps] -> {cmd, String.split(caps, " ", trim: true)}
        [cmd] -> {cmd, []}
      end

    parsed = Enum.map([cmd | rest], &command/1)

    if :error in parsed,
      do: {:error, "malformed command"},
      else: {:ok, for({:ok, c} <- parsed, do: c), caps}
  end

  defp command(line) do
    with [old, new, name] <- String.split(line, " ", parts: 3),
         {:ok, old} <- Object.from_hex(old),
         {:ok, new} <- Object.from_hex(new) do
      {:ok, %{old: nil_zero(old), new: nil_zero(new), name: name}}
    else
      _ -> :error
    end
  end

  defp nil_zero(sha), do: if(sha == Object.zero(), do: nil, else: sha)

  defp options(rest, caps) do
    if "push-options" in caps,
      do: rest |> PktLine.read_section(@max_options + 1) |> option_lines(),
      else: {:ok, [], rest}
  end

  defp option_lines({:ok, opts, :flush, rest}) do
    cond do
      length(opts) > @max_options -> {:error, "too many push options"}
      Enum.any?(opts, &(byte_size(&1) > @max_option_bytes)) -> {:error, "push option too long"}
      true -> {:ok, opts, rest}
    end
  end

  defp option_lines(_), do: {:error, "malformed push options"}

  @doc """
  Validates the `ket.*` push options (03 §21.4 step 6): `ket.message=<text>` (≤ 1000 chars) and `ket.canary=<1..100>`
  (deploys arrive with env branches). Other options are ignored. Returns them as a map.
  """
  @spec push_options([String.t()]) :: {:ok, map()} | {:error, String.t()}
  def push_options(options) do
    Enum.reduce_while(options, {:ok, %{}}, fn opt, {:ok, acc} ->
      case push_option(String.split(opt, "=", parts: 2)) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, {k, v}} -> {:cont, {:ok, Map.put(acc, k, v)}}
        :error -> {:halt, {:error, "unknown push option #{String.slice(opt, 0, 60)}"}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp push_option(["ket.message", msg]) when byte_size(msg) <= 1000, do: {:ok, {"message", msg}}

  defp push_option(["ket.canary", pct]) do
    case Integer.parse(pct) do
      {n, ""} when n in 1..100 -> {:ok, {"canary", n}}
      _ -> {:error, "ket.canary must be 1..100"}
    end
  end

  defp push_option(["ket." <> _ | _]), do: :error
  defp push_option(_), do: {:ok, nil}

  @doc """
  Indexes and stores the pack of a request for `project_id`: every pushed object passes `Ket.Git.Object.check/2`,
  and only objects reachable from the pushed tips are stored. Returns `{:ok, %{objects: n, missing: names}}`
  (`missing`: refs whose new commit is not complete) or `{:error, unpack_reason}`.

  Opts: `Ket.Git.Pack.read/2` limits, `tmp_dir`, `deadline`.
  """
  @spec ingest(String.t(), request(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def ingest(project_id, req, opts) do
    tips = for %{new: new} = c <- req.commands, new != nil, do: c

    cond do
      tips == [] ->
        {:ok, %{objects: 0, missing: []}}

      req.pack == "" ->
        missing =
          for c <- tips,
              not MapSet.member?(Store.existing(project_id, [c.new]), c.new),
              do: c.name

        {:ok, %{objects: 0, missing: missing}}

      true ->
        read_opts = Keyword.put(opts, :base, &Store.body(project_id, &1))

        with {:ok, objects} <- Pack.read(req.pack, read_opts),
             :ok <- fsck(objects),
             do: store(project_id, tips, objects)
    end
  end

  defp store(project_id, tips, objects) do
    by_sha = Map.new(objects, &{&1.sha, &1})
    {reach, missing} = reachable(project_id, tips, by_sha)
    keep = for sha <- reach, do: Map.fetch!(by_sha, sha)

    case Store.put(project_id, keep) do
      :ok -> {:ok, %{objects: length(keep), missing: missing}}
      {:error, _} -> {:error, "object storage failed"}
    end
  end

  defp fsck(objects) do
    Enum.find_value(objects, :ok, fn o ->
      case o.body && Object.check(o.type, o.body) do
        {:error, reason} -> {:error, "invalid object #{Object.hex(o.sha)}: #{reason}"}
        _ -> nil
      end
    end)
  end

  # objects of the pack reachable from each tip; a tip whose closure leaves the pack must end in stored objects
  defp reachable(project_id, tips, by_sha) do
    Enum.reduce(tips, {MapSet.new(), []}, fn c, {reach, missing} ->
      {inside, outside} = walk([c.new], by_sha, reach, MapSet.new())
      stored = Store.existing(project_id, MapSet.to_list(outside))

      if MapSet.subset?(outside, stored),
        do: {inside, missing},
        else: {reach, [c.name | missing]}
    end)
  end

  defp walk([], _by_sha, inside, outside), do: {inside, outside}

  defp walk([sha | rest], by_sha, inside, outside) do
    cond do
      MapSet.member?(inside, sha) or MapSet.member?(outside, sha) ->
        walk(rest, by_sha, inside, outside)

      Map.has_key?(by_sha, sha) ->
        o = Map.fetch!(by_sha, sha)
        {:ok, links} = if o.body, do: Object.links(o.type, o.body), else: {:ok, []}
        walk(Enum.map(links, &elem(&1, 1)) ++ rest, by_sha, MapSet.put(inside, sha), outside)

      true ->
        walk(rest, by_sha, inside, MapSet.put(outside, sha))
    end
  end

  @doc "Progress text on side-band 2 when the client negotiated side-band-64k and not `quiet`."
  @spec progress([String.t()], String.t()) :: iodata()
  def progress(caps, text) do
    if "side-band-64k" in caps and "quiet" not in caps, do: PktLine.side_band(2, text), else: []
  end

  @doc "A `remote:` message that is not progress (a deploy, a deploy request): shown even with `quiet`."
  @spec message([String.t()], String.t()) :: iodata()
  def message(caps, text) do
    if "side-band-64k" in caps, do: PktLine.side_band(2, text), else: []
  end

  @doc """
  The report: `unpack ok` (or `unpack <reason>`, every ref then `ng <ref> unpacker error`), one `ok`/`ng` line per
  result (`%{name, status, reason}`), wrapped in side-band 1 when negotiated. Without `report-status`, nothing.
  """
  @spec report([String.t()], :ok | {:error, String.t()}, [map()]) :: iodata()
  def report(caps, unpack, results) do
    if "report-status" in caps do
      lines =
        [
          case unpack do
            :ok -> "unpack ok"
            {:error, r} -> "unpack " <> one_line(r)
          end
          | for(
              r <- results,
              do:
                if(r.status == "ok",
                  do: "ok #{r.name}",
                  else: "ng #{r.name} #{one_line(r.reason)}"
                )
            )
        ]

      report = [Enum.map(lines, &PktLine.line/1), PktLine.flush()]

      if "side-band-64k" in caps,
        do: [PktLine.side_band(1, report), PktLine.flush()],
        else: report
    else
      if "side-band-64k" in caps, do: PktLine.flush(), else: []
    end
  end

  defp one_line(text), do: text |> String.replace(["\n", "\r"], " ") |> String.slice(0, 200)
end
