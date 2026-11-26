defmodule Ket.Test.Golden do
  @moduledoc """
  Golden SQL per dialect (11 §8): `check!/3` compares compiled statements with
  `test/support/golden/<dialect>/<group>/<key>.sql`, where `key` hashes the compile input, so every compile a test
  makes has its own file. Given a function, it compiles once per analytics backend (`Ket.Analytics.names/0`,
  each under `Ket.Analytics.with_backend/2`) and checks that dialect's file; the ClickHouse result is returned.
  `mix ket.golden.update` (or `KET_GOLDEN_UPDATE=1`) writes the files instead and review reads the diff. The
  ClickHouse goldens were recorded before #191 moved the compilers behind `Ket.Analytics`: equal files prove the
  refactor changed no SQL.
  """
  use Boundary, check: [in: false, out: false]
  import ExUnit.Assertions

  alias Ket.Analytics.Dialect
  alias Ket.Analytics.Doris.Compat

  @root Path.expand("golden", __DIR__)

  @doc "The golden root directory."
  def root, do: @root

  @doc "The dialects goldens are kept for: every registered backend, ClickHouse first."
  def dialects,
    do: Ket.Analytics.names() |> Enum.sort_by(&(&1 != :clickhouse)) |> Enum.map(&to_string/1)

  @doc """
  Asserts (or records) the SQL and params for `input`. `compiled` is a compile result (`[%Compiled{}]`, checked as
  ClickHouse) or a zero-arity function run once per dialect; a function's ClickHouse result is returned.
  """
  def check!(group, input, compiled, dialect \\ "clickhouse")

  def check!(group, input, fun, dialect) when is_function(fun, 0) do
    unless dialect == "clickhouse",
      do: raise(ArgumentError, "a compile function is checked for every dialect, not #{dialect}")

    results =
      for d <- dialects() do
        out = Ket.Analytics.with_backend(String.to_existing_atom(d), fun)
        check!(group, input, out, d)
      end

    hd(results)
  end

  def check!(group, input, compiled, dialect) do
    path = Path.join([@root, dialect, group, key(input) <> ".sql"])
    text = render(compiled, dialect_module(dialect))

    if System.get_env("KET_GOLDEN_UPDATE") == "1" do
      # ClickHouse compiles everything: an error there is a regression, never a golden
      if dialect == "clickhouse" and match?({:error, _}, compiled),
        do: flunk("ClickHouse refused #{group} #{inspect(input)}: #{text}")

      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    else
      assert File.exists?(path),
             "no golden #{path}: run mix ket.golden.update and review the diff"

      assert File.read!(path) == text, "SQL differs from golden #{path}"
    end

    compiled
  end

  @doc "Asserts (or records) `text` as the golden file `<dialect>/<group>/<name>` (DDL goldens, 11 §8)."
  def text!(dialect, group, name, text) do
    path = Path.join([@root, dialect, group, name])

    if System.get_env("KET_GOLDEN_UPDATE") == "1" do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    else
      assert File.exists?(path),
             "no golden #{path}: run with KET_GOLDEN_UPDATE=1 and review the diff"

      assert File.read!(path) == text, "text differs from golden #{path}"
    end

    text
  end

  defp key(input),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(input, [:deterministic]))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

  # the SQL as the backend runs it: Doris rewrites the compilers' ClickHouse forms (`Dialect.rewrite/2`, #197)
  defp dialect_module(dialect),
    do: Ket.Analytics.with_backend(String.to_existing_atom(dialect), &Ket.Analytics.dialect/0)

  # a dialect may refuse a construct (a missing capability): the golden pins the error instead
  defp render({:ok, list}, d), do: render(list, d)
  defp render({:ok, list, _}, d), do: render(list, d)
  defp render({:ok, list, _, _}, d), do: render(list, d)
  defp render({:error, %{code: code, message: m}}, _d), do: "-- error #{code}: #{m}\n"

  defp render(list, d) do
    list
    |> List.wrap()
    |> Enum.map_join("\n-- next statement\n", fn c ->
      sql = IO.iodata_to_binary(Dialect.rewrite(d, c.sql))

      # a ClickHouse function the Doris rewrite has no equivalent for: Doris refuses the statement
      missing =
        if d == Dialect.Doris,
          do:
            Enum.map(
              Compat.unsupported(sql),
              &"-- no Doris equivalent: #{&1}\n"
            ),
          else: []

      params =
        c.params |> Enum.sort() |> Enum.map_join("\n", fn {k, v} -> "-- #{k} = #{inspect(v)}" end)

      settings =
        Enum.map_join(c.settings || [], "\n", fn {k, v} -> "-- setting #{k} = #{inspect(v)}" end)

      Enum.join(missing, "") <> Enum.join([sql, params, settings], "\n") <> "\n"
    end)
  end
end
