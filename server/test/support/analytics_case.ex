defmodule Ket.AnalyticsCase do
  @moduledoc """
  The shared analytics suite (11 §8): a test module that reads or writes the analytics database uses this case
  instead of `ExUnit.Case` and runs once per analytics backend (ExUnit `parameterize`, `%{backend: name}` in the
  context). Each run sets the backend for its `setup_all` and test processes (`Ket.Analytics.put_backend/1`), so
  `Ket.QueryFixture.setup_db/0` and every compile and query use it.

      use Ket.AnalyticsCase                       # ExUnit.Case, async: false, every backend
      use Ket.AnalyticsCase, repo: true           # Ket.RepoCase instead (app DB too)
      use Ket.AnalyticsCase, backends: [:clickhouse]   # a module that only one backend can run

  Other options go to the case (`async: true`). Modules are tagged `:analytics`.

  Selecting backends: `mix test` runs every registered backend (`Ket.Analytics.names/0`); `mix test --only
  backend:duckdb` runs only that one (the module is tagged with it); `--exclude backend:clickhouse` drops one.
  The selection is read from the ExUnit configuration when the test file compiles.

  Result parity: `parity(result, key)` records a normalized result (insight `meta` dropped, integral floats to
  integers (`1.0` equals `1`), errors to their code) per test and call; the second backend to record the same call
  must equal the first, other floats within 1e-8 relative (as built #194: not a fixed number of digits, which
  flips at a rounding boundary; ClickHouse's `log` is a fast approximation, about 1e-10 relative). With one
  backend it only records.
  """
  use Boundary, check: [in: false, out: false]
  import ExUnit.Assertions

  @test_key :ket_analytics_case_test
  @store __MODULE__.Parity

  defmacro __using__(opts) do
    {repo?, opts} = Keyword.pop(opts, :repo, false)
    {only, opts} = Keyword.pop(opts, :backends)
    {params, tags} = plan(only)
    global? = not Keyword.get(opts, :async, false)

    opts =
      opts
      |> Keyword.put_new(:async, false)
      |> Keyword.put(:parameterize, Macro.escape(Enum.map(params, &%{backend: &1})))

    case_mod = if repo?, do: Ket.RepoCase, else: ExUnit.Case

    quote do
      use unquote(case_mod), unquote(opts)
      import Ket.AnalyticsCase, only: [parity: 1, parity: 2]

      @moduletag :analytics
      unquote_splicing(for tag <- tags, do: quote(do: @moduletag(unquote([tag]))))

      setup_all ctx, do: Ket.AnalyticsCase.__enter__(ctx, unquote(global?))
      setup ctx, do: Ket.AnalyticsCase.__enter__(ctx, unquote(global?))
    end
  end

  # R-25: Doris has no server in the tests; it is proven by its goldens and the wire-level fakes, not this suite
  @fakes_only [:doris]

  @doc "Registered backends that run the shared suite, ClickHouse first."
  def backends,
    do:
      Ket.Analytics.names()
      |> Enum.reject(&(&1 in @fakes_only))
      |> Enum.sort_by(&(&1 != :clickhouse))

  @doc """
  `{backends, module_tags}` for a module limited to `only` (nil: all), under the ExUnit `backend:` filters.
  The `backend` tag is set only when a filter needs it to match; a module none of whose backends is
  registered yet is skipped.
  """
  def plan(only, config \\ ExUnit.configuration()) do
    avail = if only, do: Enum.filter(backends(), &(&1 in only)), else: backends()
    inc = filter_values(config, :include)
    selected = select(avail, inc, filter_values(config, :exclude))
    planned(avail, selected, inc, only)
  end

  defp filter_values(config, key),
    do: for({:backend, v} <- Keyword.get(config, key, []), do: to_string(v))

  defp select(avail, [], exc), do: Enum.reject(avail, &(to_string(&1) in exc))
  defp select(avail, inc, _exc), do: Enum.filter(avail, &(to_string(&1) in inc))

  defp planned([], _, _, only),
    do: {[nil], skip: "none of #{inspect(only)} is a registered analytics backend"}

  # nothing selected: one parameter, tagged so that the filter which emptied the list drops the module
  defp planned([first | _], [], [], _), do: {[first], backend: first}
  defp planned([first | _], [], _inc, _), do: {[first], []}
  defp planned(_, selected, [], _), do: {selected, []}
  defp planned(_, [first | _] = selected, _inc, _), do: {selected, backend: first}

  @doc false
  # a module that is not async also sets the node's KET_ANALYTICS_DB for its run: processes it reaches without the
  # process override (a named GenServer the app started, like Ket.AI.Spend) use its backend too
  def __enter__(ctx, global? \\ false) do
    Ket.Analytics.put_backend(ctx.backend)
    if global?, do: put_global(ctx.backend)
    if ctx[:test], do: Process.put(@test_key, {ctx.module, ctx.test})
    :ok
  end

  defp put_global(nil), do: :ok

  defp put_global(backend) do
    boot = Application.get_env(:ket, :boot, [])

    if boot[:analytics_db] != backend do
      Application.put_env(:ket, :boot, Keyword.put(boot, :analytics_db, backend))
      ExUnit.Callbacks.on_exit(fn -> Application.put_env(:ket, :boot, boot) end)
    end

    :ok
  end

  @doc "The backend of the running test (or `setup_all`)."
  def backend, do: Ket.Analytics.name()

  @doc """
  Records `result` for result parity and returns it unchanged. `key` names the call (the AST is a good key);
  the n-th call with one key in one test compares with the n-th call of the other backends' run of that test.
  """
  def parity(result, key \\ :default) do
    case Process.get(@test_key) do
      nil ->
        result

      # a sampled read picks its users by a per-backend hash (11 §4.1): no parity by design
      _ when is_map(key) and is_map_key(key, "sampling") ->
        result

      {mod, test} ->
        n = Process.get({@test_key, key}, 0)
        Process.put({@test_key, key}, n + 1)
        compare({mod, test, key, n}, backend(), normalize(result))
        result
    end
  end

  @doc false
  def compare(id, backend, value) do
    case Agent.start(fn -> %{} end, name: @store) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    seen =
      Agent.get_and_update(@store, fn m ->
        case m do
          %{^id => {^backend, _}} -> {nil, Map.put(m, id, {backend, value})}
          %{^id => other} -> {other, m}
          _ -> {nil, Map.put(m, id, {backend, value})}
        end
      end)

    with {first, expected} <- seen do
      assert same?(value, expected),
             "#{backend} result differs from #{first} for #{inspect(elem(id, 2))} (call #{elem(id, 3)})" <>
               "\n#{first}: #{show(expected)}\n#{backend}: #{show(value)}"
    end
  end

  # equal, floats within 1e-8 relative (two engines' libm differ in the last bits; a fixed number of digits flips
  # at a rounding boundary)
  @doc false
  def same?(a, b) when is_float(a) and is_float(b),
    do: abs(a - b) <= 1.0e-8 * max(abs(a), abs(b))

  def same?(a, b) when is_list(a) and is_list(b),
    do: length(a) == length(b) and Enum.all?(Enum.zip(a, b), fn {x, y} -> same?(x, y) end)

  def same?(a, b) when is_tuple(a) and is_tuple(b),
    do: same?(Tuple.to_list(a), Tuple.to_list(b))

  def same?(%_{} = a, b), do: a == b

  def same?(a, b) when is_map(a) and is_map(b),
    do: Map.keys(a) == Map.keys(b) and Enum.all?(a, fn {k, v} -> same?(v, Map.fetch!(b, k)) end)

  def same?(a, b), do: a == b

  defp show(v), do: v |> inspect(limit: 60, printable_limit: 200) |> String.slice(0, 3000)

  @doc "The backend-independent part of a result."
  def normalize({:ok, %{meta: _} = m}), do: {:ok, normalize(Map.delete(m, :meta))}
  def normalize({:error, %{code: code}}), do: {:error, code}
  # one backend's UInt is another's DOUBLE; integral floats below 2^53 are exact as integers
  def normalize(f) when is_float(f) and f == trunc(f) and abs(f) < 9.0e15, do: trunc(f)
  def normalize(%_{} = s), do: s
  def normalize(m) when is_map(m), do: Map.new(m, fn {k, v} -> {k, normalize(v)} end)
  def normalize(l) when is_list(l), do: Enum.map(l, &normalize/1)

  def normalize(t) when is_tuple(t),
    do: t |> Tuple.to_list() |> Enum.map(&normalize/1) |> List.to_tuple()

  def normalize(x), do: x
end
