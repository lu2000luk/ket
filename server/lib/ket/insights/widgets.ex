defmodule Ket.Insights.Widgets do
  @moduledoc """
  The closed widget catalog (15 §5.1): the built-in blocks a dashboard or view `widget` tile may draw. Each entry
  has a `key`, its `area`, the default size (`w` twelfths, `h` rows), the permissions a viewer needs (any one of
  them) and a `config` schema. The dashboard draws each widget from the Ops its permissions guard; a tile whose
  permissions the viewer lacks is left out of the view they get (`Ket.Insights.Views`).

  As built (#283): the v1 catalog of 15 §5.1, plus KPIs `regressions`, `experiments_running`,
  `experiments_significant` and `guardrail_breaches` for the area bands. The dashboard draws the widgets it knows
  (#285) and leaves the rest out of its add-tile list.
  """

  alias Ket.Error
  alias Ket.Query.Attribution

  # KPI metric → the permission its data needs (web and revenue figures come from insights:read Ops)
  @kpis %{
    "events" => "events:read",
    "active_users" => "insights:read",
    "pageviews" => "insights:read",
    "visitors" => "insights:read",
    "sessions" => "insights:read",
    "bounce_rate" => "insights:read",
    "session_duration" => "insights:read",
    "ai_requests" => "ai:read",
    "ai_spend" => "ai:read",
    "ai_tokens" => "ai:read",
    "ai_cache_hit" => "ai:read",
    "ai_latency_p95" => "ai:read",
    "ai_error_rate" => "ai:read",
    "crash_free_users" => "releases:read",
    "crash_free_sessions" => "releases:read",
    "open_issues" => "issues:read",
    "new_issues" => "issues:read",
    "regressions" => "issues:read",
    "feedback_score" => "feedback:read",
    "feedback_count" => "feedback:read",
    "experiments_running" => "experiments:read",
    "experiments_significant" => "experiments:read",
    "guardrail_breaches" => "experiments:read",
    "mrr" => "insights:read",
    "arr" => "insights:read",
    "churn" => "insights:read"
  }
  @kpi_keys @kpis |> Map.keys() |> Enum.sort()
  @limit {:int, 1, 50}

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
      key: "onboarding.checklist",
      area: "overview",
      w: 12,
      h: 3,
      permissions: ["projects:read"],
      config: %{}
    },
    %{
      key: "events.top",
      area: "events",
      w: 6,
      h: 4,
      permissions: ["events:read"],
      config: %{"limit" => @limit}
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
      key: "releases.health",
      area: "releases",
      w: 12,
      h: 3,
      permissions: ["releases:read"],
      config: %{"limit" => {:int, 1, 20}}
    },
    %{
      key: "audit.recent",
      area: "activity",
      w: 12,
      h: 4,
      permissions: ["audit:read"],
      config: %{"limit" => @limit}
    },
    %{key: "web.pages", area: "web", w: 6, h: 4, config: %{"limit" => @limit}},
    %{
      key: "web.entry_exit",
      area: "web",
      w: 6,
      h: 4,
      config: %{"by" => {:enum, ~w(entry exit)}, "limit" => @limit}
    },
    %{
      key: "web.sources",
      area: "web",
      w: 6,
      h: 4,
      config: %{"by" => {:enum, ~w(referrers channels utm)}, "limit" => @limit}
    },
    %{
      key: "web.devices",
      area: "web",
      w: 6,
      h: 4,
      config: %{"by" => {:enum, ~w(device browser os)}, "limit" => @limit}
    },
    %{
      key: "web.locations",
      area: "web",
      w: 6,
      h: 4,
      config: %{"by" => {:enum, ~w(country region city)}, "limit" => @limit}
    },
    %{key: "web.vitals", area: "web", w: 6, h: 4, config: %{}},
    %{key: "web.goals", area: "web", w: 12, h: 3, config: %{"limit" => @limit}},
    %{key: "web.live", area: "web", w: 12, h: 2, config: %{}},
    %{
      key: "ai.spend_by",
      area: "ai",
      w: 6,
      h: 4,
      permissions: ["ai:read"],
      config: %{"by" => {:enum, ~w(alias model provider key user app)}, "limit" => @limit},
      required: ["by"]
    },
    %{key: "ai.spend_windows", area: "ai", w: 12, h: 2, permissions: ["ai:read"], config: %{}},
    %{
      key: "ai.errors_by_provider",
      area: "ai",
      w: 6,
      h: 4,
      permissions: ["ai:read"],
      config: %{"limit" => @limit}
    },
    %{key: "ai.latency", area: "ai", w: 6, h: 4, permissions: ["ai:read"], config: %{}},
    %{
      key: "ai.top_models",
      area: "ai",
      w: 6,
      h: 4,
      permissions: ["ai:read"],
      config: %{"limit" => @limit}
    },
    %{
      key: "feedback.sentiment",
      area: "feedback",
      w: 6,
      h: 2,
      permissions: ["feedback:read"],
      config: %{}
    },
    %{
      key: "feedback.recent",
      area: "feedback",
      w: 6,
      h: 4,
      permissions: ["feedback:read"],
      config: %{"limit" => {:int, 1, 20}}
    },
    %{
      key: "experiments.running",
      area: "experiments",
      w: 6,
      h: 2,
      permissions: ["experiments:read"],
      config: %{"limit" => {:int, 1, 20}}
    },
    %{
      key: "flags.recent_changes",
      area: "flags",
      w: 6,
      h: 2,
      permissions: ["flags:read"],
      config: %{"limit" => {:int, 1, 20}}
    },
    %{
      key: "flags.stale",
      area: "flags",
      w: 6,
      h: 2,
      permissions: ["flags:read"],
      config: %{"limit" => {:int, 1, 20}}
    },
    %{key: "revenue.movements", area: "revenue", w: 12, h: 4, config: %{"limit" => @limit}},
    # insight source ad_spend (22 §10.3, #423): ROAS and cost per conversion from ad_spend.report
    %{
      key: "ad_spend.roas",
      area: "marketing",
      w: 12,
      h: 4,
      permissions: ["ad_spend:read"],
      config: %{
        "group_by" => {:enum, ~w(channel platform source campaign)},
        "model" => {:enum, Attribution.models()},
        "limit" => @limit
      }
    },
    # numbers other tools keep (12 §8, §10.1): imported_metrics.query
    %{key: "cap.overview", area: "web", w: 12, h: 2, config: %{}},
    %{key: "cap.countries", area: "web", w: 6, h: 4, config: %{"limit" => @limit}},
    %{key: "uptime.monitors", area: "reliability", w: 6, h: 4, config: %{"limit" => @limit}}
  ]
  # web and revenue widgets read insights:read Ops (insights.web, revenue.query)
  @widgets Enum.map(@widgets, &Map.put_new(&1, :permissions, ["insights:read"]))
  @by_key Map.new(@widgets, &{&1.key, &1})

  @doc "Every KPI metric key."
  @spec kpis() :: [String.t()]
  def kpis, do: @kpi_keys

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
