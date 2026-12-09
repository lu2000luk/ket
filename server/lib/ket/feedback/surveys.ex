defmodule Ket.Feedback.Surveys do
  @moduledoc """
  Surveys (06 §3.5, Ops `surveys.*`): project definitions (`Ket.Feedback.Survey`) with per-environment state and
  targeting (`Ket.Feedback.SurveyState`), delivery through `/f/v1/evaluate` (`include: ["surveys"]`), responses
  (`ket.feedback` items with `source = "survey"`, checked by `response/3`) and results with NPS, CSAT and CES math.

  Questions (1..20, string keys): `id` (`^[a-z][a-z0-9_]{0,31}$`, unique), `type` (`nps` 0..10, `csat` 1..5, `ces`
  1..7, `rating` 1..`scale` (2..10, default 5), `single_choice`, `multi_choice` (`choices`: 2..20 `{value, label}`),
  `open_text`), `prompt` (1..500 chars), `required` (default false), optional `low_label` / `high_label` (≤ 60) and,
  on `rating` and `csat` questions, `sentiment_options` (the option schema and validation of
  `Ket.Feedback.Sentiment`), which win over the env's options for that question (06 §3.6 precedence).

  Optional per type: `other` (choice questions: an "Other" choice, value `"other"`, whose typed text is answered
  under `"<id>.other"`), `none` (multi_choice: an exclusive "None of these", value `"none"`), `display`
  (`rating`: `"numbers"` default or `"stars"`), `placeholder` (`open_text`, ≤ 100 chars) and `logic`: at most 10
  rules `{if, value?, goto}` checked in order after the question is answered; the first that holds jumps to `goto`
  (a later question's id, forward only, or `"end"`). `if`: `answered` / `skipped` on any type, `eq` `neq` `lt`
  `lte` `gt` `gte` with a score on the question's scale, `is` / `is_not` with one of its choice values (a
  multi_choice `is` means "includes"). `path/2` walks the rules; questions off the respondent's path are not
  required and their answers are dropped.

  Custom input types (19 §9.2, #376): `type` `custom:<name>` (a UI Kit kit's `custom` entry) with `value_schema` (the
  kit's, a `Ket.Flags.Schema` subset schema, copied in by the surveys Ops) and `settings` (an object, ≤ 8 KB). An
  answer is validated against `value_schema` on submit (`invalid_input`, reason `answer_invalid`); its logic takes
  `answered` / `skipped`; results count answers by value when there are at most 50 distinct ones.

  `ui` (19 §9.2): `%{"template" => uik_… | nil, "kit" => uik_… | nil}`, the survey's own UI Kit template and kit (the
  surveys Ops check the items); nil leaves the env's `survey` / `survey_kit` bindings in charge.

  Test responses (`surveys.submit_test`, the dashboard's "Take test survey"): `metadata.test = true`, accepted in
  any state, left out of `results/3` unless `include_test`, never mark the user answered nor emit
  `$survey_response`. Only that Op sets the flag: a client's `metadata.test` is dropped.

  Targeting (state `targeting`): `when`, a KEX boolean (`Ket.Flags.Expr`, the 05 §3.5 variables: properties,
  cohorts via `inCohort`, device, geo, app), and `percentage` 0..100 (default 100), hashed on the user's `usr_` id
  with the survey id as salt (`Ket.Flags.Hash.bucket/3`). The context is the flag evaluation context
  (`Ket.Flags.Snapshot.context/3`: a verified caller's profile props, cohorts and User Store are filled).

  Frequency: at most one survey per user every `survey_cooldown_days` (feedback setting, default 14), through the
  reserved User Store key `$survey_last_shown` (unix ms, written when a survey is served); a user who answered a
  survey (`$survey.<srv_id>`, written by the after-write job) is not asked it again.
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.Error
  alias Ket.Feedback.{Entry, Imports, Sentiment, Settings, Survey, SurveyState}
  alias Ket.Flags.{Expr, Hash, KIR, Schema, Snapshot}
  alias Ket.Flags.KIR.Eval
  alias Ket.{Repo, UserKV}

  @types ~w(nps csat ces rating single_choice multi_choice open_text)
  @scored ~w(nps csat ces rating)
  @choice ~w(single_choice multi_choice)
  @extras ~w(other none display placeholder)
  @compare ~w(eq neq lt lte gt gte)
  @max_rules 10
  @max_other 500
  @id ~r/\A[a-z][a-z0-9_]{0,31}\z/
  @custom ~r/\Acustom:[a-z0-9][a-z0-9_-]{0,63}\z/
  @uik ~r/\Auik_[0-9a-z]{26}\z/
  @max_custom_bytes 8_192
  @key ~r/\A[a-z][a-z0-9_-]{0,63}\z/
  @last_shown "$survey_last_shown"
  @day_ms 86_400_000
  @max_open_text 2_000
  @max_rows 100_000
  @page 5_000

  @doc "The question types."
  def types, do: @types

  # -- definitions

  @doc "A page of `project_id`'s surveys, newest first; `archived: true` lists archived ones instead."
  @spec list(String.t(), map()) :: {:ok, {[Survey.t()], String.t() | nil}} | {:error, Error.t()}
  def list(project_id, filters) do
    q = from(s in Survey, where: s.project_id == ^project_id)

    q =
      if filters[:archived] == true,
        do: where(q, [s], not is_nil(s.archived_at)),
        else: where(q, [s], is_nil(s.archived_at))

    Repo.Page.query(q, [desc: :id], filters[:limit], filters[:after])
  end

  @doc "One survey of `project_id` by `srv_` id or key, or not_found."
  @spec get(String.t(), String.t()) :: {:ok, Survey.t()} | {:error, Error.t()}
  def get(project_id, id_or_key) do
    s =
      case Ket.ID.decode(id_or_key, "srv") do
        {:ok, _} -> Repo.get_by(Survey, id: id_or_key, project_id: project_id)
        _ -> Repo.get_by(Survey, key: id_or_key, project_id: project_id)
      end

    if s, do: {:ok, s}, else: {:error, Error.new(:not_found, "no such survey")}
  end

  @doc "Creates a survey of `project_id` from `attrs` (`key`, `name`, `description`, `questions`)."
  @spec create(String.t(), map()) :: {:ok, Survey.t()} | {:error, Error.t()}
  def create(project_id, attrs) do
    with {:ok, fields} <- fields(attrs, [:key, :name, :questions]),
         :ok <- free_key(project_id, fields.key) do
      %Survey{project_id: project_id} |> Ecto.Changeset.change(fields) |> Repo.insert()
    end
  rescue
    # a concurrent create of the same key
    Ecto.ConstraintError -> key_taken()
  end

  defp free_key(project_id, key) do
    if Repo.exists?(from(s in Survey, where: s.project_id == ^project_id and s.key == ^key)),
      do: key_taken(),
      else: :ok
  end

  defp key_taken,
    do: {:error, Error.new(:conflict, "a survey with this key exists", %{reason: "key"})}

  @doc "Updates `name`, `description`, `questions` or `archived` of a survey. `{:ok, {old, new}}`."
  @spec update(String.t(), String.t(), map()) ::
          {:ok, {Survey.t(), Survey.t()}} | {:error, Error.t()}
  def update(project_id, id, attrs) do
    with {:ok, s} <- get(project_id, id),
         {:ok, fields} <- fields(Map.delete(attrs, :key), []),
         {:ok, new} <- s |> Ecto.Changeset.change(fields) |> Repo.update(),
         do: {:ok, {s, new}}
  end

  @doc "Deletes a survey and its environment states; stored responses keep their `survey_id`."
  @spec delete(String.t(), String.t()) :: {:ok, Survey.t()} | {:error, Error.t()}
  def delete(project_id, id) do
    with {:ok, s} <- get(project_id, id) do
      Repo.delete_all(from(st in SurveyState, where: st.survey_id == ^s.id))
      Repo.delete(s)
    end
  end

  defp fields(attrs, required) do
    missing = Enum.find(required, &is_nil(attrs[&1]))

    if missing,
      do: invalid("#{missing} is required", to_string(missing)),
      else: Enum.reduce_while(attrs, {:ok, %{}}, &field/2)
  end

  defp field({k, v}, {:ok, acc}) do
    case check(k, v) do
      {:ok, kv} -> {:cont, {:ok, Map.merge(acc, kv)}}
      {:error, _} = e -> {:halt, e}
    end
  end

  defp check(:key, v) when is_binary(v) do
    if v =~ @key,
      do: {:ok, %{key: v}},
      else: invalid("key must match ^[a-z][a-z0-9_-]{0,63}$", "key")
  end

  defp check(:name, v) when is_binary(v) and byte_size(v) in 1..200, do: {:ok, %{name: v}}
  defp check(:description, nil), do: {:ok, %{description: nil}}

  defp check(:description, v) when is_binary(v) and byte_size(v) <= 2_000,
    do: {:ok, %{description: v}}

  defp check(:questions, v) do
    with {:ok, qs} <- validate_questions(v), do: {:ok, %{questions: qs}}
  end

  defp check(:ui, nil), do: {:ok, %{ui: nil}}

  defp check(:ui, v) when is_map(v) do
    ui = plain(v)

    cond do
      Map.keys(ui) -- ~w(template kit) != [] ->
        invalid("ui takes template and kit", "ui")

      not Enum.all?(Map.values(ui), &(is_nil(&1) or (is_binary(&1) and &1 =~ @uik))) ->
        invalid("ui.template and ui.kit are uik_ ids", "ui")

      true ->
        ui = Map.reject(ui, fn {_, x} -> is_nil(x) end)
        {:ok, %{ui: if(ui == %{}, do: nil, else: ui)}}
    end
  end

  defp check(:archived, true), do: {:ok, %{archived_at: DateTime.utc_now()}}
  defp check(:archived, false), do: {:ok, %{archived_at: nil}}
  defp check(k, _v), do: invalid("invalid #{k}", to_string(k))

  @doc """
  Checks and normalizes a question list (string or atom keys) to the stored form, or `invalid_input` with
  `details.reason = "questions"` (or `"sentiment_options"` from the option check).
  """
  @spec validate_questions(term()) :: {:ok, [map()]} | {:error, Error.t()}
  def validate_questions(list) when is_list(list) and length(list) in 1..20 do
    result =
      Enum.reduce_while(Enum.with_index(list), {:ok, []}, fn {q, i}, {:ok, acc} ->
        case question(plain(q)) do
          {:ok, q} -> {:cont, {:ok, [q | acc]}}
          {:error, %Error{} = e} -> {:halt, {:error, e}}
          {:error, msg} -> {:halt, invalid("questions[#{i}]: #{msg}", "questions")}
        end
      end)

    with {:ok, qs} <- result do
      qs = Enum.reverse(qs)

      if length(Enum.uniq_by(qs, & &1["id"])) == length(qs),
        do: forward_gotos(qs),
        else: invalid("question ids must be unique", "questions")
    end
  end

  def validate_questions(_), do: invalid("questions takes 1 to 20 questions", "questions")

  # logic only jumps forward (no loops), to a question that exists or to the end
  defp forward_gotos(qs) do
    ids = Enum.map(qs, & &1["id"])

    bad =
      qs
      |> Enum.with_index()
      |> Enum.find(fn {q, i} ->
        later = Enum.drop(ids, i + 1)
        Enum.any?(q["logic"] || [], &(&1["goto"] != "end" and &1["goto"] not in later))
      end)

    case bad do
      nil -> {:ok, qs}
      {_, i} -> invalid("questions[#{i}]: logic goes to a later question id or end", "questions")
    end
  end

  defp question(%{"id" => _, "type" => type, "prompt" => _} = q) when type in @types,
    do: question(q, &typed/2)

  defp question(%{"id" => _, "type" => "custom:" <> _ = type, "prompt" => _} = q) do
    if type =~ @custom,
      do: question(q, &custom/2),
      else: {:error, "a custom type is custom:<name> (^[a-z0-9][a-z0-9_-]{0,63}$)"}
  end

  defp question(_),
    do: {:error, "needs id, type (#{Enum.join(@types, ", ")} or custom:<name>) and prompt"}

  defp question(%{"id" => id, "type" => type, "prompt" => prompt} = q, typed) do
    base = %{
      "id" => id,
      "type" => type,
      "prompt" => prompt,
      "required" => if(is_nil(q["required"]), do: false, else: q["required"])
    }

    cond do
      not (is_binary(id) and id =~ @id) ->
        {:error, "id must match ^[a-z][a-z0-9_]{0,31}$"}

      not (is_binary(prompt) and String.length(prompt) in 1..500) ->
        {:error, "prompt is 1..500 chars"}

      not is_boolean(base["required"]) ->
        {:error, "required is a boolean"}

      true ->
        typed.(base, q)
    end
  end

  # a kit's custom input type: its value schema (copied from the kit) and the question's settings
  defp custom(base, q) do
    schema = q["value_schema"]
    settings = q["settings"] || %{}

    cond do
      not (is_map(schema) or is_boolean(schema)) ->
        {:error, "a custom question needs value_schema (its kit's)"}

      not is_map(settings) ->
        {:error, "settings is an object"}

      byte_size(Jason.encode!(settings)) > @max_custom_bytes ->
        {:error, "settings is at most 8 KB"}

      true ->
        case Schema.check(schema) do
          :ok -> rules(Map.merge(base, %{"value_schema" => schema, "settings" => settings}), q)
          {:error, {path, msg}} -> {:error, "value_schema#{path} #{msg}"}
        end
    end
  end

  defp typed(base, q) do
    with {:ok, base} <- labels(base, q),
         {:ok, base} <- scale(base, q),
         {:ok, base} <- choices(base, q),
         {:ok, base} <- extras(base, q),
         {:ok, base} <- rules(base, q),
         do: options(base, q)
  end

  defp extras(base, q) do
    Enum.reduce_while(@extras, {:ok, base}, fn k, {:ok, acc} ->
      case extra(k, acc, q[k]) do
        :skip -> {:cont, {:ok, acc}}
        {:ok, v} -> {:cont, {:ok, Map.put(acc, k, v)}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp extra(_k, _q, v) when v in [nil, false], do: :skip
  defp extra("other", %{"type" => t} = q, true) when t in @choice, do: reserved(q, "other")
  defp extra("none", %{"type" => "multi_choice"} = q, true), do: reserved(q, "none")
  defp extra("display", %{"type" => "rating"}, "numbers"), do: :skip
  defp extra("display", %{"type" => "rating"}, "stars"), do: {:ok, "stars"}

  defp extra("placeholder", %{"type" => "open_text"}, v) when is_binary(v) do
    if String.length(v) in 1..100, do: {:ok, v}, else: {:error, "placeholder is 1..100 chars"}
  end

  defp extra(k, %{"type" => t}, _v), do: {:error, "#{k} is not valid on a #{t} question"}

  defp reserved(q, v) do
    if Enum.any?(q["choices"], &(&1["value"] == v)),
      do: {:error, "the choice value #{v} is reserved by the #{v} option"},
      else: {:ok, true}
  end

  defp rules(base, q) do
    case q["logic"] do
      l when l in [nil, []] ->
        {:ok, base}

      l when is_list(l) and length(l) <= @max_rules ->
        with {:ok, rs} <- each_rule(base, l), do: {:ok, Map.put(base, "logic", rs)}

      _ ->
        {:error, "logic takes at most #{@max_rules} rules"}
    end
  end

  defp each_rule(q, rules) do
    Enum.reduce_while(Enum.reverse(rules), {:ok, []}, fn r, {:ok, acc} ->
      case rule(q, r) do
        {:ok, r} -> {:cont, {:ok, [r | acc]}}
        e -> {:halt, e}
      end
    end)
  end

  defp rule(q, %{"if" => op, "goto" => goto} = r) when is_binary(op) and is_binary(goto) do
    with :ok <- rule_op(q, op, r["value"]) do
      if op in ~w(answered skipped),
        do: {:ok, %{"if" => op, "goto" => goto}},
        else: {:ok, %{"if" => op, "value" => r["value"], "goto" => goto}}
    end
  end

  defp rule(_q, _r), do: {:error, "a logic rule is {if, value, goto}"}

  defp rule_op(_q, op, _v) when op in ~w(answered skipped), do: :ok

  defp rule_op(%{"type" => t} = q, op, v) when op in @compare and t in @scored do
    {lo, hi} = bounds(q)

    if is_integer(v) and v >= lo and v <= hi,
      do: :ok,
      else: {:error, "logic #{op} takes a score from #{lo} to #{hi}"}
  end

  defp rule_op(%{"type" => t} = q, op, v) when op in ~w(is is_not) and t in @choice do
    if v in choice_values(q),
      do: :ok,
      else: {:error, "logic #{op} takes one of the question's choice values"}
  end

  defp rule_op(%{"type" => t}, op, _v),
    do: {:error, "logic #{inspect(op)} does not apply to a #{t} question"}

  defp bounds(%{"type" => "nps"}), do: {0, 10}
  defp bounds(%{"type" => "csat"}), do: {1, 5}
  defp bounds(%{"type" => "ces"}), do: {1, 7}
  defp bounds(%{"scale" => s}), do: {1, s}

  # the declared choices plus the reserved other / none when the question offers them
  defp choice_values(q) do
    Enum.map(q["choices"] || [], & &1["value"]) ++
      Enum.filter(~w(other none), &(q[&1] == true))
  end

  @doc """
  The ids of the questions a respondent with `answers` (`%{id => answer}`) is shown, in order: after each question
  its first `logic` rule that holds jumps forward to `goto` (or ends the survey), else the next question follows.
  `@ket/ui`'s survey renderer walks the same rules.
  """
  @spec path([map()], map()) :: [String.t()]
  def path(questions, answers), do: walk(questions, answers, [])

  defp walk([], _a, acc), do: Enum.reverse(acc)

  defp walk([q | rest], a, acc) do
    acc = [q["id"] | acc]

    case Enum.find(q["logic"] || [], &holds?(&1, Map.get(a, q["id"]))) do
      nil -> walk(rest, a, acc)
      %{"goto" => "end"} -> Enum.reverse(acc)
      %{"goto" => id} -> walk(Enum.drop_while(rest, &(&1["id"] != id)), a, acc)
    end
  end

  defp holds?(%{"if" => "answered"}, v), do: v != nil
  defp holds?(%{"if" => "skipped"}, v), do: v == nil
  defp holds?(_r, nil), do: false
  defp holds?(%{"if" => "is", "value" => x}, v) when is_list(v), do: x in v
  defp holds?(%{"if" => "is", "value" => x}, v), do: v == x
  defp holds?(%{"if" => "is_not"} = r, v), do: not holds?(%{r | "if" => "is"}, v)
  defp holds?(%{"if" => "eq", "value" => x}, v), do: v == x
  defp holds?(%{"if" => "neq", "value" => x}, v), do: v != x
  defp holds?(%{"if" => "lt", "value" => x}, v) when is_number(v), do: v < x
  defp holds?(%{"if" => "lte", "value" => x}, v) when is_number(v), do: v <= x
  defp holds?(%{"if" => "gt", "value" => x}, v) when is_number(v), do: v > x
  defp holds?(%{"if" => "gte", "value" => x}, v) when is_number(v), do: v >= x
  defp holds?(_r, _v), do: false

  defp labels(base, q) do
    Enum.reduce_while(~w(low_label high_label), {:ok, base}, fn k, {:ok, acc} ->
      case q[k] do
        nil -> {:cont, {:ok, acc}}
        v when is_binary(v) and byte_size(v) in 1..60 -> {:cont, {:ok, Map.put(acc, k, v)}}
        _ -> {:halt, {:error, "#{k} is 1..60 chars"}}
      end
    end)
  end

  defp scale(%{"type" => "rating"} = base, q) do
    case q["scale"] || 5 do
      s when is_integer(s) and s in 2..10 -> {:ok, Map.put(base, "scale", s)}
      _ -> {:error, "scale is 2..10"}
    end
  end

  defp scale(base, _q), do: {:ok, base}

  defp choices(%{"type" => t} = base, q) when t in ~w(single_choice multi_choice) do
    cs = q["choices"]

    valid? =
      is_list(cs) and length(cs) in 2..20 and
        Enum.all?(cs, fn c ->
          is_binary(c["value"]) and c["value"] =~ @id and is_binary(c["label"]) and
            String.length(c["label"]) in 1..100
        end) and length(Enum.uniq_by(cs, & &1["value"])) == length(cs)

    if valid?,
      do: {:ok, Map.put(base, "choices", Enum.map(cs, &Map.take(&1, ~w(value label))))},
      else: {:error, "choices: 2..20 {value ^[a-z][a-z0-9_]{0,31}$ unique, label 1..100 chars}"}
  end

  defp choices(base, _q), do: {:ok, base}

  defp options(%{"type" => t} = base, %{"sentiment_options" => o})
       when t in ~w(rating csat) and o != nil do
    with {:ok, o} <- Sentiment.validate(o), do: {:ok, Map.put(base, "sentiment_options", o)}
  end

  defp options(_base, %{"sentiment_options" => o}) when o != nil,
    do: {:error, "sentiment_options are for rating and csat questions only"}

  defp options(base, _q), do: {:ok, base}

  # cast inputs are atom-keyed maps or structs; stored JSON has string keys
  defp plain(%_{} = s), do: s |> Map.from_struct() |> plain()
  defp plain(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), plain(v)} end)
  defp plain(l) when is_list(l), do: Enum.map(l, &plain/1)
  defp plain(v), do: v

  @doc "The JSON view of a survey (with its states when `states` is given)."
  @spec render(Survey.t(), [SurveyState.t()] | nil) :: map()
  def render(%Survey{} = s, states \\ nil) do
    base = %{
      id: s.id,
      project_id: s.project_id,
      key: s.key,
      name: s.name,
      description: s.description,
      type: primary_type(s.questions),
      questions: s.questions,
      ui: s.ui,
      external: s.external,
      archived: s.archived_at != nil,
      inserted_at: s.inserted_at,
      updated_at: s.updated_at
    }

    if states, do: Map.put(base, :states, Enum.map(states, &render_state/1)), else: base
  end

  defp primary_type([%{"type" => t} | _]), do: t
  defp primary_type(_), do: nil

  @doc "The JSON view of a survey's env state."
  @spec render_state(SurveyState.t()) :: map()
  def render_state(st),
    do: %{
      env_id: st.env_id,
      survey_id: st.survey_id,
      status: st.status,
      targeting: Map.merge(%{"when" => nil, "percentage" => 100}, st.targeting || %{}),
      starts_at: st.starts_at,
      ends_at: st.ends_at,
      updated_at: st.updated_at
    }

  # -- environment state

  @doc "The states of survey `survey_id` in every environment."
  @spec states(String.t()) :: [SurveyState.t()]
  def states(survey_id), do: Repo.all(from(st in SurveyState, where: st.survey_id == ^survey_id))

  @doc "The state of a survey in `env_id` (a draft when none is stored)."
  @spec state(String.t(), String.t()) :: SurveyState.t()
  def state(env_id, survey_id),
    do:
      Repo.get_by(SurveyState, env_id: env_id, survey_id: survey_id) ||
        %SurveyState{env_id: env_id, survey_id: survey_id, targeting: %{}}

  @doc """
  Sets `status`, `targeting` (`when` KEX, `percentage`), `starts_at` / `ends_at` of survey `s` in `env_id`
  (omitted keys kept). `{:ok, {old, new}}`.
  """
  @spec set_state(String.t(), Survey.t(), map()) ::
          {:ok, {SurveyState.t(), SurveyState.t()}} | {:error, Error.t()}
  def set_state(env_id, %Survey{} = s, attrs) do
    old = state(env_id, s.id)

    with {:ok, changes} <- state_changes(attrs, old),
         :ok <- window(Map.merge(Map.take(old, [:starts_at, :ends_at]), changes)) do
      now = DateTime.utc_now()

      row =
        old
        |> Map.merge(changes)
        |> Map.merge(%{inserted_at: old.inserted_at || now, updated_at: now})

      fields = row |> Map.from_struct() |> Map.drop([:__meta__])

      Repo.insert_all(SurveyState, [fields],
        on_conflict: {:replace, [:status, :targeting, :starts_at, :ends_at, :updated_at]},
        conflict_target: [:env_id, :survey_id]
      )

      {:ok, {old, state(env_id, s.id)}}
    end
  end

  defp state_changes(attrs, old) do
    Enum.reduce_while(attrs, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      case state_change(k, v, old) do
        {:ok, kv} -> {:cont, {:ok, Map.merge(acc, kv)}}
        e -> {:halt, e}
      end
    end)
  end

  defp state_change(:status, v, _old) do
    if v in SurveyState.statuses(),
      do: {:ok, %{status: v}},
      else: invalid("invalid status", "status")
  end

  defp state_change(:targeting, nil, _old), do: {:ok, %{targeting: %{}}}

  defp state_change(:targeting, t, _old) do
    t = plain(t)

    with :ok <- percentage(t["percentage"]),
         :ok <- condition(t["when"]),
         do:
           {:ok,
            %{targeting: Map.take(t, ~w(when percentage)) |> Map.reject(&is_nil(elem(&1, 1)))}}
  end

  defp state_change(k, v, _old) when k in [:starts_at, :ends_at] do
    case v do
      nil -> {:ok, %{k => nil}}
      %DateTime{} = d -> {:ok, %{k => d}}
      s when is_binary(s) -> datetime(k, s)
      _ -> invalid("#{k} is an ISO 8601 date-time", to_string(k))
    end
  end

  defp state_change(k, _v, _old), do: invalid("invalid #{k}", to_string(k))

  defp datetime(k, s) do
    case DateTime.from_iso8601(s) do
      {:ok, d, _} -> {:ok, %{k => d}}
      _ -> invalid("#{k} is an ISO 8601 date-time", to_string(k))
    end
  end

  defp window(%{starts_at: %DateTime{} = a, ends_at: %DateTime{} = b}) do
    if DateTime.compare(a, b) == :lt,
      do: :ok,
      else: invalid("starts_at must be before ends_at", "ends_at")
  end

  defp window(_), do: :ok

  defp percentage(nil), do: :ok
  defp percentage(p) when is_number(p) and p >= 0 and p <= 100, do: :ok
  defp percentage(_), do: invalid("targeting.percentage is 0..100", "targeting")

  defp condition(nil), do: :ok

  defp condition(src) when is_binary(src) do
    case compile(src) do
      {:ok, _} -> :ok
      {:error, msg} -> invalid("targeting.when: #{msg}", "targeting")
    end
  end

  defp condition(_), do: invalid("targeting.when is a KEX expression", "targeting")

  defp compile(src) do
    with {:ok, %{kir: kir, regex: regex}} <- Expr.compile(src),
         {:ok, loaded} <- KIR.load(kir, %{"regex" => regex}) do
      {:ok, loaded}
    else
      {:error, %{message: m}} -> {:error, m}
      {:error, m} when is_binary(m) -> {:error, m}
      _ -> {:error, "does not compile"}
    end
  end

  # -- delivery

  @doc "The active surveys of `env_id` with their states, oldest survey first."
  @spec active(String.t()) :: [{Survey.t(), SurveyState.t()}]
  def active(env_id),
    do:
      Repo.all(
        from(st in SurveyState,
          join: s in Survey,
          on: s.id == st.survey_id,
          where: st.env_id == ^env_id and st.status == "active" and is_nil(s.archived_at),
          order_by: [asc: s.id],
          select: {s, st}
        )
      )

  @doc """
  The surveys to serve a `/f/v1/evaluate` caller (`include: ["surveys"]`): at most one, in the wire form of
  `wire/2`, plus the after-response function that records `$survey_last_shown`. `opts`: `trusted`, `user_token`,
  `request` (as `Ket.Flags.Snapshot.context/3`), `mark` (false: a dry run, nothing recorded).
  """
  @spec for_request(String.t(), map(), keyword()) :: {[map()], (-> any())}
  def for_request(env_id, ctx, opts \\ []) do
    with [_ | _] = actives <- active(env_id),
         %{ctx: full, verified: verified} <- Snapshot.context(env_id, ctx, opts),
         usr when is_binary(usr) <- get_in(full, ["user", "id"]),
         %{} = cfg <- Settings.for_env(env_id) do
      now = System.os_time(:millisecond)

      picked =
        actives
        |> eligible(full, kv(env_id, usr), cfg["survey_cooldown_days"], now)
        |> Enum.take(1)

      wire = for {s, _} <- picked, do: s |> wire(cfg) |> external(env_id, s, full, verified)

      # an unverified claimed appId must not write another user's markers (cooldown poisoning, row growth)
      if wire != [] and Keyword.get(opts, :mark, true) and markable?(full, verified),
        do: {wire, fn -> UserKV.put_reserved(env_id, usr, @last_shown, now) end},
        else: {wire, fn -> :ok end}
    else
      _ -> {[], fn -> :ok end}
    end
  end

  @doc """
  The wire form (`wire/2`) of survey `survey_id` when an in-app `survey` message may place it for `ctx` (string
  keys, `user.id` set) at `now` (unix ms): active in `env_id` and `eligible/5` (cooldown, answered, window,
  percentage, `when`), else nil (05 §11.6: the survey's own targeting and cooldown stay in force).
  """
  @spec place(String.t(), String.t(), map(), integer()) :: map() | nil
  def place(env_id, survey_id, ctx, now) do
    with usr when is_binary(usr) <- get_in(ctx, ["user", "id"]),
         [_] = pair <- Enum.filter(active(env_id), &(elem(&1, 0).id == survey_id)),
         %{} = cfg <- Settings.for_env(env_id),
         [{s, _}] <- eligible(pair, ctx, kv(env_id, usr), cfg["survey_cooldown_days"], now) do
      s |> wire(cfg) |> external(env_id, s, ctx, false)
    else
      _ -> nil
    end
  end

  @doc "Records `$survey_last_shown` for `usr` (an in-app message showed a survey; its cooldown starts)."
  @spec mark_shown(String.t(), String.t(), integer()) :: :ok
  def mark_shown(env_id, usr, at_ms) do
    UserKV.put_reserved(env_id, usr, @last_shown, at_ms)
    :ok
  end

  @doc """
  Whether a caller may write the survey markers of `ctx`'s user: a verified identity (`Snapshot.context/3`), or an
  anonymous-only one (the id derives from the caller's own `anonymousId`).
  """
  @spec markable?(map(), boolean()) :: boolean()
  def markable?(_ctx, true), do: true
  def markable?(ctx, false), do: get_in(ctx, ["user", "appId"]) in [nil, ""]

  defp kv(env_id, usr) do
    case UserKV.list(env_id, usr, "$survey") do
      {:ok, entries} -> Map.new(entries, &{&1.key, &1.value})
      _ -> %{}
    end
  end

  @doc """
  The `{survey, state}` pairs of `actives` that `ctx` (string keys, `user.id` set) may see at `now` (unix ms):
  none inside the cooldown after `$survey_last_shown` (`kv`, the user's `$survey` keys); else those in their
  window, not answered (`$survey.<id>`), inside the percentage and matching `when`.
  """
  @spec eligible([{Survey.t(), SurveyState.t()}], map(), map(), non_neg_integer(), integer()) ::
          [{Survey.t(), SurveyState.t()}]
  def eligible(actives, ctx, kv, cooldown_days, now) do
    last = kv[@last_shown]

    if is_integer(last) and now - last < cooldown_days * @day_ms,
      do: [],
      else: Enum.filter(actives, &eligible?(&1, ctx, kv, now))
  end

  defp eligible?({s, st}, ctx, kv, now) do
    t = st.targeting || %{}
    unit = get_in(ctx, ["user", "id"])

    in_window?(st, now) and not Map.has_key?(kv, "$survey." <> s.id) and
      Hash.bucket(s.id, "survey", unit) < (t["percentage"] || 100) * 1_000 and
      matches?(t["when"], ctx, now)
  end

  defp in_window?(st, now) do
    (st.starts_at == nil or DateTime.to_unix(st.starts_at, :millisecond) <= now) and
      (st.ends_at == nil or DateTime.to_unix(st.ends_at, :millisecond) > now)
  end

  # shortcut: the KEX is compiled per evaluation; cache the loaded form per env when surveys get hot
  defp matches?(nil, _ctx, _now), do: true

  defp matches?(src, ctx, now) do
    with {:ok, loaded} <- compile(src),
         {:ok, true} <-
           Eval.eval_condition(loaded, ctx, now: now, unit: get_in(ctx, ["user", "id"])) do
      true
    else
      _ -> false
    end
  end

  @doc """
  A survey's wire form for SDKs: `id`, `key`, `name`, `description`, `questions` (a `rating` or `csat` question
  carries its effective `sentiment_options`: its own, else the env's), `feedback_config` (the widget config of
  `Ket.Feedback.config/1`, with the env's widget `look`) and, when set, `ui_items` (the survey's `ui`).
  """
  @spec wire(Survey.t(), map()) :: map()
  def wire(%Survey{} = s, cfg) do
    questions =
      for q <- s.questions do
        if q["type"] in ~w(rating csat),
          do: Map.put_new(q, "sentiment_options", cfg["sentiment_options"]),
          else: q
      end

    %{
      "id" => s.id,
      "key" => s.key,
      "name" => s.name,
      "description" => s.description,
      "questions" => questions,
      "feedback_config" =>
        Map.take(
          cfg,
          ~w(version kinds sentiment_options email_field screenshots consent_text look)
        )
    }
    # the survey's own UI Kit items; the edge turns them into the `ui` descriptors (19 §9.2)
    |> then(&if s.ui, do: Map.put(&1, "ui_items", s.ui), else: &1)
  end

  # a survey linked to a form platform is answered there (14 §10.4): the wire form carries `kind: "external"` and the
  # per-user link, signed for a verified appId, else for the caller's anonymousId (an unverified appId must not
  # answer as that user), else the form's plain link
  defp external(wire, _env_id, %Survey{external: nil}, _ctx, _verified), do: wire

  defp external(wire, env_id, %Survey{external: ext} = s, ctx, verified) do
    app = get_in(ctx, ["user", "appId"])
    anon = get_in(ctx, ["user", "anonymousId"])

    url =
      cond do
        verified and is_binary(app) and app != "" -> Imports.url(env_id, s, ext, {"u", app})
        is_binary(anon) and anon != "" -> Imports.url(env_id, s, ext, {"a", anon})
        true -> ext["link_url"] || ext["url"]
      end

    Map.merge(wire, %{"kind" => "external", "url" => url, "platform" => ext["kind"]})
  end

  @doc """
  Marks survey `survey_id` answered by user `usr` (`$survey.<id>`), so it is not served to them again.
  """
  @spec mark_responded(String.t(), String.t(), String.t(), integer()) :: :ok
  def mark_responded(env_id, usr, survey_id, at_ms) do
    UserKV.put_reserved(env_id, usr, "$survey." <> survey_id, %{"responded_at" => at_ms})
    :ok
  end

  # -- responses

  @doc """
  Checks a feedback field map `f` (`Ket.Feedback.Ingest`) of `source = "survey"` against its survey
  (`metadata.survey_id`, active or paused in the env): `metadata.answers` (`%{question_id => answer}`; or, without
  answers, `rating` for the first scored question and `message` for the first open text one) are validated per
  question type and required questions are enforced. The first answered scored question sets `rating` and
  `rating_scale` (nps 10, csat 5, ces 7, rating its scale); the first question carrying `sentiment_options` (a
  rating or csat one) replaces the env's options for resolving `sentiment`. Returns `{:ok, f, cfg}` (f with `survey_id`); other sources pass.
  """
  @spec response(map(), String.t(), map()) :: {:ok, map(), map()} | {:error, Error.t()}
  def response(f, "survey", cfg) do
    test? = Map.get(f, :test) == true

    # only surveys.submit_test marks a test response and only the form imports an import; a client's own are dropped
    meta = Map.drop(f.metadata || %{}, ["test", "import"])

    with {:ok, s} <- responding(cfg, meta["survey_id"], test?),
         {:ok, answers} <- answers(s.questions, meta["answers"], f) do
      primary =
        Enum.find(s.questions, &(&1["type"] in @scored and Map.has_key?(answers, &1["id"])))

      open =
        Enum.find(s.questions, &(&1["type"] == "open_text" and Map.has_key?(answers, &1["id"])))

      {rating, scale} =
        if primary,
          do: {answers[primary["id"]], scale_of(primary)},
          else: {f.rating, f.rating_scale}

      f =
        f
        |> Map.merge(%{
          rating: rating,
          rating_scale: scale,
          message: f.message || (open && answers[open["id"]]),
          metadata:
            meta
            |> Map.merge(%{"survey_id" => s.id, "survey_key" => s.key, "answers" => answers})
            |> Map.merge(if(test?, do: %{"test" => true}, else: %{}))
            |> Map.merge(if(is_map(f[:import]), do: %{"import" => f[:import]}, else: %{}))
        })
        |> Map.put(:survey_id, s.id)

      {:ok, f, question_options(s, cfg)}
    end
  end

  def response(f, _source, cfg), do: {:ok, f, cfg}

  # the first question carrying its own sentiment options wins over the env's
  defp question_options(s, cfg) do
    case Enum.find(s.questions, &Map.has_key?(&1, "sentiment_options")) do
      %{"sentiment_options" => [_ | _] = o} -> %{cfg | "sentiment_options" => o}
      _ -> cfg
    end
  end

  # a test response may answer a survey in any state
  defp responding(cfg, id, true) when is_binary(id) do
    case get(cfg["project"].id, id) do
      {:ok, s} -> {:ok, s}
      _ -> invalid("no survey #{inspect(id)}", "survey_id")
    end
  end

  defp responding(cfg, id, _test?) when is_binary(id) do
    with {:ok, s} <- get(cfg["project"].id, id),
         %SurveyState{status: st} when st in ~w(active paused) <- state(cfg["env"].id, s.id) do
      {:ok, s}
    else
      _ -> invalid("survey #{inspect(id)} is not running in this environment", "survey_id")
    end
  end

  defp responding(_cfg, _id, _test?),
    do: invalid("a survey response needs metadata.survey_id", "survey_id")

  defp answers(questions, nil, f) do
    scored = Enum.find(questions, &(&1["type"] in @scored))
    open = Enum.find(questions, &(&1["type"] == "open_text"))

    implied =
      %{}
      |> put_answer(scored, f.rating)
      |> put_answer(open, f.message)

    answers(questions, implied, f)
  end

  defp answers(questions, %{} = given, _f) do
    by_id = Map.new(questions, &{&1["id"], &1})

    result =
      Enum.reduce_while(given, {:ok, %{}}, fn {id, v}, {:ok, acc} ->
        case given_answer(by_id, id, v) do
          {:ok, v} -> {:cont, {:ok, Map.put(acc, id, v)}}
          e -> {:halt, e}
        end
      end)

    with {:ok, a} <- result do
      seen = path(questions, a)
      on_path = Enum.filter(questions, &(&1["id"] in seen))

      case Enum.find(on_path, &(&1["required"] and not Map.has_key?(a, &1["id"]))) do
        nil -> {:ok, Map.filter(a, fn {k, _} -> kept_answer?(k, a, seen) end)}
        q -> invalid("question #{q["id"]} is required", "answers")
      end
    end
  end

  defp answers(_questions, _given, _f), do: invalid("metadata.answers is an object", "answers")

  # "<id>.other" is the text typed for the Other choice of question <id>
  defp given_answer(by_id, id, v) when is_binary(id) do
    case String.split(id, ".", parts: 2) do
      [base, "other"] -> other_text(by_id[base], id, v)
      _ -> check_answer(by_id[id], id, v)
    end
  end

  defp given_answer(_by_id, id, _v), do: check_answer(nil, id, nil)

  defp other_text(%{"other" => true}, _id, v) when is_binary(v) and v != "",
    do: {:ok, v |> String.replace(<<0>>, "") |> String.slice(0, @max_other)}

  defp other_text(_q, id, _v), do: invalid("invalid answer #{id}", "answers")

  # answers off the respondent's path are dropped; an Other text only with Other picked
  defp kept_answer?(k, a, seen) do
    case String.split(k, ".", parts: 2) do
      [base, "other"] -> base in seen and other_picked?(a[base])
      _ -> k in seen
    end
  end

  defp other_picked?(v) when is_list(v), do: "other" in v
  defp other_picked?(v), do: v == "other"

  defp check_answer(nil, id, _v), do: invalid("unknown question #{inspect(id)}", "answers")

  defp check_answer(%{"type" => "custom:" <> _} = q, id, v) do
    case custom_answer(q, v) do
      :ok -> {:ok, v}
      {:error, msg} -> invalid("invalid answer to #{id}: #{msg}", "answer_invalid")
    end
  end

  defp check_answer(q, id, v) do
    case answer(q, v) do
      {:ok, v} -> {:ok, v}
      :error -> invalid("invalid answer to #{id} (#{q["type"]})", "answers")
    end
  end

  defp put_answer(m, nil, _v), do: m
  defp put_answer(m, _q, nil), do: m
  defp put_answer(m, q, v), do: Map.put(m, q["id"], v)

  defp answer(%{"type" => "nps"}, v) when v in 0..10, do: {:ok, v}
  defp answer(%{"type" => "csat"}, v) when v in 1..5, do: {:ok, v}
  defp answer(%{"type" => "ces"}, v) when v in 1..7, do: {:ok, v}

  defp answer(%{"type" => "rating", "scale" => s}, v) when is_integer(v) and v >= 1 and v <= s,
    do: {:ok, v}

  defp answer(%{"type" => "single_choice"} = q, v) when is_binary(v),
    do: if(v in choice_values(q), do: {:ok, v}, else: :error)

  defp answer(%{"type" => "multi_choice"} = q, [_ | _] = vs) do
    vs = Enum.uniq(vs)

    cond do
      not Enum.all?(vs, &(&1 in choice_values(q))) -> :error
      # "None of these" is exclusive
      "none" in vs and q["none"] == true and length(vs) > 1 -> :error
      true -> {:ok, vs}
    end
  end

  defp answer(%{"type" => "open_text"}, v) when is_binary(v) and v != "",
    do: {:ok, v |> String.replace(<<0>>, "") |> String.slice(0, @max_open_text)}

  defp answer(%{"type" => "custom:" <> _} = q, v),
    do: if(custom_answer(q, v) == :ok, do: {:ok, v}, else: :error)

  defp answer(_q, _v), do: :error

  defp custom_answer(_q, nil), do: {:error, "no value"}

  defp custom_answer(%{"value_schema" => schema}, v) do
    if byte_size(Jason.encode!(v)) > @max_custom_bytes do
      {:error, "the answer is over 8 KB"}
    else
      case Schema.validate(schema, v) do
        :ok -> :ok
        {:error, {path, msg}} -> {:error, "#{if path == "", do: "the value", else: path} #{msg}"}
      end
    end
  end

  defp custom_answer(_q, _v), do: {:error, "the question has no value_schema"}

  defp scale_of(%{"type" => "nps"}), do: 10
  defp scale_of(%{"type" => "csat"}), do: 5
  defp scale_of(%{"type" => "ces"}), do: 7
  defp scale_of(%{"scale" => s}), do: s

  # -- results

  @doc """
  The results of survey `s` in `env_id` (responses since `since` / until `until` when given): `responses`, per
  question stats (`nps/1` for nps, `csat` share and average for csat, averages for ces and rating, choice counts,
  open text answer counts; `distribution` maps an answer to its count) and the stored sentiment (average score and
  per-value counts). At most 100,000 responses are read. Test responses (`metadata.test`) are counted in
  `test_responses` and left out of everything else unless `opts.include_test`.
  """
  @spec results(String.t(), Survey.t(), map()) :: map()
  def results(env_id, %Survey{} = s, opts \\ %{}) do
    q =
      from(e in Entry,
        where: e.env_id == ^env_id and e.survey_id == ^s.id and is_nil(e.deleted_at),
        order_by: [asc: e.id],
        limit: @page,
        select: {e.id, e.metadata, e.sentiment_value, e.sentiment_score}
      )
      |> since(opts[:since])
      |> until(opts[:until])

    acc0 = %{
      n: 0,
      test: 0,
      with_test: opts[:include_test] == true,
      answers: %{},
      scores: [],
      values: []
    }

    acc = collect(q, nil, acc0, s.questions)

    %{
      survey_id: s.id,
      responses: acc.n,
      test_responses: acc.test,
      questions: for(q <- s.questions, do: question_stats(q, Map.get(acc.answers, q["id"], []))),
      sentiment: %{average_score: average(acc.scores), counts: Enum.frequencies(acc.values)}
    }
  end

  # pages of @page rows, so only one page of metadata is held at a time
  defp collect(_q, _after, %{n: n} = acc, _questions) when n >= @max_rows, do: acc

  defp collect(q, after_id, acc, questions) do
    rows = q |> after_row(after_id) |> Repo.all()
    acc = Enum.reduce(rows, acc, &add_row(&1, &2, questions))

    if length(rows) < @page,
      do: acc,
      else: collect(q, rows |> List.last() |> elem(0), acc, questions)
  end

  defp after_row(q, nil), do: q
  defp after_row(q, id), do: where(q, [e], e.id > ^id)

  defp add_row({_id, %{"test" => true}, _v, _s}, %{with_test: false} = acc, _questions),
    do: %{acc | test: acc.test + 1}

  defp add_row({_id, meta, value, score}, acc, questions) do
    acc = if match?(%{"test" => true}, meta), do: %{acc | test: acc.test + 1}, else: acc

    given =
      case meta do
        %{"answers" => %{} = a} -> a
        _ -> %{}
      end

    %{
      acc
      | n: acc.n + 1,
        answers: Enum.reduce(questions, acc.answers, &add_answer(&1, given[&1["id"]], &2)),
        scores: if(is_number(score), do: [score | acc.scores], else: acc.scores),
        values: if(value, do: [value | acc.values], else: acc.values)
    }
  end

  # an answer stored before the question changed type is left out instead of breaking the math
  defp add_answer(_q, nil, answers), do: answers

  defp add_answer(q, v, answers) do
    case answer(q, v) do
      {:ok, v} -> Map.update(answers, q["id"], [kept(q, v)], &[kept(q, v) | &1])
      :error -> answers
    end
  end

  # open text is only counted: keep no copy of the text
  defp kept(%{"type" => "open_text"}, _v), do: true
  defp kept(_q, v), do: v

  defp since(q, nil), do: q
  defp since(q, t), do: where(q, [e], e.inserted_at >= ^t)
  defp until(q, nil), do: q
  defp until(q, t), do: where(q, [e], e.inserted_at < ^t)

  defp question_stats(q, vs) do
    base = %{id: q["id"], type: q["type"], answered: length(vs)}
    Map.merge(base, stats(q["type"], vs))
  end

  defp stats("nps", vs), do: Map.put(nps(vs), :distribution, distribution(vs))

  defp stats("csat", vs),
    do: %{
      distribution: distribution(vs),
      average: average(vs),
      csat: share(vs, &(&1 >= 4))
    }

  defp stats(t, vs) when t in ~w(ces rating),
    do: %{distribution: distribution(vs), average: average(vs)}

  defp stats("multi_choice", vs), do: %{distribution: vs |> List.flatten() |> distribution()}
  defp stats("single_choice", vs), do: %{distribution: distribution(vs)}
  # a custom type: counts by value while there are at most 50 distinct ones (19 §9.2)
  defp stats("custom:" <> _, vs) do
    d = vs |> Enum.map(&value_key/1) |> Enum.frequencies()
    if map_size(d) <= 50, do: %{distribution: d}, else: %{}
  end

  defp stats(_open_text, _vs), do: %{}

  defp value_key(v) when is_binary(v), do: v
  defp value_key(v), do: Jason.encode!(v)

  defp distribution(vs),
    do: vs |> Enum.frequencies() |> Map.new(fn {k, n} -> {to_string(k), n} end)

  @doc """
  Net Promoter Score of 0..10 answers: promoters 9-10, passives 7-8, detractors 0-6; `nps` = % promoters - %
  detractors, -100..100 rounded to one decimal (nil without answers).
  """
  @spec nps([integer()]) :: %{
          promoters: non_neg_integer(),
          passives: non_neg_integer(),
          detractors: non_neg_integer(),
          nps: float() | nil
        }
  def nps(scores) do
    p = Enum.count(scores, &(&1 >= 9))
    d = Enum.count(scores, &(&1 <= 6))
    n = length(scores)

    %{
      promoters: p,
      passives: n - p - d,
      detractors: d,
      nps: if(n > 0, do: Float.round((p - d) * 100 / n, 1))
    }
  end

  @doc "The share (percent, one decimal) of `vs` for which `fun` holds; nil for none."
  @spec share([term()], (term() -> boolean())) :: float() | nil
  def share([], _fun), do: nil
  def share(vs, fun), do: Float.round(Enum.count(vs, fun) * 100 / length(vs), 1)

  defp average([]), do: nil
  defp average(vs), do: Float.round(Enum.sum(vs) / length(vs), 3)

  defp invalid(msg, reason), do: {:error, Error.new(:invalid_input, msg, %{reason: reason})}
end
