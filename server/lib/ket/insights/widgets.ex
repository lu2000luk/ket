defmodule Ket.Insights.Widgets do
  @moduledoc """
  The closed widget catalog (15 §5.1): the built-in blocks a dashboard or view `widget` tile may draw. Each entry
  has a `key`, its `area`, the default size (`w` twelfths, `h` rows), the permissions a viewer needs (any one of
  them) and a `config` schema. The dashboard draws each widget from the Ops its permissions guard; a tile whose
  permissions the viewer lacks is left out of the view they get (`Ket.Insights.Views`).

  As built (owner item 3o): the Overview's widgets. The other areas' widgets of 15 §5.1 join with their views.
  """

  alias Ket.Error

  # KPI metric → the permission its data needs
  @kpis %{"events" => "events:read", "ai_requests" => "ai:read", "ai_spend" => "ai:read"}
  @kpi_keys @kpis |> Map.keys() |> Enum.sort()

  @widgets [
    %{
      key: "kpi_strip",
      area: "overview",
      w: 12,
      h: 5,
      config: %{"metrics" => {:subset, @kpi_keys}}
    },
    %{
      key: "kpi",
      area: "overview",
      w: 3,
      h: 2,
      config: %{"metric" => {:enum, @kpi_keys}},
      required: ["metric"]
    },
    %{
      key: "events.top",
      area: "events",
      w: 6,
      h: 4,
      permissions: ["events:read"],
      config: %{"limit" => {:int, 1, 50}}
    },
    %{
      key: "issues.top_unresolved",
      area: "issues",
      w: 6,
      h: 4,
      permissions: ["issues:read"],
      config: %{"limit" => {:int, 1, 20}}
    },
    %{
      key: "audit.recent",
      area: "activity",
      w: 12,
      h: 4,
      permissions: ["audit:read"],
      config: %{"limit" => {:int, 1, 50}}
    }
  ]
  @by_key Map.new(@widgets, &{&1.key, &1})

  @doc "Every widget with its config as a JSON schema and the permissions it needs (any one of them)."
  @spec all() :: [map]
  def all,
    do:
      Enum.map(@widgets, fn w ->
        w
        |> Map.take([:key, :area, :w, :h])
        |> Map.merge(%{
          permissions: permissions(w.key, %{}),
          config: Map.put(schema(w.config), "required", w[:required] || [])
        })
      end)

  @doc "Whether `key` names a widget and `config` fits its schema."
  @spec check(term, term) :: :ok | {:error, Error.t()}
  def check(key, config) do
    case @by_key[key] do
      nil ->
        bad("widget is one of #{Enum.map_join(@widgets, ", ", & &1.key)}")

      w when is_map(config) ->
        check_config(w, config)

      _ ->
        bad("a widget config is an object")
    end
  end

  @doc """
  The permissions a viewer needs for widget `key` with `config`: any one of them (a KPI strip shows the KPIs the
  viewer may read). `[]` for an unknown widget.
  """
  @spec permissions(String.t(), map) :: [String.t()]
  def permissions("kpi_strip", config),
    do: (config["metrics"] || @kpi_keys) |> Enum.map(&@kpis[&1]) |> Enum.uniq()

  def permissions("kpi", %{"metric" => m}) when is_map_key(@kpis, m), do: [@kpis[m]]
  def permissions("kpi", _config), do: Enum.uniq(Map.values(@kpis))
  def permissions(key, _config), do: get_in(@by_key, [key, :permissions]) || []

  defp check_config(w, config) do
    case Enum.reject(w[:required] || [], &Map.has_key?(config, &1)) do
      [] -> Enum.find_value(config, :ok, fn {k, v} -> field(w.config[k], k, v) end)
      missing -> bad("this widget needs config #{Enum.join(missing, ", ")}")
    end
  end

  defp field(nil, k, _v), do: bad("this widget has no config #{k}")

  defp field({:int, lo, hi}, _k, v) when is_integer(v) and v >= lo and v <= hi, do: nil
  defp field({:int, lo, hi}, k, _v), do: bad("#{k} is an integer from #{lo} to #{hi}")

  defp field({:enum, list}, k, v), do: if(v in list, do: nil, else: one_of(k, list))

  defp field({:subset, list}, k, v) do
    if is_list(v) and v != [] and Enum.uniq(v) == v and Enum.all?(v, &(&1 in list)),
      do: nil,
      else: bad("#{k} lists distinct values of #{Enum.join(list, ", ")}")
  end

  defp one_of(k, list), do: bad("#{k} is one of #{Enum.join(list, ", ")}")

  defp schema(config),
    do: %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => Map.new(config, fn {k, spec} -> {k, prop(spec)} end)
    }

  defp prop({:int, lo, hi}), do: %{"type" => "integer", "minimum" => lo, "maximum" => hi}
  defp prop({:enum, list}), do: %{"type" => "string", "enum" => list}

  defp prop({:subset, list}),
    do: %{
      "type" => "array",
      "items" => %{"type" => "string", "enum" => list},
      "minItems" => 1,
      "uniqueItems" => true
    }

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}
end
