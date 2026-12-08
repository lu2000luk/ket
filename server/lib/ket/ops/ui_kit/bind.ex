defmodule Ket.Ops.UiKit.Bind do
  @moduledoc "Op `ui_kit.bind` (19 §11.1, §14): which item serves a UI slot of an env."
  alias Ket.Ops.UiKit.View
  alias Ket.UiKit
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitBindInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        slot: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 160,
          description:
            "consent_banner, feedback_widget, crash_dialog, survey, survey:<survey id or key>, survey_kit, " <>
              "survey_kit:<survey>, in_app, in_app:<message key>"
        },
        item: View.item_ref(),
        variants: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "A/B: {experiment: <exp_ id or key> | flag: <key>, map: {<variant>: <item variant key> | null}}"
        }
      },
      required: [:env_id, :slot, :item],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ui_kit.bind",
    summary: "Bind a UI slot to a UI Kit item",
    description: """
    Makes a UI Kit item serve a slot of the env: consent_banner, feedback_widget, crash_dialog, survey (the env's
    default survey template), survey:<survey> (one survey), survey_kit and survey_kit:<survey> (input kits), in_app
    and in_app:<message key>. The item's kind must match the slot. The env serves the version its deployed commit
    holds (none deployed: the built-in UI shows). variants maps the variants of an experiment or a multivariate
    flag to the item's variant keys (null = base files). Replaces the slot's binding; audited; waits for approval
    where the env's require_approval lists ui:deploy.
    """,
    permission: "ui:deploy",
    scope: :environment,
    input: Input,
    output: View.Binding,
    http: {:put, "/api/v1/environments/:env_id/ui-kit/bindings"},
    risk: :write,
    toolset: :ui_kit,
    confirm: :production,
    approval: true,
    examples: [
      %{
        input: %{env_id: View.ids().env, slot: "consent_banner", item: "ui/consent_banner/soft"},
        output: View.binding_example(),
        note: "a custom banner"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env = opts[:target].env
    variants = input.variants && stringify(input.variants)

    with {:ok, b, old} <- UiKit.bind(env, actor.id, input.slot, input.item, variants) do
      {:ok, item} = UiKit.get(env.project_id, b.item_id)

      {:ok, View.render_binding(b, item),
       %{
         slot: [old && old.slot, b.slot],
         item_id: [old && old.item_id, b.item_id],
         variants: [old && old.variants, b.variants]
       }}
    end
  end

  defp stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), stringify(v)} end)
  defp stringify(l) when is_list(l), do: Enum.map(l, &stringify/1)
  defp stringify(v), do: v
end

defmodule Ket.Ops.UiKit.Unbind do
  @moduledoc "Op `ui_kit.unbind` (19 §11.1, §14): a slot back to the built-in UI."
  alias Ket.Ops.UiKit.View
  alias Ket.UiKit
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitUnbindInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        slot: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 160,
          description: "a bound slot as ui_kit.bindings lists it"
        }
      },
      required: [:env_id, :slot],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ui_kit.unbind",
    summary: "Unbind a UI slot",
    description: """
    Removes a slot's binding (as ui_kit.bindings lists it, e.g. consent_banner or survey:srv_…): the env shows Ket's
    built-in UI there again. Returns the removed binding; audited; waits for approval where the env's
    require_approval lists ui:deploy.
    """,
    permission: "ui:deploy",
    scope: :environment,
    input: Input,
    output: View.Binding,
    http: {:delete, "/api/v1/environments/:env_id/ui-kit/bindings/:slot"},
    risk: :write,
    toolset: :ui_kit,
    confirm: :production,
    approval: true,
    examples: [
      %{
        input: %{env_id: View.ids().env, slot: "consent_banner"},
        output: View.binding_example(),
        note: "back to the built-in banner"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env = opts[:target].env

    with {:ok, b} <- UiKit.unbind(env.id, input.slot) do
      item =
        case UiKit.get(env.project_id, b.item_id) do
          {:ok, i} -> i
          _ -> nil
        end

      {:ok, View.render_binding(b, item), %{slot: [b.slot, nil], item_id: [b.item_id, nil]}}
    end
  end
end

defmodule Ket.Ops.UiKit.Stats do
  @moduledoc "Op `ui_kit.stats` (19 §14): shows, actions, dismissals and failures of custom UIs."
  alias Ket.Error
  alias Ket.Insights.SQL
  alias Ket.Ops.SQL.Common
  alias Ket.Ops.UiKit.View
  alias OpenApiSpex.Schema

  @day_ms 86_400_000
  @max_span_ms 400 * @day_ms
  @id ~r/\A(uik|uiv)_[0-9a-z]{26}\z/

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitStatsInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        item_id: %Schema{type: :string, description: "only this `uik_` item"},
        from: %Schema{type: :string, format: :"date-time", description: "default 7 days ago"},
        to: %Schema{type: :string, format: :"date-time", description: "default now"}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitStatsOutput",
      type: :object,
      properties: %{
        rows: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              item_id: %Schema{type: :string},
              version_id: %Schema{type: :string},
              variant: %Schema{type: :string, description: "\"\" = base files"},
              shown: %Schema{type: :integer},
              actions: %Schema{type: :integer},
              dismissed: %Schema{type: :integer},
              failed: %Schema{type: :integer},
              failures: %Schema{
                type: :object,
                additionalProperties: %Schema{type: :integer},
                description: "failure count per reason"
              },
              load_ms: %Schema{type: :number, nullable: true, description: "mean load time"}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ui_kit.stats",
    summary: "Usage of custom UIs",
    description: """
    Per UI Kit item, version and variant over a window (default the last 7 days, at most 400): how often it was
    shown ($ui_shown), acted on ($ui_action), dismissed ($ui_dismissed) and failed ($ui_failed, with counts per
    reason, after which the built-in UI showed), and the mean load time ($ui_load_ms of $ui_shown). item_id keeps
    one item.
    """,
    permission: "ui:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ui-kit/stats"},
    risk: :read,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{env_id: View.ids().env},
        output: %{
          rows: [
            %{
              item_id: View.ids().uik,
              version_id: View.ids().uiv,
              variant: "",
              shown: 120,
              actions: 84,
              dismissed: 30,
              failed: 1,
              failures: %{"sri" => 1},
              load_ms: 42.5
            }
          ]
        },
        note: "one item"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    to =
      if input.to,
        do: DateTime.to_unix(input.to, :millisecond),
        else: System.os_time(:millisecond)

    from = if input.from, do: DateTime.to_unix(input.from, :millisecond), else: to - 7 * @day_ms

    cond do
      to <= from or to - from > @max_span_ms ->
        {:error, Error.new(:invalid_input, "the range must be positive and at most 400 days")}

      input.item_id != nil and not Regex.match?(@id, input.item_id) ->
        {:error, Error.new(:invalid_input, "item_id must be a uik_ id", %{field: "item_id"})}

      true ->
        query(actor, opts, input.item_id, from, to)
    end
  end

  # KetQL (translated per analytics backend), run as the env's own database user
  defp query(actor, opts, item, from, to) do
    only = if item, do: "AND properties.$ui_id = {item:String}", else: ""

    sql = """
    SELECT properties.$ui_id AS item_id, properties.$ui_version AS version_id,
      coalesce(properties.$ui_variant, '') AS variant, event, coalesce(properties.$ui_reason, '') AS reason,
      count() AS n, avg(toFloat64OrNull(toString(properties.$ui_load_ms))) AS load_ms
    FROM events
    WHERE event IN ('$ui_shown', '$ui_action', '$ui_dismissed', '$ui_failed')
      AND timestamp >= fromUnixTimestamp64Milli({from:Int64}) AND timestamp < fromUnixTimestamp64Milli({to:Int64})
      #{only}
    GROUP BY item_id, version_id, variant, event, reason
    ORDER BY item_id, version_id, variant, event, reason
    LIMIT 10000
    """

    params = %{"from" => from, "to" => to, "item" => item || ""}

    case SQL.run(%{query: sql, params: params}, Common.opts(actor, opts)) do
      {:ok, %{rows: rows}} -> {:ok, %{rows: fold(rows)}}
      {:error, _} = e -> e
    end
  end

  defp fold(rows) do
    rows
    |> Enum.group_by(fn [i, v, var | _] -> {to_string(i), to_string(v), to_string(var)} end)
    |> Enum.sort()
    |> Enum.map(fn {{i, v, var}, rs} ->
      count = fn ev ->
        rs |> Enum.filter(&(Enum.at(&1, 3) == ev)) |> Enum.sum_by(&num(Enum.at(&1, 5)))
      end

      failed = Enum.filter(rs, &(Enum.at(&1, 3) == "$ui_failed"))
      shown = Enum.find(rs, &(Enum.at(&1, 3) == "$ui_shown"))

      %{
        item_id: i,
        version_id: v,
        variant: var,
        shown: count.("$ui_shown"),
        actions: count.("$ui_action"),
        dismissed: count.("$ui_dismissed"),
        failed: count.("$ui_failed"),
        failures: Map.new(failed, &{to_string(Enum.at(&1, 4)), num(Enum.at(&1, 5))}),
        load_ms: shown && float(Enum.at(shown, 6))
      }
    end)
  end

  defp num(n) when is_integer(n), do: n
  defp num(n) when is_binary(n), do: String.to_integer(n)
  defp num(n) when is_float(n), do: trunc(n)
  defp num(_), do: 0

  defp float(nil), do: nil
  defp float(n) when is_number(n), do: n / 1

  defp float(n) when is_binary(n) do
    case Float.parse(n) do
      {f, _} -> f
      :error -> nil
    end
  end
end
