defmodule Ket.Compliance.ExportSink do
  @moduledoc """
  Where `Ket.Compliance.DSR.Store.export/2` writes an access request's data (06 §5.6.4): one JSON-lines part per
  store table (`<part>.jsonl`, appended as the store pages), object files under `objects/`, then `finish/2` builds
  the zip: every part zstd-compressed (`<part>.jsonl.zst`), the objects, a `manifest.json` (stores, parts, row
  counts, the field dictionary) and a human-readable `README.html`.

  Parts are staged in a private temporary directory (`new/1`), removed by `finish/2` and `discard/1`.
  shortcut: `finish/2` compresses and zips in memory, so an export is bounded by the jobs node's memory; stream
  the zip when single-subject exports reach that size.
  """
  alias Ket.Error

  @enforce_keys [:dir]
  defstruct [:dir, :dsr_id]

  @type t :: %__MODULE__{dir: String.t(), dsr_id: String.t() | nil}

  @doc "A sink in a fresh temporary directory."
  @spec new(String.t() | nil) :: t()
  # the directory is a random name under the system temp dir, never request input
  # sobelow_skip ["Traversal.FileModule"]
  def new(dsr_id \\ nil) do
    dir = Path.join(System.tmp_dir!(), "ket-dsr-" <> Base.encode16(:crypto.strong_rand_bytes(8)))
    File.mkdir_p!(Path.join(dir, "objects"))
    %__MODULE__{dir: dir, dsr_id: dsr_id}
  end

  @doc "Appends JSON lines (already encoded rows) to part `part`."
  @spec write_lines(t(), String.t(), [binary()]) :: :ok
  def write_lines(_sink, _part, []), do: :ok

  # the part name is a store/table name of the registry, never request input
  # sobelow_skip ["Traversal.FileModule"]
  def write_lines(%__MODULE__{dir: dir}, part, lines) do
    File.write!(part_path(dir, part), Enum.map(lines, &[&1, ?\n]), [:append])
  end

  @doc "Appends rows (JSON-encodable maps) to part `part`."
  @spec write(t(), String.t(), [map()]) :: :ok
  def write(sink, part, rows), do: write_lines(sink, part, Enum.map(rows, &Jason.encode!/1))

  @doc "Copies object `key` from `Ket.Storage` into the export (`objects/<key with / as _>`)."
  @spec add_object(t(), String.t()) :: :ok | {:error, term()}
  # the file name is derived from a stored object key (`Ket.Storage.valid_key?/1`), never request input
  # sobelow_skip ["Traversal.FileModule"]
  def add_object(%__MODULE__{dir: dir}, key) do
    with {:ok, data} <- Ket.Storage.get(key) do
      File.write!(Path.join([dir, "objects", String.replace(key, "/", "_")]), data)
    end
  end

  @doc """
  Adds every object of `keys` (`add_object/2`). A missing object (expired, deleted) is skipped; any other read
  error fails the export (the job retries) instead of handing out an incomplete one. Returns how many were added.
  """
  @spec add_objects(t(), [String.t()]) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def add_objects(sink, keys) do
    Enum.reduce_while(keys, {:ok, 0}, fn key, {:ok, n} ->
      case add_object(sink, key) do
        :ok ->
          {:cont, {:ok, n + 1}}

        {:error, e} when e in [:enoent, :not_found, :invalid_key] ->
          {:cont, {:ok, n}}

        {:error, _} ->
          {:halt, {:error, Error.new(:unavailable, "an object of the export is unreadable")}}
      end
    end)
  end

  @doc """
  The zip of everything written, with `manifest.json` (`meta` merged in: the request, the stores and their row
  counts) and `README.html`; the staging directory is removed.
  """
  @spec finish(t(), map()) :: {:ok, binary()} | {:error, Error.t()}
  # sobelow_skip ["Traversal.FileModule"]
  def finish(%__MODULE__{dir: dir} = sink, meta) do
    parts =
      for f <- dir |> File.ls!() |> Enum.sort(), String.ends_with?(f, ".jsonl") do
        data = File.read!(Path.join(dir, f))
        rows = data |> :binary.matches("\n") |> length()
        {f, rows, data}
      end

    objects = dir |> Path.join("objects") |> File.ls!() |> Enum.sort()

    manifest =
      Map.merge(meta, %{
        format: "ket-dsr-export-v1",
        parts:
          for({f, rows, _} <- parts, do: %{file: f <> ".zst", part: Path.rootname(f), rows: rows}),
        objects: Enum.map(objects, &("objects/" <> &1)),
        fields: fields()
      })

    files =
      [
        {~c"manifest.json",
         Jason.encode_to_iodata!(manifest, pretty: true) |> IO.iodata_to_binary()},
        {~c"README.html", readme(manifest)}
      ] ++
        for({f, _, data} <- parts, do: {String.to_charlist(f <> ".zst"), zstd(data)}) ++
        for(
          o <- objects,
          do: {String.to_charlist("objects/" <> o), File.read!(Path.join([dir, "objects", o]))}
        )

    case :zip.create(~c"export.zip", files, [:memory]) do
      {:ok, {_, zip}} -> {:ok, zip}
      {:error, _} -> {:error, Error.new(:unavailable, "export archive failed")}
    end
  after
    discard(sink)
  end

  @doc "Removes the staging directory."
  @spec discard(t()) :: :ok
  # the sink's own random staging directory (`new/1`)
  # sobelow_skip ["Traversal.FileModule"]
  def discard(%__MODULE__{dir: dir}) do
    File.rm_rf(dir)
    :ok
  end

  defp part_path(dir, part),
    do: Path.join(dir, String.replace(part, ~r/[^A-Za-z0-9_.-]/, "_") <> ".jsonl")

  defp zstd(data), do: data |> :zstd.compress() |> IO.iodata_to_binary()

  # the field dictionary: what each identifier column means (06 §5.6.4)
  defp fields,
    do: %{
      "user_id" =>
        "Ket's person id (derived from the anonymous or app user id; merged ids resolve to one person)",
      "app_user_id" => "the id the app gave the person when they signed in",
      "anonymous_id" => "the random id the SDK gave the device or browser before sign-in",
      "distinct_id" => "the app user id or anonymous id the event was sent with",
      "device_id" => "the device the data came from",
      "session_id" => "the visit or app session",
      "ts" => "when it happened (UTC)",
      "properties" => "the details the app sent with the event"
    }

  defp readme(m) do
    rows =
      Enum.map_join(m.parts, "", fn p ->
        "<tr><td>#{esc(p.part)}</td><td>#{p.rows}</td></tr>"
      end)

    """
    <!doctype html><html><head><meta charset="utf-8"><title>Your data export</title></head><body>
    <h1>Your data export</h1>
    <p>This archive holds the data stored about you. Each <code>.jsonl.zst</code> file is zstd-compressed JSON,
    one record per line; <code>manifest.json</code> lists every file, its record count and what the fields mean.
    Files under <code>objects/</code> are attachments and screenshots you sent.</p>
    <p>Request #{esc(to_string(m[:dsr_id] || ""))}, generated #{esc(to_string(m[:generated_at] || ""))}.</p>
    <table border="1" cellpadding="4"><tr><th>Data</th><th>Records</th></tr>#{rows}</table>
    <p>#{length(m.objects)} file(s) under objects/.</p>
    </body></html>
    """
  end

  defp esc(s),
    do:
      s
      |> String.replace("&", "&amp;")
      |> String.replace("<", "&lt;")
      |> String.replace(">", "&gt;")
end
