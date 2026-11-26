defmodule Ket.Test.Golden do
  @moduledoc """
  Golden SQL per dialect (11 §8): `check!/3` compares compiled statements with
  `test/support/golden/<dialect>/<group>/<key>.sql`, where `key` hashes the compile input, so every compile a test
  makes has its own file. `KET_GOLDEN_UPDATE=1` writes the files instead (review reads the diff). The ClickHouse
  goldens were recorded before #191 moved the compilers behind `Ket.Analytics`: equal files prove the refactor
  changed no SQL.
  """
  use Boundary, check: [in: false, out: false]
  import ExUnit.Assertions

  @root Path.expand("golden", __DIR__)

  @doc "Asserts (or, with `KET_GOLDEN_UPDATE=1`, records) the SQL and params of `compiled` for `input`."
  def check!(group, input, compiled, dialect \\ "clickhouse") do
    path = Path.join([@root, dialect, group, key(input) <> ".sql"])
    text = render(List.wrap(compiled))

    if System.get_env("KET_GOLDEN_UPDATE") == "1" do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    else
      assert File.exists?(path),
             "no golden #{path}: run with KET_GOLDEN_UPDATE=1 and review the diff"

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

  defp render(list) do
    Enum.map_join(list, "\n-- next statement\n", fn c ->
      params =
        c.params |> Enum.sort() |> Enum.map_join("\n", fn {k, v} -> "-- #{k} = #{inspect(v)}" end)

      settings =
        Enum.map_join(c.settings || [], "\n", fn {k, v} -> "-- setting #{k} = #{inspect(v)}" end)

      Enum.join([c.sql, params, settings], "\n") <> "\n"
    end)
  end
end
