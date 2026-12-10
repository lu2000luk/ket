defmodule Ket.Insights.Templates do
  @moduledoc """
  Shipped dashboard templates (21 §7, #410): `priv/dashboard_templates/<key>.json`, each `{name, description,
  category, params: [{name, label, default, source?}], variables, live?, tiles}`. `create/4` makes a normal
  dashboard of one: its tiles as shipped (checked like any dashboard's) and its `params` in the dashboard's
  `variables.params`, which the tiles' `${param}` placeholders read when they run, so a template's service or page
  stays editable afterwards. The KRM boards (26 §16.3, #558, category `nodes`) add a param `source` (kept in
  `variables.param_sources`: `$monitor` and `$label` variables) and `live: {step, window_s}` (created live).
  """

  alias Ket.Error
  alias Ket.Insights.Dashboards

  @dir Path.expand("../../../priv/dashboard_templates", __DIR__)
  @files @dir |> Path.join("*.json") |> Path.wildcard() |> Enum.sort()
  for f <- @files, do: @external_resource(f)
  @external_resource @dir

  @templates (for f <- @files do
                t = f |> File.read!() |> Jason.decode!()
                Map.put(t, "key", Path.basename(f, ".json"))
              end)
  @by_key Map.new(@templates, &{&1["key"], &1})

  @doc "Every template: `%{key, name, description, category, params, variables, tiles}` (string keys), by key."
  @spec list() :: [map()]
  def list, do: @templates

  @doc "Template `key`, or `not_found`."
  @spec get(String.t()) :: {:ok, map()} | {:error, Error.t()}
  def get(key) do
    case @by_key[key] do
      nil -> {:error, Error.new(:not_found, "dashboard template #{inspect(key)} not found")}
      t -> {:ok, t}
    end
  end

  @doc """
  Creates a dashboard in `project_id` from template `key`. `attrs`: `params` (values of the template's params,
  unknown names refused; left out: the template's defaults), `name`, `private`/`owner_id` and `icon` as
  `Ket.Insights.Dashboards.create/3` takes them.
  """
  @spec create(String.t(), String.t(), map(), String.t() | nil) ::
          {:ok, Dashboards.t()} | {:error, Error.t()}
  def create(project_id, key, attrs, created_by) do
    with {:ok, t} <- get(key),
         {:ok, params} <- params(t, attrs[:params] || %{}) do
      vars = Map.put(t["variables"] || %{}, "params", params)
      sources = for p <- t["params"], p["source"], into: %{}, do: {p["name"], source(p)}
      vars = if sources == %{}, do: vars, else: Map.put(vars, "param_sources", sources)

      dashboard =
        attrs
        |> Map.drop([:params])
        |> Map.merge(%{
          name: blank(attrs[:name]) || t["name"],
          description: t["description"],
          tiles: t["tiles"],
          variables: vars
        })
        |> Map.merge(live(t["live"]))

      Dashboards.create(project_id, dashboard, created_by)
    end
  end

  # the param's label travels as the picker's title
  defp source(%{"label" => l, "source" => src}) when is_binary(l), do: Map.put(src, "title", l)
  defp source(%{"source" => src}), do: src

  defp params(t, given) when is_map(given) do
    given = Map.new(given, fn {k, v} -> {to_string(k), v} end)
    names = Enum.map(t["params"], & &1["name"])

    case Map.keys(given) -- names do
      [] ->
        {:ok,
         Map.new(t["params"], &{&1["name"], value(Map.get(given, &1["name"], &1["default"]))})}

      unknown ->
        {:error,
         Error.new(
           :invalid_input,
           "unknown template params #{Enum.join(unknown, ", ")} (#{Enum.join(names, ", ")})"
         )}
    end
  end

  defp params(_t, _given), do: {:error, Error.new(:invalid_input, "params is an object")}

  defp value(v) when is_binary(v), do: String.slice(v, 0, 1024)
  defp value(v) when is_number(v) or is_boolean(v), do: to_string(v)
  defp value(_v), do: ""

  defp live(%{"step" => step, "window_s" => window}),
    do: %{live: true, live_step: step, live_window_s: window}

  defp live(_), do: %{}

  defp blank(s) when is_binary(s), do: if(String.trim(s) == "", do: nil, else: s)
  defp blank(_), do: nil
end
