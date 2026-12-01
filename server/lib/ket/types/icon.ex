defmodule Ket.Types.Icon do
  @moduledoc """
  The optional icon of a dashboard, insight, flag, experiment or event definition (owner item 3n, 02 §15 as built),
  stored as a JSON object with string keys:

    * `%{"type" => "emoji", "value" => "🚀"}`: one emoji (the dashboard draws it with Twemoji);
    * `%{"type" => "icon", "value" => "rocket", "color" => "chart-3"}`: a Lucide icon name in kebab case and an
      optional theme color token (`colors/0`; none = the text color);
    * `%{"type" => "image", "value" => "<sha256>.png"}`: an upload in `Ket.Storage` (`Ket.Icons`), png, svg or webp.

  `cast/1` takes atom or string keys and validates; anything else is `{:error, message: …}`.
  """
  use Boundary, deps: [], exports: []
  use Ecto.Type

  @colors ~w(brand success warning destructive info) ++ for(i <- 1..10, do: "chart-#{i}")
  @lucide ~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/
  @image ~r/\A[0-9a-f]{64}\.(png|svg|webp)\z/

  @doc "The theme color tokens an icon of type `icon` may take."
  @spec colors() :: [String.t()]
  def colors, do: @colors

  @impl true
  def type, do: :map

  @impl true
  def cast(%{} = icon), do: icon |> Map.new(fn {k, v} -> {to_string(k), v} end) |> check()
  def cast(_), do: {:error, message: "an icon is an object {type, value, color?}"}

  @impl true
  def load(icon) when is_map(icon), do: {:ok, icon}
  def load(_), do: :error

  @impl true
  def dump(icon) when is_map(icon) do
    case cast(icon) do
      {:ok, icon} -> {:ok, icon}
      _ -> :error
    end
  end

  def dump(_), do: :error

  defp check(%{"type" => "emoji", "value" => v}) when is_binary(v) do
    if emoji?(v),
      do: {:ok, %{"type" => "emoji", "value" => v}},
      else: {:error, message: "an emoji icon's value is one emoji"}
  end

  defp check(%{"type" => "icon", "value" => v} = icon) when is_binary(v) do
    color = icon["color"]

    cond do
      byte_size(v) > 64 or not (v =~ @lucide) ->
        {:error, message: "an icon's value is a Lucide icon name such as rocket or chart-line"}

      color not in [nil | @colors] ->
        {:error, message: "an icon's color is one of #{Enum.join(@colors, ", ")}"}

      color ->
        {:ok, %{"type" => "icon", "value" => v, "color" => color}}

      true ->
        {:ok, %{"type" => "icon", "value" => v}}
    end
  end

  defp check(%{"type" => "image", "value" => v}) when is_binary(v) do
    if v =~ @image,
      do: {:ok, %{"type" => "image", "value" => v}},
      else: {:error, message: "an image icon's value is the <sha256>.<png|svg|webp> of an upload"}
  end

  defp check(_), do: {:error, message: "an icon's type is emoji, icon or image, with a value"}

  # one grapheme with a non-ASCII code point: an emoji, a ZWJ sequence, a flag or a keycap
  defp emoji?(v),
    do:
      String.valid?(v) and byte_size(v) <= 64 and v =~ ~r/[^\x00-\x7f]/u and
        match?([_], String.graphemes(v))
end
