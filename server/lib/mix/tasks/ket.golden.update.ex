defmodule Mix.Tasks.Ket.Golden.Update do
  @shortdoc "Rewrites the golden SQL of every analytics dialect"
  @moduledoc """
  Rewrites `test/support/golden/<dialect>/` (11 §8): runs the tests tagged `:golden` (the `*_compile_test` files
  and `Ket.Analytics.CHGoldenTest`) with `KET_GOLDEN_UPDATE=1`, so every compile writes its SQL, params and
  settings for each registered backend's dialect. Review reads the diff.

      mix ket.golden.update                 # every golden test; after a green run, .sql files of the
                                          # registered dialects it did not rewrite are removed
      mix ket.golden.update test/ket/query/funnels_compile_test.exs   # only these files, nothing removed

  Runs in the test environment (`preferred_envs` in `mix.exs`).
  """
  use Mix.Task
  use Boundary, classify_to: Ket.Analytics

  @root "test/support/golden"

  @impl true
  def run(args) do
    System.put_env("KET_GOLDEN_UPDATE", "1")
    {_, files, _} = OptionParser.parse(args, strict: [])

    started = System.os_time(:second)
    # --raise: a failing run stops here, before anything is removed
    Mix.Task.run("test", ["--raise", "--only", "golden" | args])

    # a full run rewrites every file it still makes, so what it did not touch is stale
    if files == [], do: remove_stale(started)
  end

  defp remove_stale(started) do
    for name <- Ket.Analytics.names(),
        path <- Path.wildcard(Path.join([@root, to_string(name), "**", "*.sql"])),
        File.stat!(path, time: :posix).mtime < started,
        do: File.rm!(path)
  end
end
