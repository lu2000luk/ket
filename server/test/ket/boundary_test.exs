defmodule Ket.BoundaryTest do
  # Compiles a throwaway project with the same boundary compiler to prove a cross-context call fails the build.
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  test "a call into a context that is not a declared dep fails compilation", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Fixture.MixProject do
      use Mix.Project

      def project do
        [
          app: :fixture,
          version: "0.0.0",
          compilers: [:boundary] ++ Mix.compilers(),
          deps: [{:boundary, path: #{inspect(Mix.Project.deps_paths()[:boundary])}}]
        ]
      end
    end
    """)

    File.mkdir_p!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "lib/fixture.ex"), """
    defmodule Fixture.A do
      use Boundary, deps: [], exports: []
      def call, do: Fixture.B.hello()
    end

    defmodule Fixture.B do
      use Boundary, deps: [], exports: []
      def hello, do: :hi
    end
    """)

    {out, status} =
      System.cmd("mix", ["compile", "--warnings-as-errors"], cd: dir, stderr_to_stdout: true)

    assert status != 0, out
    assert out =~ "forbidden reference to Fixture.B"
  end

  # 11 §3.1: the ClickHouse connection boundary is internal to Ket.Analytics; a context going around the seam fails
  test "a context that names the analytics backend's connection module fails compilation", %{
    tmp_dir: dir
  } do
    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Fixture.MixProject do
      use Mix.Project

      def project do
        [
          app: :fixture,
          version: "0.0.0",
          compilers: [:boundary] ++ Mix.compilers(),
          deps: [{:boundary, path: #{inspect(Mix.Project.deps_paths()[:boundary])}}]
        ]
      end
    end
    """)

    File.mkdir_p!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "lib/fixture.ex"), """
    defmodule Fixture.CH do
      use Boundary, deps: [], exports: []
      def query, do: :rows
    end

    defmodule Fixture.Analytics do
      use Boundary, deps: [Fixture.CH], exports: []
      def query, do: Fixture.CH.query()
    end

    defmodule Fixture.Users do
      use Boundary, deps: [Fixture.Analytics], exports: []
      def ok, do: Fixture.Analytics.query()
      def around, do: Fixture.CH.query()
    end
    """)

    {out, status} =
      System.cmd("mix", ["compile", "--warnings-as-errors"], cd: dir, stderr_to_stdout: true)

    assert status != 0, out
    assert out =~ "forbidden reference to Fixture.CH"
    refute out =~ "forbidden reference to Fixture.Analytics"
  end

  # loads every module: slow on a cold, busy machine
  @tag timeout: 300_000
  test "only Ket.Analytics lists Ket.CH in its deps, and Ket.CH exports nothing" do
    {:ok, mods} = :application.get_key(:ket, :modules)

    users =
      for m <- mods,
          Code.ensure_loaded?(m),
          [%{opts: opts}] <- [Keyword.get(m.__info__(:attributes), Boundary, [])],
          opts[:classify_to] == nil,
          dep <- List.wrap(opts[:deps]),
          match?({Ket.CH, _}, dep) or dep == Ket.CH,
          do: m

    assert users == [Ket.Analytics]
    assert [%{opts: opts}] = Keyword.get(Ket.CH.__info__(:attributes), Boundary)
    assert opts[:exports] == []
  end
end
