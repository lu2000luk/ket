defmodule Mix.Tasks.Ket.Gen.AiParams do
  @shortdoc "Writes docs/reference/ai-parameters.md from the AI parameter matrix"
  @moduledoc """
  Writes `docs/reference/ai-parameters.md` from `server/priv/ai/param_matrix.json` and
  `Ket.AI.Translate.capabilities/0` (04 §5.3). Run after changing either: `mix ket.gen.ai_params`.
  `Ket.AI.TranslateTest` fails when the committed page is stale.
  """
  use Mix.Task
  use Boundary, classify_to: Ket.AI

  alias Ket.AI.ParamMatrix

  @impl true
  def run(_args) do
    Mix.Task.run("compile")
    {path, text} = output()
    File.write!(path, text)
    Mix.shell().info("wrote #{Path.relative_to_cwd(path)}")
  end

  @doc "`{absolute path, content}` of the generated page."
  def output,
    do: {Path.expand("../docs/reference/ai-parameters.md", File.cwd!()), ParamMatrix.markdown()}
end
