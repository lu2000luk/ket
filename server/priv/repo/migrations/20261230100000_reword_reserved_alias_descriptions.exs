defmodule Ket.Repo.Migrations.RewordReservedAliasDescriptions do
  use Ecto.Migration

  # Reserved aliases stored before this keep their old built-in description, which cited plan sections; replace
  # only the untouched built-in text (Ket.AI.Aliases @reserved), never a description a member wrote.
  @rewords [
    {"default", "The project's default model: requests without a model use it (04 §2.2).",
     "Used by requests that name no model."},
    {"ket.agent.smart",
     "The dashboard agent's Smart mode (07 §5.2, OD-66). Unmapped, the first connected provider's default (Anthropic, OpenAI, Gemini, then OpenRouter).",
     "The agent's Smart mode; unmapped, the first connected provider's default model (Anthropic, OpenAI, Gemini, then OpenRouter)."},
    {"ket.agent.fast",
     "The dashboard agent's Fast mode (07 §5.2, OD-66). Unmapped, the first connected provider's default.",
     "The agent's Fast mode; unmapped, the first connected provider's default model."},
    {"ket.agent.small",
     "Ket's background prose model: run titles, summaries, sub-runs (07 §5.2). Unmapped, Anthropic's Haiku or else the Fast default.",
     "Writes the agent's run titles and summaries; unmapped, Anthropic's Haiku or else the Fast mode's model."},
    {"ket.decider",
     "Ket's decision model for smartDecide and ket.auto (04 §7.5). Unmapped, it uses the cheapest catalog model with json_schema among the environment's providers.",
     "Makes smartDecide and ket.auto choices; unmapped, the cheapest model with structured output among this environment's providers."},
    {"ket.judge",
     "Ket's judge: the satisfaction judge (04 §13.3, used only when an admin sets judge_sample above 0) and llm_judge evaluators (§15.3). Unmapped, evals use ket.decider's targets and the satisfaction judge the cheapest catalog chat model with json_schema among the environment's providers.",
     "Scores satisfaction samples and LLM-judge evaluators; unmapped, the cheapest model with structured output."}
  ]

  def up, do: for({slug, old, new} <- @rewords, do: execute(sql(slug, old, new)))
  def down, do: for({slug, old, new} <- @rewords, do: execute(sql(slug, new, old)))

  defp sql(slug, from, to),
    do:
      "UPDATE ai_model_aliases SET description = #{q(to)} WHERE slug = #{q(slug)} AND description = #{q(from)}"

  defp q(s), do: "'" <> String.replace(s, "'", "''") <> "'"
end
