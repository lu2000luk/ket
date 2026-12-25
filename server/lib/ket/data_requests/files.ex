defmodule Ket.DataRequests.Files do
  @moduledoc """
  Documents uploaded with a submission (14 §14.2): PDF, PNG, JPEG or WebP by their first bytes, whatever the client
  called them, stored sealed as `dsr-files` objects. The row keeps `%{"id", "key", "field", "type", "size"}`, never the
  file's name. Deleted when the request ends or the submission is rejected, redacted or removed.
  """
  alias Ket.DataRequests.{Form, Submission}
  alias Ket.{Error, Storage}

  @doc "The media type of `data` and its extension, `:error` for anything not accepted."
  @spec sniff(binary()) :: {:ok, String.t(), String.t()} | :error
  def sniff("%PDF-" <> _), do: {:ok, "application/pdf", "pdf"}
  def sniff(<<0x89, "PNG\r\n", 0x1A, "\n", _::binary>>), do: {:ok, "image/png", "png"}
  def sniff(<<0xFF, 0xD8, 0xFF, _::binary>>), do: {:ok, "image/jpeg", "jpg"}
  def sniff(<<"RIFF", _::32, "WEBP", _::binary>>), do: {:ok, "image/webp", "webp"}
  def sniff(_), do: :error

  @doc "Stores `files` (`[%{field, data}]`, checked) for a submission of `f`."
  @spec store(Form.t(), [map()]) :: {:ok, [map()]} | {:error, Error.t()}
  def store(f, files) do
    Enum.reduce_while(files, {:ok, []}, fn %{field: field, data: data}, {:ok, acc} ->
      {:ok, type, ext} = sniff(data)
      id = Ket.ID.generate("att")
      key = Storage.key(f, "dsr-files", id, ext)

      case Storage.put(key, data) do
        {:ok, _} ->
          ref = %{
            "id" => id,
            "key" => key,
            "field" => field,
            "type" => type,
            "size" => byte_size(data)
          }

          {:cont, {:ok, [ref | acc]}}

        {:error, _} ->
          delete(acc)
          {:halt, {:error, Error.new(:unavailable, "the file could not be stored; try again")}}
      end
    end)
  end

  @doc "Deletes the objects of a file list; false when one is left."
  @spec delete([map()] | Submission.t()) :: boolean()
  def delete(%Submission{files: files}), do: delete(files)

  def delete(files) when is_list(files),
    do:
      files
      |> Enum.map(&Storage.delete(&1["key"]))
      |> Enum.all?(&(&1 in [:ok, {:error, :invalid_key}]))

  @doc "The files with a 15-minute link each."
  @spec links(Submission.t()) :: [map()]
  def links(%Submission{files: files, id: id}) do
    now = System.os_time(:second)

    for f <- files do
      name = "#{id}-#{f["field"]}#{Path.extname(f["key"])}"

      url =
        case Storage.presign_get(f["key"], 900, filename: name, now: now) do
          {:ok, url} -> url
          _ -> nil
        end

      f |> Map.take(~w(id field type size)) |> Map.put("url", url)
    end
  end
end
