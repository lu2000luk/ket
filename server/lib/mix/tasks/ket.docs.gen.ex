defmodule Mix.Tasks.Ket.Docs.Gen do
  @shortdoc "Writes the generated REST and MCP references under docs/reference"
  @moduledoc """
  Writes `docs/reference/api/**` and `docs/reference/mcp/**` from `server/priv/openapi/ket.json` and the Op
  registry (`Ket.MCP.Reference`, 08 §4.3) and deletes pages there that no longer have an operation or toolset.
  Run after changing an Op or regenerating the OpenAPI document: `mix ket.docs.gen`. The script API reference is
  `node scripts/docs/gen-script-ref.mjs` (repo root). `Ket.MCP.ReferenceTest` fails when the pages are stale.
  """
  use Mix.Task
  use Boundary, classify_to: Ket.MCP

  alias Ket.MCP.Reference

  @impl true
  def run(_args) do
    Mix.Task.run("compile")
    root = Path.expand("..", File.cwd!())
    outputs = Reference.outputs(root)
    keep = MapSet.new(outputs, &elem(&1, 0))

    for {rel, text} <- outputs do
      path = Path.join(root, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end

    stale =
      for dir <- Reference.dirs(),
          abs <- Path.wildcard(Path.join([root, dir, "**/*.md"])),
          not MapSet.member?(keep, Path.relative_to(abs, root)) do
        File.rm!(abs)
        abs
      end

    Mix.shell().info("wrote #{length(outputs)} reference pages, removed #{length(stale)} stale")
  end
end
