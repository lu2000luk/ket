defmodule Ket.AI.Capture do
  @moduledoc """
  The response capture buffer of one request (04 §3.3, §12.1): kept at every log level until the row is emitted, so
  a level raised after streaming started still stores the body. In memory up to 256 KB, then spilled to a spool
  file under `<tmp>/ket-ai-spool`; at most `max` bytes are kept (`truncated` past that). `take/1` returns the
  bytes and removes the file; `discard/1` only removes it.
  shortcut: a request process killed mid-stream leaves its spool file for the OS tmp cleanup.
  """

  @mem_max 262_144

  defstruct mem: [], size: 0, max: 0, file: nil, path: nil, truncated: false

  @type t :: %__MODULE__{}

  @doc "An empty buffer keeping at most `max` bytes."
  @spec new(non_neg_integer()) :: t()
  def new(max), do: %__MODULE__{max: max}

  @doc "Appends `data`."
  @spec add(t(), iodata()) :: t()
  def add(%__MODULE__{truncated: true} = c, _data), do: c

  def add(c, data) do
    n = IO.iodata_length(data)

    cond do
      c.size + n > c.max -> %{c | truncated: true}
      c.file != nil -> write(c, data, n)
      c.size + n > @mem_max -> c |> spill() |> write(data, n)
      true -> %{c | mem: [c.mem | data], size: c.size + n}
    end
  end

  # the spool dir and file name are built here from tmp_dir and integers, never from request input
  # sobelow_skip ["Traversal.FileModule"]
  defp spill(c) do
    dir = Path.join(System.tmp_dir!(), "ket-ai-spool")
    path = Path.join(dir, "#{System.unique_integer([:positive])}-#{:erlang.phash2(self())}.spool")

    with :ok <- File.mkdir_p(dir),
         {:ok, f} <- :file.open(path, [:raw, :binary, :write, :read]),
         :ok <- :file.write(f, c.mem) do
      %{c | mem: [], file: f, path: path}
    else
      # no spool space: keep what fits in memory and stop capturing
      _ -> %{c | truncated: true}
    end
  end

  defp write(%{file: nil} = c, _data, _n), do: c

  defp write(c, data, n) do
    case :file.write(c.file, data) do
      :ok -> %{c | size: c.size + n}
      _ -> %{c | truncated: true}
    end
  end

  @doc "`{bytes, truncated?}`; the spool file is removed."
  @spec take(t()) :: {binary(), boolean()}
  def take(%__MODULE__{file: nil} = c), do: {IO.iodata_to_binary(c.mem), c.truncated}

  def take(c) do
    bin =
      case :file.pread(c.file, 0, c.size) do
        {:ok, b} -> b
        _ -> ""
      end

    discard(c)
    {bin, c.truncated}
  end

  @doc "Drops the buffer (and its spool file)."
  @spec discard(t()) :: :ok
  def discard(%__MODULE__{file: nil}), do: :ok

  # `c.path` is the spool path spill/1 built, never request input
  # sobelow_skip ["Traversal.FileModule"]
  def discard(c) do
    :file.close(c.file)
    File.rm(c.path)
    :ok
  end
end
