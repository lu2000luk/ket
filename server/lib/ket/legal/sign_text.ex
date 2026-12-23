defmodule Ket.Legal.SignText do
  @moduledoc """
  The words signers read (22 §14): signing and verification pages, emails, the consent disclosure and the certificate
  of completion, one JSON file per language in `priv/legal/signing`. A locale without a file reads English.
  """

  @dir Path.expand("../../../priv/legal/signing", __DIR__)
  @texts for path <- Path.wildcard(Path.join(@dir, "*.json")),
             into: %{},
             do: {Path.basename(path, ".json"), path |> File.read!() |> Jason.decode!()}

  for path <- Path.wildcard(Path.join(@dir, "*.json")), do: @external_resource(path)

  @doc "The languages, English first."
  def locales, do: ["en" | @texts |> Map.keys() |> List.delete("en") |> Enum.sort()]

  @doc "The language of the first of `wanted` (locale tags, any case) there is, else `en`."
  @spec locale([String.t() | nil] | String.t() | nil) :: String.t()
  def locale(wanted) do
    wanted
    |> List.wrap()
    |> Enum.find_value("en", fn tag ->
      base = tag && tag |> String.downcase() |> String.split("-") |> hd()
      if Map.has_key?(@texts, base), do: base
    end)
  end

  @doc "Text `key` with its `{name}` places filled from `vars` (plain text: escape it for HTML)."
  @spec t(String.t(), String.t(), map()) :: String.t()
  def t(locale, key, vars \\ %{}),
    do: @texts |> Map.fetch!(locale(locale)) |> Map.fetch!(key) |> fill(vars)

  @doc "`text` with its `{name}` places filled in one pass: a value never becomes a place itself."
  @spec fill(String.t(), map()) :: String.t()
  def fill(text, vars),
    do: Regex.replace(~r/\{(\w+)\}/, text, fn all, k -> to_string(Map.get(vars, k, all)) end)

  @doc "A time as signers read it, always UTC."
  @spec at(DateTime.t() | nil) :: String.t()
  def at(nil), do: ""
  def at(t), do: Calendar.strftime(t, "%Y-%m-%d %H:%M UTC")
end
