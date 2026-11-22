defmodule Ket.AI.FileParse do
  @moduledoc """
  A `file-parser` cache row (`ai_file_parse_cache`, 04 §25.2): the text parsed from a file, keyed by the file's
  sha256 and the engine (`pdf-text:<max_pages>`, `ocr:<model>`). Kept 7 days.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "ai_file_parse_cache" do
    field :sha256, :binary, primary_key: true
    field :engine, :string, primary_key: true
    field :text, :string
    field :pages, :integer, default: 0
    field :truncated, :boolean, default: false
    field :inserted_at, :utc_datetime_usec
  end
end
