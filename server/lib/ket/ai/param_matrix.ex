defmodule Ket.AI.ParamMatrix do
  @moduledoc """
  The parameter support matrix (04 §5.3, ADR-34) from `priv/ai/param_matrix.json`: per apiType, ordered rows of model
  patterns whose flags merge over the defaults (later rows win). `flags/2` is what the translator (and later script
  `setParams`, `ai.complete`, `smartDecide`) consults to drop sampling params, clamp efforts and refuse forced
  `tool_choice`. `markdown/0` renders `docs/reference/ai-parameters.md` (`mix ket.gen.ai_params`), so the docs page
  and the translator read the same data.

  Flags: `sampling` (the params of `sampling_params/0` the model accepts), `effort_levels` (subset of `efforts/0`;
  empty: no effort knob; all of them: unknown, passed through), `default_effort` (what the model uses when the
  request sets none, `nil` when unknown), `thinking_required`, `budget_tokens` (Anthropic `budget_tokens` / Gemini `thinkingBudget`),
  `forced_tool_choice`, `mid_conversation_system`, `audio_input`, `video_input`, `file_input` (with the catalog's
  `audio` / `video` / `pdf` capabilities the per-target checks of 04 §25.5), `thought_signatures` (Gemini 3 function-call
  turns), `default_max_tokens` (`non_stream` / `stream`), `max_output`.

  As built (Milestone D): the catalog (#75) does not exist yet, so the JSON is maintained by hand from provider docs;
  shortcut: when `Ket.AI.Catalog` lands, it generates this file from its per-model capability flags.
  """
  alias Ket.AI.Translate
  alias Ket.Error

  @path Path.expand("../../../priv/ai/param_matrix.json", __DIR__)
  @external_resource @path
  @data @path |> File.read!() |> Jason.decode!()
  @defaults @data["defaults"]
  @api_types [:anthropic, :google, :openai, :openrouter]
  @rows Map.new(@api_types, &{&1, Map.get(@data["api_types"], Atom.to_string(&1), [])})
  @efforts [:none, :minimal, :low, :medium, :high, :xhigh, :max]
  @effort_strings Map.new(@efforts, &{Atom.to_string(&1), &1})
  @budgets for e <- @efforts,
               v = @data["effort_budget_tokens"][Atom.to_string(e)],
               into: %{},
               do: {e, v}
  @sampling [
    :temperature,
    :top_p,
    :top_k,
    :stop,
    :seed,
    :presence_penalty,
    :frequency_penalty,
    :logprobs,
    :top_logprobs
  ]

  @type flags :: %{
          sampling: [atom()],
          effort_levels: [atom()],
          default_effort: atom() | nil,
          thinking_required: boolean(),
          budget_tokens: boolean(),
          forced_tool_choice: boolean(),
          mid_conversation_system: boolean(),
          audio_input: boolean(),
          video_input: boolean(),
          file_input: boolean(),
          thought_signatures: boolean(),
          default_max_tokens: %{non_stream: pos_integer(), stream: pos_integer()},
          max_output: pos_integer() | nil
        }

  @doc "The canonical reasoning efforts, lowest first."
  @spec efforts() :: [atom()]
  def efforts, do: @efforts

  @doc "An effort atom from its wire string, or `:error` (never creates atoms)."
  @spec effort(term()) :: {:ok, atom()} | :error
  def effort(s) when is_binary(s), do: Map.fetch(@effort_strings, s)
  def effort(_), do: :error

  @doc "The sampling params the matrix knows, in the IR's `sampling` keys."
  @spec sampling_params() :: [atom()]
  def sampling_params, do: @sampling

  @doc "Thinking-token budget equivalent of an effort (Anthropic `budget_tokens`, Gemini `thinkingBudget`)."
  @spec budget(atom()) :: pos_integer() | nil
  def budget(effort), do: Map.get(@budgets, effort)

  @doc "The effort whose budget is nearest to `tokens`."
  @spec effort_for_budget(non_neg_integer()) :: atom()
  def effort_for_budget(tokens) do
    {effort, _} = Enum.min_by(@budgets, fn {_, b} -> abs(b - tokens) end)
    effort
  end

  @doc "Effective flags of `model` behind a provider of `api_type`."
  @spec flags(atom(), String.t() | nil) :: flags()
  def flags(api_type, model) do
    model = model || ""

    @rows
    |> Map.get(api_type, [])
    |> Enum.filter(&matches?(&1["match"], model))
    |> Enum.reduce(@defaults, &Map.merge(&2, &1["flags"]))
    |> to_flags()
  end

  @doc """
  `flags/2` with the catalog row's `effort_levels` / `default_effort` (`catalog`, the row's data, may be nil) over
  the matrix's when the row sets them (04 §5.3: catalog first, then the matrix, then any level passed through).
  """
  @spec flags(atom(), String.t() | nil, map() | nil) :: flags()
  def flags(api_type, model, catalog) do
    f = flags(api_type, model)
    c = if is_map(catalog), do: catalog, else: %{}

    f =
      case Enum.flat_map(List.wrap(c["effort_levels"]), &List.wrap(Map.get(@effort_strings, &1))) do
        [] -> f
        l -> %{f | effort_levels: l}
      end

    case Map.fetch(@effort_strings, c["default_effort"] || "") do
      {:ok, d} -> %{f | default_effort: d}
      :error -> f
    end
  end

  @doc "The effort levels of `model` (`flags/3`): empty is no effort knob, all of `efforts/0` unknown."
  @spec levels(atom(), String.t() | nil, map() | nil) :: [atom()]
  def levels(api_type, model, catalog), do: flags(api_type, model, catalog).effort_levels

  # where a passthrough body of each format carries its effort (Gemini bodies are forwarded as raw bytes)
  @effort_paths %{
    oa_chat: ["reasoning_effort"],
    oa_resp: ["reasoning", "effort"],
    an_msg: ["output_config", "effort"]
  }

  @doc """
  Checks the effort of a passthrough `body` of `format` against `levels` (04 §5.3): `{:ok, body, nil}` when it is
  listed (or absent, unknown, or `levels` is empty or all of `efforts/0`), `{:ok, body, "reasoning_effort=<level>"}`
  set to the nearest listed level, or under `strict` (`ket-translation: strict-params`) `{:error, invalid_input}`.
  """
  @spec check_body(map(), atom(), [atom()], boolean(), String.t()) ::
          {:ok, map(), String.t() | nil} | {:error, Error.t()}
  def check_body(body, format, levels, strict, model) do
    path = Map.get(@effort_paths, format)

    with [_ | _] <- path,
         {:ok, e} <- effort(dig(body, path)),
         false <- levels == [] or e in levels do
      c = clamp_effort(e, levels)

      if strict,
        do: {:error, effort_error(e, levels, model)},
        else: {:ok, put_in(body, path, Atom.to_string(c)), "reasoning_effort=#{c}"}
    else
      _ -> {:ok, body, nil}
    end
  end

  defp dig(v, []), do: v
  defp dig(%{} = m, [k | rest]), do: dig(Map.get(m, k), rest)
  defp dig(_v, _path), do: nil

  @doc "The strict-params refusal of effort `e` on `model`, which takes `levels`."
  @spec effort_error(atom(), [atom()], String.t()) :: Error.t()
  def effort_error(e, levels, model),
    do:
      Error.new(
        :invalid_input,
        "reasoning effort #{e} is not supported by #{model} (it takes #{Enum.join(levels, ", ")}); " <>
          "without strict-params Ket sends #{clamp_effort(e, levels)}"
      )

  defp matches?("*", _model), do: true

  defp matches?(pattern, model) do
    if String.ends_with?(pattern, "*"),
      do: String.starts_with?(model, String.trim_trailing(pattern, "*")),
      else: pattern == model
  end

  defp to_flags(m) do
    %{
      sampling: Enum.flat_map(m["sampling"], &known(&1, @sampling)),
      effort_levels: Enum.flat_map(m["effort_levels"], &known(&1, @efforts)),
      default_effort: Map.get(@effort_strings, m["default_effort"] || ""),
      thinking_required: m["thinking_required"] == true,
      budget_tokens: m["budget_tokens"] == true,
      forced_tool_choice: m["forced_tool_choice"] != false,
      mid_conversation_system: m["mid_conversation_system"] != false,
      audio_input: m["audio_input"] != false,
      video_input: m["video_input"] == true,
      file_input: m["file_input"] != false,
      thought_signatures: m["thought_signatures"] == true,
      default_max_tokens: %{
        non_stream: m["default_max_tokens"]["non_stream"],
        stream: m["default_max_tokens"]["stream"]
      },
      max_output: m["max_output"]
    }
  end

  defp known(s, atoms), do: Enum.filter(atoms, &(Atom.to_string(&1) == s))

  @doc """
  Clamps an effort to `levels` (04 §5.3): kept when listed, else the nearest listed level (ties go up), so a level
  below the lowest becomes the lowest and one above the highest the highest. `nil` when `levels` is empty.
  """
  @spec clamp_effort(atom(), [atom()]) :: atom() | nil
  def clamp_effort(_effort, []), do: nil

  def clamp_effort(effort, levels) do
    if effort in levels do
      effort
    else
      i = rank(effort)
      Enum.min_by(levels, fn l -> {abs(rank(l) - i), -rank(l)} end)
    end
  end

  defp rank(e), do: Enum.find_index(@efforts, &(&1 == e)) || 0

  # --- docs ---------------------------------------------------------------------------------------------------------

  @doc "The deterministic `docs/reference/ai-parameters.md` text."
  @spec markdown() :: String.t()
  def markdown do
    rows =
      for {type, list} <- Enum.sort(@rows), row <- list do
        f = flags(type, pattern_model(row["match"]))

        "| `#{type}` | `#{row["match"]}` | #{join(f.sampling)} | #{levels_cell(f.effort_levels)} | " <>
          "#{join(List.wrap(f.default_effort))} | " <>
          "#{yn(f.thinking_required)} | #{yn(f.budget_tokens)} | #{yn(f.forced_tool_choice)} | " <>
          "#{yn(f.mid_conversation_system)} | #{yn(f.audio_input)} | #{yn(f.video_input)} | " <>
          "#{yn(f.file_input)} | #{f.max_output || "—"} | " <>
          "#{row["note"] || ""} |"
      end

    caps =
      for {feature, cells} <- Translate.capabilities() do
        "| #{feature} | " <>
          Enum.map_join([:oa_chat, :oa_resp, :an_msg, :gm_gen], " | ", &cell(cells[&1])) <> " |"
      end

    """
    # AI parameter support

    Generated by `mix ket.gen.ai_params` from `server/priv/ai/param_matrix.json` and
    `Ket.AI.Translate.capabilities/0` (plan: 04 §5.3, §5.4). Do not edit by hand; a test fails when this file is stale.

    ## Translation behaviour

    Ket translates a request only when the target does not serve the client's format natively (04 §5.1). The
    `ket-translation` request header picks the mode: `strict` (default), `lenient` (default for `ket.auto`, OD-64)
    or `strict-params`.

    - Sampling params the target model does not accept are **dropped** and listed in `x-ket-dropped-params`; with
      `strict-params` (or `provider.require_parameters: true`) the request fails with `400 unsupported_feature`
      instead. OpenRouter targets get `provider.require_parameters` forwarded.
    - Reasoning efforts are **clamped** to the nearest level the model lists (`x-ket-clamped-params:
      reasoning_effort=low`), translated or passed through; with `strict-params` an effort the model does not list
      is `400 invalid_input` instead. A catalog row's `effort_levels` / `default_effort` replace the ones below.
      Disabling thinking on a model that requires it becomes its lowest effort. On models without levels, efforts
      map to thinking-token budgets (#{budgets_text()}) and budgets map to the nearest effort. "any" passes every
      level through.
    - A forced `tool_choice` on a model that rejects it is `400 unsupported_feature` in `strict`; in `lenient` it
      becomes `auto` with `strict: true` tools and `x-ket-clamped-params: tool_choice=auto`.
    - Lossy features (cells marked "no" below) are `400 unsupported_feature` unless the mode is `lenient`, which
      drops them with a `ket-warning`. Cells marked "warn" are translated with a `ket-warning`.
    - Audio, video and document parts are checked per target: the egress format, the Audio / Video / File input
      columns below and the catalog row's `audio` / `video` / `pdf` capabilities (unchecked for a model the catalog
      does not list). A part the target cannot take is a lossy feature; in `lenient` mode base64 documents are first
      parsed to text by the `file-parser` plugin (`pdf-text`), which a strict request can ask for explicitly.

    ## Feature support by egress format

    | Feature | OpenAI Chat | OpenAI Responses | Anthropic Messages | Gemini |
    |---|---|---|---|---|
    #{Enum.join(caps, "\n")}

    ## Parameters by model

    Later rows override earlier ones for models they match.

    | apiType | Model | Sampling params | Effort levels | Default effort | Thinking required | Budget tokens | Forced tool_choice | Mid-conversation system | Audio input | Video input | File input | Max output | Note |
    |---|---|---|---|---|---|---|---|---|---|---|---|---|---|
    #{Enum.join(rows, "\n")}
    """
  end

  defp pattern_model("*"), do: ""
  defp pattern_model(p), do: String.trim_trailing(p, "*")

  defp levels_cell(l), do: if(l == @efforts, do: "any", else: join(l))

  defp join([]), do: "—"
  defp join(atoms), do: Enum.map_join(atoms, ", ", &"`#{&1}`")

  defp yn(true), do: "yes"
  defp yn(false), do: "no"

  defp cell(:yes), do: "yes"
  defp cell(:warn), do: "warn"
  defp cell(:no), do: "no"
  defp cell(nil), do: "—"

  defp budgets_text,
    do:
      @efforts
      |> Enum.filter(&Map.has_key?(@budgets, &1))
      |> Enum.map_join(", ", &"`#{&1}` #{@budgets[&1]}")
end
