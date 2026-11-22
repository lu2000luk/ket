defmodule Ket.Experiments.Definition do
  @moduledoc """
  Checks and normalizes a metric definition (05 §8.2; string keys, defaults filled):

    * `conversion`: `event` (or `source`), `filters`, `window_hours` (168): y = 1 when the unit did the event;
    * `mean`: `event`, `agg` `"count"` | `"sum"` | `"avg"` (per-unit average of `property`: analyzed as the ratio
      Σproperty / Σcount per arm), `property` (sum/avg), `filters`, `window_hours` (168);
    * `ratio`: `numerator` and `denominator`, each `%{event, agg: "count" | "sum", property?, filters?}`,
      `window_hours` (null = until the analysis end): Σy / Σx per arm (delta method);
    * `funnel`: `steps` (2..10 of `%{event, filters?}`), `window_hours` (24): y = 1 when the unit completed every
      step in order within the window after exposure (ClickHouse `windowFunnel`);
    * `quantile`: `event`, `property`, `agg` `"sum"` (per-unit total), `quantile` (0 < q < 1, 0.5), `window_hours`
      (168): the quantile of the per-unit values (gbstats `quantile_unit`).

  `filters` are insight filters (`Ket.Query.Ast.Filter`: event, user, group and cohort scopes, at most 20 per
  definition part). As built: KEX `where` predicates need the KEX→SQL compiler (not built), so metrics take insight
  filters instead.
  """
  alias Ket.Error
  alias Ket.Query.{Filter, Limits, Prop}

  @kinds ~w(conversion mean ratio funnel quantile)
  @event ~r/\A[^\x00-\x1f]{1,200}\z/
  @max_filters 20
  @max_window 24 * 366

  @doc "Normalized definition for a metric `kind`."
  @spec check(String.t() | atom, term) :: {:ok, map} | {:error, Error.t()}
  def check(kind, d) when is_atom(kind) and not is_nil(kind), do: check(Atom.to_string(kind), d)

  def check(kind, %{} = d) when kind in @kinds do
    d = stringify(d)

    with :ok <- same_kind(kind, d["kind"]),
         {:ok, out} <- part(kind, d),
         {:ok, w} <- window(d, default_window(kind)) do
      {:ok, out |> Map.put("kind", kind) |> Map.put("window_hours", w)}
    end
  end

  def check(kind, _d) when kind in @kinds, do: bad("definition must be an object")
  def check(_kind, _d), do: bad("kind must be one of #{Enum.join(@kinds, ", ")}")

  defp same_kind(_kind, nil), do: :ok
  defp same_kind(kind, kind), do: :ok

  defp same_kind(kind, other),
    do: bad("definition kind #{inspect(other)} differs from kind #{kind}")

  defp default_window("funnel"), do: 24
  defp default_window("ratio"), do: nil
  defp default_window(_), do: 168

  defp part("conversion", d), do: event(d)

  defp part("mean", d) do
    with {:ok, e} <- event(d),
         {:ok, agg} <- agg(d["agg"] || "count", ~w(count sum avg)),
         {:ok, prop} <- property(agg, d["property"]) do
      {:ok, e |> Map.put("agg", agg) |> put_some("property", prop)}
    end
  end

  defp part("ratio", d) do
    with {:ok, n} <- side(d["numerator"], "numerator"),
         {:ok, dn} <- side(d["denominator"], "denominator"),
         do: {:ok, %{"numerator" => n, "denominator" => dn}}
  end

  defp part("funnel", %{"steps" => steps}) when is_list(steps) and length(steps) in 2..10 do
    steps
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {s, i}, {:ok, acc} ->
      case event(stringify(s)) do
        {:ok, e} -> {:cont, {:ok, acc ++ [e]}}
        {:error, e} -> {:halt, {:error, %{e | message: "steps[#{i}]: " <> e.message}}}
      end
    end)
    |> case do
      {:ok, steps} -> {:ok, %{"steps" => steps}}
      error -> error
    end
  end

  defp part("funnel", _d), do: bad("a funnel needs 2..10 steps")

  defp part("quantile", d) do
    q = d["quantile"] || 0.5

    with {:ok, e} <- event(d),
         {:ok, prop} <- property("sum", d["property"]),
         :ok <-
           if(is_number(q) and q > 0 and q < 1, do: :ok, else: bad("quantile must be in (0, 1)")) do
      {:ok, Map.merge(e, %{"property" => prop, "agg" => "sum", "quantile" => q * 1.0})}
    end
  end

  defp side(%{} = s, name) do
    s = stringify(s)

    with {:ok, e} <- event(s),
         {:ok, agg} <- agg(s["agg"] || "count", ~w(count sum)),
         {:ok, prop} <- property(agg, s["property"]) do
      {:ok, e |> Map.put("agg", agg) |> put_some("property", prop)}
    else
      {:error, e} -> {:error, %{e | message: "#{name}: " <> e.message}}
    end
  end

  defp side(_, name), do: bad("ratio needs a #{name} object")

  defp event(d) do
    ev = d["event"] || d["source"]

    if is_binary(ev) and Regex.match?(@event, ev) do
      with {:ok, f} <- filters(d["filters"]), do: {:ok, %{"event" => ev, "filters" => f}}
    else
      bad("event must be a 1..200 char name")
    end
  end

  defp agg(a, allowed),
    do:
      if(a in allowed, do: {:ok, a}, else: bad("agg must be one of #{Enum.join(allowed, ", ")}"))

  defp property("count", _), do: {:ok, nil}

  defp property(_agg, p) when is_binary(p) do
    case Prop.resolve("event", p) do
      {:ok, _} -> {:ok, p}
      {:error, _} -> bad("invalid property #{inspect(String.slice(p, 0, 64))}")
    end
  end

  defp property(agg, _), do: bad("agg #{agg} needs a property")

  defp filters(nil), do: {:ok, []}

  defp filters(fs) when is_list(fs) and length(fs) <= @max_filters do
    Enum.reduce_while(fs, {:ok, []}, fn f, {:ok, acc} ->
      case filter(f) do
        {:ok, f} -> {:cont, {:ok, acc ++ [f]}}
        error -> {:halt, error}
      end
    end)
  end

  defp filters(_), do: bad("filters must be a list of at most #{@max_filters} insight filters")

  defp filter(f) do
    with {:ok, cast} <- cast_filter(f),
         {:ok, checked} <- Filter.check(cast, Limits.defaults()) do
      {:ok, checked |> Map.from_struct() |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)}
    end
  end

  defp cast_filter(%{} = f) do
    case OpenApiSpex.cast_value(stringify(f), Ket.Query.Ast.Filter.schema()) do
      {:ok, cast} -> {:ok, cast}
      {:error, _} -> bad("invalid filter #{inspect(f, limit: 5)}")
    end
  end

  defp cast_filter(_), do: bad("a filter must be an object")

  @doc "The stored filters (string-keyed maps) as checked `Ket.Query.Ast.Filter` structs for `Ket.Query.Filter.sql/3`."
  @spec filter_structs([map]) :: [struct]
  def filter_structs(fs),
    do:
      Enum.map(fs || [], fn f ->
        struct(Ket.Query.Ast.Filter, Map.new(f, fn {k, v} -> {String.to_existing_atom(k), v} end))
      end)

  defp window(d, default) do
    case Map.fetch(d, "window_hours") do
      :error -> {:ok, default}
      {:ok, nil} -> {:ok, nil}
      {:ok, w} when is_integer(w) and w >= 1 and w <= @max_window -> {:ok, w}
      _ -> bad("window_hours must be 1..#{@max_window} or null")
    end
  end

  @doc """
  The stats engine's metric type for a normalized definition: `"binomial"` (conversion, funnel), `"mean"`,
  `"ratio"` (ratio, mean with agg avg), `"quantile_unit"`.
  """
  @spec stats_type(map) :: String.t()
  def stats_type(%{"kind" => k}) when k in ["conversion", "funnel"], do: "binomial"
  def stats_type(%{"kind" => "mean", "agg" => "avg"}), do: "ratio"
  def stats_type(%{"kind" => "mean"}), do: "mean"
  def stats_type(%{"kind" => "ratio"}), do: "ratio"
  def stats_type(%{"kind" => "quantile"}), do: "quantile_unit"

  defp stringify(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), stringify(v)} end)
  defp stringify(l) when is_list(l), do: Enum.map(l, &stringify/1)
  defp stringify(v), do: v

  defp put_some(m, _k, nil), do: m
  defp put_some(m, k, v), do: Map.put(m, k, v)

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}
end
