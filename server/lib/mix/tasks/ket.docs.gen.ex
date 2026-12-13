defmodule Mix.Tasks.Ket.Docs.Gen do
  @shortdoc "Writes the generated references and the docs site's reference data under docs/reference"
  @moduledoc """
  Writes `docs/reference/api/**` and `docs/reference/mcp/**` from `server/priv/openapi/ket.json` and the Op
  registry (`Ket.MCP.Reference`, 08 §4.3) and deletes pages there that no longer have an operation or toolset;
  `docs/reference/data/{mcp,config}.json`, `env-vars.md`, `errors.md` and `permissions.md`
  (`Ket.MCP.ReferenceData`, 30 §5.2); and runs `mix ket.gen.webhooks` (`webhook-events.md` and
  `data/webhook-events.json`). Run after changing an Op, a config var, an error code, a permission or the OpenAPI
  document: `mix ket.docs.gen`. The script API reference is `pnpm docs:gen` (repo root), the `bill.toml` tables
  `pnpm --filter @ket/setup-cli docs:gen`. `Ket.MCP.ReferenceTest` fails when the files are stale.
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

    Mix.shell().info("wrote #{length(outputs)} reference files, removed #{length(stale)} stale")
    Mix.Task.run("ket.gen.webhooks")
  end
end
