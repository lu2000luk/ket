defmodule Ket.AI.Templates do
  @moduledoc """
  The shipped `custom` provider script templates (04 §4.1, §4.4, #84): `templates/ai-providers/<id>.ts` with
  `<id>.fixtures.json` (`ai_providers.simulate_convert` inputs and what they must produce), described by the
  `priv/ai/presets.json` preset whose `template` names them. Compiled in, like `Ket.AI.Presets`; the dashboard and
  agents read them through `ai_providers.templates`, deploy the source as a js script and create the provider with
  `preset` + `script_id`.
  """
  alias Ket.AI.Presets

  @dir Path.expand("../../../../templates/ai-providers", __DIR__)

  @presets Enum.filter(Presets.all(), &is_binary(&1["template"]))

  for p <- @presets do
    @external_resource Path.join(@dir, p["template"] <> ".ts")
    @external_resource Path.join(@dir, p["template"] <> ".fixtures.json")
  end

  @templates Enum.map(@presets, fn p ->
               id = p["template"]
               src = File.read!(Path.join(@dir, id <> ".ts"))

               fixtures =
                 @dir |> Path.join(id <> ".fixtures.json") |> File.read!() |> Jason.decode!()

               [_, slug] = Regex.run(~r/const SLUG = "([^"]+)"/, src)

               %{
                 "id" => id,
                 "name" => p["name"],
                 "preset" => p["id"],
                 "base_url" => p["base_url"],
                 "settings" => p["settings"] || %{},
                 "note" => p["note"],
                 "slug" => slug,
                 "secrets" => fixtures |> Map.get("secrets", %{}) |> Map.keys() |> Enum.sort(),
                 "source" => src,
                 "fixtures" => fixtures["cases"]
               }
             end)

  @doc "Every template (string keys): id, name, preset, base_url, settings, note, slug, secrets, source, fixtures."
  @spec all() :: [map()]
  def all, do: @templates
end
