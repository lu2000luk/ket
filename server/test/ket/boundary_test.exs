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
end
