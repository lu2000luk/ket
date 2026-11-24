defmodule Mix.Tasks.Ket.Gen.Webhooks do
  @shortdoc "Writes the webhook event reference from Ket.Webhooks"
  @moduledoc """
  Writes `docs/reference/webhook-events.md` from the `Ket.Webhooks` event catalog (08 §3.3). Run after changing
  the catalog: `mix ket.gen.webhooks`. `Ket.Webhooks.SigningTest` fails when the committed file is stale.
  """
  use Mix.Task
  use Boundary, classify_to: Ket.Webhooks

  @impl true
  def run(_args) do
    Mix.Task.run("compile")

    for {path, text} <- outputs() do
      File.write!(path, text)
      Mix.shell().info("wrote #{Path.relative_to_cwd(path)}")
    end
  end

  @doc "`{absolute path, content}` of every generated file."
  def outputs,
    do: [
      {Path.join(Path.expand("..", File.cwd!()), "docs/reference/webhook-events.md"),
       Ket.Webhooks.reference_md()}
    ]
end
