defmodule Mix.Tasks.Ket.Gen.Hooks do
  @shortdoc "Writes hooks.json and the hook reference from Ket.Scripts.HookCatalog"
  @moduledoc """
  Writes `packages/script-types/hooks.json` and `docs/reference/hooks.md` from `Ket.Scripts.HookCatalog`
  (03 §6.1). Run after changing the catalog: `mix ket.gen.hooks`. `Ket.Scripts.HookCatalogTest` fails when the
  committed files are stale.
  """
  use Mix.Task
  use Boundary, classify_to: Ket.Scripts

  alias Ket.Scripts.HookCatalog

  @impl true
  def run(_args) do
    Mix.Task.run("compile")

    for {path, text} <- outputs() do
      File.write!(path, text)
      Mix.shell().info("wrote #{Path.relative_to_cwd(path)}")
    end
  end

  @doc "`{absolute path, content}` of every generated file."
  def outputs do
    root = Path.expand("..", File.cwd!())

    [
      {Path.join(root, "packages/script-types/hooks.json"), HookCatalog.hooks_json()},
      {Path.join(root, "docs/reference/hooks.md"), HookCatalog.reference_md()}
    ]
  end
end
