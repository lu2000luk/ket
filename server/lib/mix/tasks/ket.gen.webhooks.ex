defmodule Mix.Tasks.Ket.Gen.Webhooks do
  @shortdoc "Writes the webhook event reference from Ket.Webhooks"
  @moduledoc """
  Writes `docs/reference/webhook-events.md` and the docs site's `docs/reference/data/webhook-events.json` from the
  `Ket.Webhooks` event catalog (08 §3.3, 30 §5.2). Run after changing the catalog: `mix ket.gen.webhooks` (also run
  by `mix ket.docs.gen`). `Ket.Webhooks.SigningTest` fails when a committed file is stale.
  """
  use Mix.Task
  use Boundary, classify_to: Ket.Webhooks

  @impl true
  def run(_args) do
    Mix.Task.run("compile")

    for {path, text} <- outputs() do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
      Mix.shell().info("wrote #{Path.relative_to_cwd(path)}")
    end
  end

  @doc "`{absolute path, content}` of every generated file."
  def outputs do
    root = Path.expand("..", File.cwd!())

    [
      {Path.join(root, "docs/reference/webhook-events.md"), Ket.Webhooks.reference_md()},
      {Path.join(root, "docs/reference/data/webhook-events.json"), Ket.Webhooks.reference_json()}
    ]
  end
end
