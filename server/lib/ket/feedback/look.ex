defmodule Ket.Feedback.Look do
  @moduledoc """
  The look of the embedded widgets (feedback widget, crash report dialog, consent banner), the `look` key of the
  feedback settings (06 §3.6, the dashboard's widget studio). The SDK derives every color from `accent`,
  `background` and `contrast` (`@ket/ui` `derive`); options passed in code win over it field by field.

    * `scheme` light | dark | auto; `accent`, `background` `#rrggbb`; `contrast` 0..100
    * `radius` 0..32 px; `font` a CSS font-family list (≤ 200 chars); `z` 0..2147483647; `branding` boolean
    * `vars` ≤ 30 CSS custom properties (`--name` → value ≤ 200 chars)
    * `trigger` `%{position, x 0..400, y 0..400, label ≤ 40, icon ≤ 16, size sm|md|lg}`
    * `strings` ≤ 30 locales (`en`, `de-AT`) → ≤ 60 text keys → text ≤ 300 chars (`kinds`: kind → label ≤ 40)

  Values that reach CSS (`font`, `vars`) refuse `;{}<>\\@`, comments and `url(`, so they cannot leave their
  declaration or load anything.
  """
  alias Ket.Error

  @hex ~r/\A#[0-9a-fA-F]{6}\z/
  @css_bad ~r/[;{}<>\\@]|\/\*|\*\/|url\(/i
  @locale ~r/\A[a-z]{2,3}(-[A-Za-z0-9]{2,8})?\z/
  @text_key ~r/\A[A-Za-z][A-Za-z0-9_]{0,39}\z/
  @var ~r/\A--[A-Za-z0-9_-]{1,60}\z/

  @doc "Validates a look map (string keys); `{:ok, look}` without unknown keys, or an `invalid_input` error."
  @spec validate(term()) :: {:ok, map()} | {:error, Error.t()}
  def validate(look) when is_map(look) do
    look = Map.new(look, fn {k, v} -> {to_string(k), v} end)

    case Enum.find(look, fn {k, v} -> not field?(k, v) end) do
      nil -> {:ok, look}
      {k, _} -> {:error, Error.new(:invalid_input, "invalid look.#{k}", %{reason: "look.#{k}"})}
    end
  end

  def validate(_),
    do: {:error, Error.new(:invalid_input, "look must be an object", %{reason: "look"})}

  @doc "True for a valid look."
  def valid?(look), do: match?({:ok, _}, validate(look))

  defp field?("scheme", v), do: v in ~w(light dark auto)
  defp field?(k, v) when k in ~w(accent background), do: is_binary(v) and v =~ @hex
  defp field?("contrast", v), do: is_number(v) and v >= 0 and v <= 100
  defp field?("radius", v), do: is_number(v) and v >= 0 and v <= 32
  defp field?("font", v), do: css?(v) and String.length(v) in 1..200
  defp field?("z", v), do: is_integer(v) and v in 0..2_147_483_647
  defp field?("branding", v), do: is_boolean(v)
  defp field?("vars", v), do: is_map(v) and map_size(v) <= 30 and Enum.all?(v, &var?/1)

  defp field?("trigger", v),
    do: is_map(v) and Enum.all?(v, fn {k, x} -> trigger?(to_string(k), x) end)

  defp field?("strings", v), do: is_map(v) and map_size(v) <= 30 and Enum.all?(v, &locale?/1)
  defp field?(_, _), do: false

  defp trigger?("position", v), do: v in ~w(bottom-right bottom-left top-right top-left)
  defp trigger?(k, v) when k in ~w(x y), do: is_number(v) and v >= 0 and v <= 400
  defp trigger?("label", v), do: is_binary(v) and String.length(v) <= 40
  defp trigger?("icon", v), do: is_binary(v) and String.length(v) <= 16
  defp trigger?("size", v), do: v in ~w(sm md lg)
  defp trigger?(_, _), do: false

  defp var?({k, v}), do: to_string(k) =~ @var and css?(v) and String.length(v) <= 200

  defp locale?({k, texts}) do
    to_string(k) =~ @locale and is_map(texts) and map_size(texts) <= 60 and
      Enum.all?(texts, fn {tk, tv} -> text?(to_string(tk), tv) end)
  end

  # `kinds` labels the feedback kinds: kind key → label
  defp text?("kinds", v),
    do: is_map(v) and map_size(v) <= 20 and Enum.all?(v, fn {_, l} -> label?(l, 40) end)

  defp text?(k, v), do: k =~ @text_key and label?(v, 300)

  defp label?(v, max), do: is_binary(v) and String.length(v) <= max

  defp css?(v), do: is_binary(v) and not (v =~ @css_bad)
end
