defmodule Ket.Icons do
  @moduledoc """
  Entity icons (owner item 3n, 02 §15 as built). Dashboards, insights, flags, experiments and event definitions
  carry an optional `icon` (`Ket.Types.Icon`), set through their update Ops.

  An uploaded image arrives in the Op input as `%{type: "image", data: <base64>}` (`prepare/1`): png, webp or svg,
  at most 256 KB. An SVG is rebuilt from an allowlist of shape elements and attributes (`Ket.Icons.Svg`). The bytes
  are stored content-addressed in `Ket.Storage` at `icons/<sha256>.<ext>` (one copy per instance, whichever entity
  uses it) and the icon's `value` becomes `<sha256>.<ext>`; `KetWeb.Icons` serves it at
  `/api/v1/icons/<sha256>.<ext>` (`fetch/1`), where the 256-bit name is the only credential, like a presigned link
  that never expires.
  """
  use Boundary, deps: [Ket.Error, Ket.Storage, Ket.Types.Icon], exports: [Svg]

  alias Ket.Error
  alias Ket.Icons.Svg
  alias Ket.Types.Icon

  @max_bytes 262_144
  @file_name ~r/\A[0-9a-f]{64}\.(png|svg|webp)\z/
  @types %{"png" => "image/png", "svg" => "image/svg+xml", "webp" => "image/webp"}

  @doc "The largest image upload, in bytes."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  An icon from an update Op's input, ready to store: validated by `Ket.Types.Icon`, an image's `data` (base64)
  stored and replaced by its `value`, an image `value` checked to exist. nil stays nil (clears it).
  """
  @spec prepare(map() | nil) :: {:ok, map() | nil} | {:error, Error.t()}
  def prepare(nil), do: {:ok, nil}

  def prepare(icon) when is_map(icon) do
    case Map.new(icon, fn {k, v} -> {to_string(k), v} end) do
      %{"type" => "image", "data" => data} when is_binary(data) -> upload(data)
      %{"type" => "image", "value" => v} = i when is_binary(v) -> existing(i)
      i -> cast(Map.delete(i, "data"))
    end
  end

  def prepare(_icon), do: {:error, invalid("an icon is an object {type, value, color?}")}

  @doc "The stored image `file` (`<sha256>.<ext>`) and its content type."
  @spec fetch(String.t()) :: {:ok, binary(), String.t()} | {:error, :not_found}
  def fetch(file) when is_binary(file) do
    with true <- file =~ @file_name,
         {:ok, bin} <- Ket.Storage.get(key(file)) do
      {:ok, bin, Map.fetch!(@types, ext(file))}
    else
      _ -> {:error, :not_found}
    end
  end

  def fetch(_file), do: {:error, :not_found}

  defp upload(data) do
    with {:ok, bin} <- decode(data),
         :ok <- size(bin),
         {:ok, bin, ext} <- sniff(bin) do
      file = Base.encode16(:crypto.hash(:sha256, bin), case: :lower) <> "." <> ext

      case Ket.Storage.put(key(file), bin) do
        {:ok, _} -> {:ok, %{"type" => "image", "value" => file}}
        {:error, _} -> {:error, Error.new(:internal, "the icon could not be stored")}
      end
    end
  end

  defp existing(icon) do
    with {:ok, %{"value" => file} = icon} <- cast(icon) do
      case fetch(file) do
        {:ok, _, _} -> {:ok, icon}
        _ -> {:error, invalid("no uploaded icon #{file}")}
      end
    end
  end

  defp cast(icon) do
    case Icon.cast(icon) do
      {:ok, icon} -> {:ok, icon}
      {:error, opts} -> {:error, invalid(opts[:message])}
    end
  end

  defp decode(data) do
    case Base.decode64(String.replace(data, ~r/\s/, ""), padding: false) do
      {:ok, bin} -> {:ok, bin}
      :error -> {:error, invalid("an image icon's data is base64")}
    end
  end

  defp size(bin) when byte_size(bin) == 0, do: {:error, invalid("the image is empty")}

  defp size(bin) when byte_size(bin) > @max_bytes,
    do: {:error, Error.new(:payload_too_large, "an icon image is at most 256 KB")}

  defp size(_bin), do: :ok

  defp sniff(<<0x89, "PNG\r\n", 0x1A, "\n", _::binary>> = bin), do: {:ok, bin, "png"}
  defp sniff(<<"RIFF", _::binary-size(4), "WEBP", _::binary>> = bin), do: {:ok, bin, "webp"}

  defp sniff(bin) do
    case Svg.sanitize(bin) do
      {:ok, svg} -> {:ok, svg, "svg"}
      {:error, :not_svg} -> {:error, invalid("an icon image is a PNG, WebP or SVG file")}
      {:error, message} -> {:error, invalid(message)}
    end
  end

  defp key(file), do: "icons/#{file}"
  defp ext(file), do: file |> String.split(".") |> List.last()
  defp invalid(message), do: Error.new(:invalid_input, message)
end
