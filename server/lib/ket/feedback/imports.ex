defmodule Ket.Feedback.Imports do
  @moduledoc """
  Surveys imported from form platforms (14 Part B, R-32): a survey linked to a form of a `survey_source`
  integration (`Ket.Integrations.Forms`) gets its questions from the form through a mapping, and the form's responses
  become its responses: `ket.feedback` rows with `source = "survey"` and `metadata.import`.

  `external` on the survey (14 §10.1): `integration`, `kind`, `form_id`, `title`, `url` (the form's public URL),
  `link_url` (Google and Microsoft Forms: the pasted pre-filled link without the respondent value), `mapping`
  (one entry per platform question: `ref`, `title`, `kind`, `type` (a Ket question type, `skip` or `respondent`),
  `id` (the Ket question id), `low` / `high`, `choices` `[{label, value}]`), `respondent` (`param`, `kind`
  `app_user_id` | `distinct_id` | `email`, `signed`), `store_respondent_email`, `cursors` and `polled_at` per env,
  `last_definition_hash`, `definition_checked_at`, `pending` (platform questions added since the mapping was
  confirmed, unmapped) and `changed` (mapped questions whose platform type changed: not imported until confirmed),
  `push` (the platform webhook or watch: `status` `registered` | `manual` | `failed` | `none`), `last_import_at`,
  `last_response_at`, `last_error`, `linked_at`.

  Mapping (14 §10.2, `propose/1`): NPS questions → `nps`; scales and ratings → `rating` with `scale = high - low + 1`
  (an answer `v` is stored as `v - low + 1`), or `csat` (5 points) / `ces` (7 points) when the admin picks them;
  choices → `single_choice` / `multi_choice` with values slugged from the labels; text, email, number, date and URL →
  `open_text`; matrix, ranking, file upload, payment and the like → `skip` (kept in `metadata.import.raw`, ≤ 64 KiB,
  not counted). Imported questions are never required.

  Import (14 §10.3): live pushes (`receive/3`, the kind's verified inbound requests) and polls (`sync/3`, the
  integration's `sync` and `backfill` runs, started every 5 minutes by `Ket.Feedback.Jobs.FormPoll` for each env
  where the survey is active or paused, at the platform's interval). The feedback row's `client_key` is a UUIDv8 of
  (integration, form, response id), so a push, a poll and a backfill of one response collapse; an edited response
  updates its row. Backfilled responses fire no hooks; live ones fire `feedback.submitted` and
  `feedback.surveyResponse`. The row's time is the platform's submit time.

  Respondents (14 §10.4): a per-user link (`link_url/4`, Op `surveys.link`, the evaluate response of an external
  survey) puts a respondent token `ket_rt_…` in the platform's hidden field or prefilled question: the user id
  encrypted and authenticated with the env and survey (`Plug.Crypto.encrypt/4`, no expiry), so it cannot be edited
  into another user and never shows the id. A valid token links the response (`app_user_id` or `anonymous_id`,
  identity verified); a missing or invalid one imports it unlinked (`metadata.import.unlinked_reason`). With
  `respondent.signed: false` the raw value is the app user id (`app_user_id`) or anonymous id (`distinct_id`),
  claimed, not verified; `email` stores the value as the contact email only.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo, Tenancy}
  alias Ket.Feedback.{Entry, Ingest, Survey, Surveys, SurveyState}
  alias Ket.Feedback.Jobs.Submitted
  alias Ket.Integrations
  alias Ket.Integrations.{Forms, Integration}

  require Logger

  @ket_types ~w(nps csat ces rating single_choice multi_choice open_text)
  @types @ket_types ++ ~w(skip respondent)
  @respondent_kinds ~w(app_user_id distinct_id email)
  @id ~r/\A[a-z][a-z0-9_]{0,31}\z/
  @param ~r/\A[A-Za-z][A-Za-z0-9_.\-]{0,63}\z/
  @max_raw 65_536
  @max_pages 20
  @definition_every_s 3_600
  @renew_before_s 86_400
  @salt "ket-respondent"
  @prefill_value "ket-respondent"
  @default_param "ket_respondent"

  # --- reading ------------------------------------------------------------------------------------------------------

  @doc "The forms a `survey_source` install `ref` reaches."
  @spec forms(Integrations.target(), String.t()) :: {:ok, [map()]} | {:error, Error.t()}
  def forms(target, ref) do
    with {:ok, _i, inst} <- install(target, ref), do: connector(Forms.forms(inst))
  end

  @doc """
  Reads form `form_id` of install `ref` and proposes a mapping: `%{form, mapping, respondent}` (the definition's
  id, title, url, hidden fields and questions; the proposed entries; the proposed respondent parameter).
  """
  @spec preview(Integrations.target(), String.t(), String.t()) ::
          {:ok, map()} | {:error, Error.t()}
  def preview(target, ref, form_id) do
    with {:ok, _i, inst} <- install(target, ref),
         {:ok, d} <- connector(Forms.definition(inst, form_id)) do
      {:ok, %{form: form_view(d), mapping: propose(d), respondent: default_respondent(d)}}
    end
  end

  defp form_view(d), do: Map.take(d, ~w(id title url hidden questions))

  defp default_respondent(d) do
    param =
      Enum.find(d["hidden"] || [], &(&1 =~ ~r/ket|respondent/i)) ||
        if(d["hidden"] in [nil, []], do: @default_param, else: hd(d["hidden"]))

    %{"param" => param, "kind" => "app_user_id", "signed" => true}
  end

  @doc "The proposed mapping of a definition (14 §10.2): one entry per platform question."
  @spec propose(map()) :: [map()]
  def propose(d) do
    {entries, _taken} =
      d
      |> Map.get("questions", [])
      |> Enum.map_reduce(MapSet.new(), fn q, taken ->
        id = unique(slug(q["title"], "q"), taken)

        entry = %{
          "ref" => q["ref"],
          "title" => q["title"],
          "kind" => q["kind"],
          "type" => q["suggest"] || "skip",
          "id" => id,
          "low" => q["low"],
          "high" => q["high"],
          "choices" => choices(q["choices"] || [])
        }

        {fit(entry), MapSet.put(taken, id)}
      end)

    entries
  end

  # a proposal that would not validate falls back to skip
  defp fit(e), do: if(entry_error(e) == nil, do: e, else: %{e | "type" => "skip"})

  defp choices(labels) do
    {list, _} =
      labels
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Enum.map_reduce(MapSet.new(), fn label, taken ->
        v = unique(slug(label, "o"), taken)
        {%{"label" => label, "value" => v}, MapSet.put(taken, v)}
      end)

    list
  end

  defp slug(text, prefix) do
    s =
      text
      |> to_string()
      |> String.normalize(:nfd)
      |> String.replace(~r/[^A-Za-z0-9]+/, "_")
      |> String.downcase()
      |> String.trim("_")
      |> String.slice(0, 28)
      |> String.trim("_")

    cond do
      s == "" -> prefix
      s =~ ~r/\A[a-z]/ -> s
      true -> prefix <> "_" <> s
    end
  end

  defp unique(base, taken) do
    if MapSet.member?(taken, base),
      do: Enum.find_value(2..999, &(MapSet.member?(taken, "#{base}_#{&1}") || "#{base}_#{&1}")),
      else: base
  end

  # --- linking ------------------------------------------------------------------------------------------------------

  @doc """
  Links survey `survey_ref` of `target.project_id` to form `form_id` of install `integration` (14 §10.1): reads the
  definition, takes `mapping` (or the proposal), replaces the survey's questions, registers the platform's push
  where Ket can and starts a backfill run in every env where the survey is active or paused (unless `backfill:
  false`). `attrs`: `integration`, `form_id`, `mapping`, `respondent`, `prefill_url`, `store_respondent_email`,
  `backfill`. `{:ok, survey, changes}`.
  """
  @spec link(Integrations.target(), String.t(), map(), String.t()) ::
          {:ok, Survey.t(), map()} | {:error, Error.t()}
  def link(target, survey_ref, attrs, created_by) do
    with {:ok, s} <- Surveys.get(target.project_id, survey_ref),
         {:ok, i, inst} <- install(target, attrs[:integration]),
         {:ok, form_id} <- required(attrs[:form_id], "form_id"),
         {:ok, d} <- connector(Forms.definition(inst, form_id)),
         mapping = attrs[:mapping] || propose(d),
         {:ok, mapping} <- validate_mapping(mapping, d),
         {:ok, respondent} <- respondent_attrs(attrs[:respondent] || default_respondent(d)),
         {:ok, link_url, respondent} <- prefill(attrs[:prefill_url], respondent, inst.kind),
         {:ok, questions} <- questions(mapping) do
      now = now_iso()

      ext = %{
        "integration" => i.id,
        "kind" => i.kind,
        "form_id" => d["id"] || form_id,
        "title" => d["title"],
        "url" => d["url"],
        "link_url" => link_url,
        "mapping" => mapping,
        "respondent" => respondent,
        "store_respondent_email" => attrs[:store_respondent_email] == true,
        "cursors" => %{},
        "polled_at" => %{},
        "last_definition_hash" => hash(d),
        "definition_checked_at" => now,
        "pending" => [],
        "changed" => [],
        "push" => watch(i, inst, form_id),
        "linked_at" => now
      }

      {:ok, s2} = s |> Ecto.Changeset.change(questions: questions, external: ext) |> Repo.update()

      if attrs[:backfill] != false, do: start_runs(target, s2, :backfill, created_by)

      {:ok, s2,
       %{
         external: [s.external && s.external["form_id"], ext["form_id"]],
         questions: [length(s.questions), length(questions)]
       }}
    end
  end

  @doc """
  Changes the mapping, respondent, pre-filled link or `store_respondent_email` of a linked survey; the questions are
  rebuilt from the mapping, and `pending` / `changed` are cleared (the admin confirmed the definition).
  """
  @spec update_mapping(Integrations.target(), String.t(), map()) ::
          {:ok, Survey.t(), map()} | {:error, Error.t()}
  def update_mapping(target, survey_ref, attrs) do
    with {:ok, s} <- Surveys.get(target.project_id, survey_ref),
         {:ok, ext} <- linked(s),
         {:ok, _i, inst} <- install(target, ext["integration"]),
         {:ok, d} <- connector(Forms.definition(inst, ext["form_id"])),
         {:ok, mapping} <- validate_mapping(attrs[:mapping] || ext["mapping"], d),
         {:ok, respondent} <- respondent_attrs(attrs[:respondent] || ext["respondent"]),
         {:ok, link_url, respondent} <-
           prefill(attrs[:prefill_url], respondent, ext["kind"], ext["link_url"]),
         {:ok, questions} <- questions(mapping) do
      ext2 =
        Map.merge(ext, %{
          "mapping" => mapping,
          "respondent" => respondent,
          "link_url" => link_url,
          "store_respondent_email" =>
            Map.get(attrs, :store_respondent_email, ext["store_respondent_email"]) == true,
          "pending" => [],
          "changed" => [],
          "last_definition_hash" => hash(d),
          "definition_checked_at" => now_iso()
        })

      {:ok, s2} =
        s |> Ecto.Changeset.change(questions: questions, external: ext2) |> Repo.update()

      {:ok, s2, %{mapping: [length(ext["mapping"]), length(mapping)]}}
    end
  end

  @doc "Unlinks a survey: it becomes native again, keeping its questions and every imported response."
  @spec unlink(Integrations.target(), String.t()) ::
          {:ok, Survey.t(), map()} | {:error, Error.t()}
  def unlink(target, survey_ref) do
    with {:ok, s} <- Surveys.get(target.project_id, survey_ref),
         {:ok, ext} <- linked(s) do
      {:ok, s2} = s |> Ecto.Changeset.change(external: nil) |> Repo.update()
      {:ok, s2, %{external: [ext["form_id"], nil]}}
    end
  end

  defp linked(%Survey{external: %{"integration" => _} = ext}), do: {:ok, ext}

  defp linked(_s),
    do:
      {:error,
       Error.new(:invalid_input, "the survey is not linked to a form", %{reason: "not_linked"})}

  @doc """
  Starts an import run of a linked survey in `target.env_id` (`kind` `:sync` or `:backfill`): an `isr_` run of its
  integration. `conflict` while another import run of that integration runs.
  """
  @spec import_now(Integrations.target(), String.t(), :sync | :backfill, String.t()) ::
          {:ok, Integrations.Run.t()} | {:error, Error.t()}
  def import_now(target, survey_ref, kind, created_by) do
    with {:ok, s} <- Surveys.get(target.project_id, survey_ref),
         {:ok, ext} <- linked(s),
         do:
           Integrations.start_run(
             target,
             ext["integration"],
             kind,
             %{"surveys" => [s.id]},
             created_by
           )
  end

  @doc "Import runs of a linked survey's integration that covered it, newest first (`Ket.Repo.Page`)."
  @spec runs(Integrations.target(), String.t(), keyword()) ::
          {:ok, {[Integrations.Run.t()], String.t() | nil}} | {:error, Error.t()}
  def runs(target, survey_ref, opts) do
    with {:ok, s} <- Surveys.get(target.project_id, survey_ref),
         {:ok, ext} <- linked(s),
         {:ok, {rows, next}} <-
           Integrations.runs(Map.delete(target, :env_id), ext["integration"], opts) do
      env = Map.get(target, :env_id)

      rows =
        for r <- rows,
            r.kind in [:sync, :backfill],
            s.id in List.wrap((r.params || %{})["surveys"]),
            env in [nil, r.env_id],
            do: r

      {:ok, {rows, next}}
    end
  end

  defp start_runs(target, s, kind, created_by) do
    for env_id <- running_envs(s.id) do
      t = %{org_id: target.org_id, project_id: s.project_id, env_id: env_id}

      case Integrations.start_run(
             t,
             s.external["integration"],
             kind,
             %{"surveys" => [s.id]},
             created_by
           ) do
        {:ok, _run} -> :ok
        {:error, e} -> Logger.info("form import run not started: #{e.message}")
      end
    end
  end

  defp running_envs(survey_id),
    do:
      Repo.all(
        from st in SurveyState,
          where: st.survey_id == ^survey_id and st.status in ["active", "paused"],
          select: st.env_id
      )

  # --- mapping ------------------------------------------------------------------------------------------------------

  @doc """
  Validates a mapping against definition `d`: every entry names a question of the form, `type` is a Ket type,
  `skip` or `respondent` (at most one), mapped ids are unique question ids, scales fit their type and choice
  questions have 2..20 choices. Platform questions missing from the mapping are added as `skip`.
  """
  @spec validate_mapping(term(), map()) :: {:ok, [map()]} | {:error, Error.t()}
  def validate_mapping(mapping, d) when is_list(mapping) do
    by_ref = Map.new(d["questions"] || [], &{&1["ref"], &1})
    proposed = Map.new(propose(d), &{&1["ref"], &1})

    entries =
      Enum.map(mapping, fn e ->
        e = Map.new(e, fn {k, v} -> {to_string(k), v} end)
        q = by_ref[e["ref"]]
        base = proposed[e["ref"]] || %{}

        if q,
          do:
            Map.merge(base, %{
              "type" => e["type"] || base["type"],
              "id" => e["id"] || base["id"],
              "title" => e["title"] || base["title"],
              "choices" => merge_choices(base["choices"], e["choices"])
            }),
          else: {:unknown, e["ref"]}
      end)

    seen = MapSet.new(for %{"ref" => r} <- entries, do: r)
    missing = for {r, e} <- proposed, not MapSet.member?(seen, r), do: %{e | "type" => "skip"}

    with :ok <- unknown_refs(entries),
         entries = entries ++ missing,
         :ok <- entry_errors(entries),
         :ok <- unique_ids(entries),
         :ok <- one_respondent(entries) do
      {:ok, entries}
    end
  end

  def validate_mapping(_mapping, _d), do: invalid("mapping is a list of entries", "mapping")

  # the admin may rename choice values; labels come from the form
  defp merge_choices(base, nil), do: base || []

  defp merge_choices(base, given) when is_list(given) do
    values = Map.new(given, fn c -> {c["label"] || c[:label], c["value"] || c[:value]} end)
    for c <- base || [], do: %{c | "value" => values[c["label"]] || c["value"]}
  end

  defp merge_choices(base, _), do: base || []

  defp unknown_refs(entries) do
    case for({:unknown, r} <- entries, do: r) do
      [] ->
        :ok

      refs ->
        invalid(
          "unknown form questions: #{Enum.map_join(refs, ", ", &inspect/1)}",
          "mapping"
        )
    end
  end

  defp entry_errors(entries) do
    case Enum.find_value(entries, &entry_error/1) do
      nil -> :ok
      msg -> invalid(msg, "mapping")
    end
  end

  @doc false
  # why entry `e` cannot be mapped as its type, or nil
  def entry_error(%{"type" => t} = e) when t in @types do
    q = "question #{inspect(e["title"] || e["ref"])}"

    cond do
      t in ~w(skip respondent) ->
        nil

      not (is_binary(e["id"]) and e["id"] =~ @id) ->
        "#{q}: the id must match ^[a-z][a-z0-9_]{0,31}$"

      msg = type_error(t, e) ->
        "#{q}: #{msg}"

      true ->
        nil
    end
  end

  def entry_error(e),
    do: "question #{inspect(e["title"] || e["ref"])}: unknown type #{inspect(e["type"])}"

  defp type_error("nps", e),
    do: if({e["low"], e["high"]} != {0, 10}, do: "NPS needs a 0-10 scale")

  defp type_error("csat", e), do: if(points(e) != 5, do: "CSAT needs a 5-point scale")
  defp type_error("ces", e), do: if(points(e) != 7, do: "CES needs a 7-point scale")

  defp type_error("rating", e),
    do: if(points(e) not in 2..10, do: "a rating needs 2 to 10 points")

  defp type_error(t, e) when t in ~w(single_choice multi_choice) do
    cond do
      length(e["choices"] || []) not in 2..20 -> "a choice question needs 2 to 20 choices"
      not Enum.all?(e["choices"], &valid_value?/1) -> "invalid choice value"
      true -> nil
    end
  end

  defp type_error(_t, _e), do: nil

  defp points(%{"low" => low, "high" => high}) when is_integer(low) and is_integer(high),
    do: high - low + 1

  defp points(_e), do: nil

  defp valid_value?(%{"value" => v}) when is_binary(v), do: v =~ @id
  defp valid_value?(_), do: false

  defp unique_ids(entries) do
    ids = for %{"type" => t, "id" => id} <- entries, t in @ket_types, do: id

    if length(ids) == length(Enum.uniq(ids)),
      do: :ok,
      else: invalid("mapped question ids must be unique", "mapping")
  end

  defp one_respondent(entries) do
    if Enum.count(entries, &(&1["type"] == "respondent")) <= 1,
      do: :ok,
      else: invalid("at most one question holds the respondent", "mapping")
  end

  @doc "The Ket survey questions of a valid mapping (1..20 mapped questions)."
  @spec questions([map()]) :: {:ok, [map()]} | {:error, Error.t()}
  def questions(mapping) do
    mapped = for %{"type" => t} = e <- mapping, t in @ket_types, do: e

    cond do
      mapped == [] ->
        invalid("map at least one question of the form", "mapping")

      length(mapped) > 20 ->
        invalid("at most 20 questions can be mapped", "mapping")

      true ->
        mapped |> Enum.with_index(1) |> Enum.map(&question/1) |> Surveys.validate_questions()
    end
  end

  defp question({e, n}) do
    prompt =
      case String.trim(to_string(e["title"])) do
        "" -> "Question #{n}"
        t -> String.slice(t, 0, 500)
      end

    base = %{"id" => e["id"], "type" => e["type"], "prompt" => prompt, "required" => false}

    case e["type"] do
      "rating" ->
        Map.put(base, "scale", e["high"] - e["low"] + 1)

      t when t in ~w(single_choice multi_choice) ->
        Map.put(
          base,
          "choices",
          for(
            c <- e["choices"],
            do: %{"value" => c["value"], "label" => String.slice(c["label"], 0, 100)}
          )
        )

      _ ->
        base
    end
  end

  defp respondent_attrs(%{} = r) do
    r = Map.new(r, fn {k, v} -> {to_string(k), v} end)
    param = r["param"] || @default_param
    kind = r["kind"] || "app_user_id"

    cond do
      not (is_binary(param) and param =~ @param) ->
        invalid("respondent.param is not a valid parameter name", "respondent")

      kind not in @respondent_kinds ->
        invalid("respondent.kind is app_user_id, distinct_id or email", "respondent")

      true ->
        {:ok, %{"param" => param, "kind" => kind, "signed" => r["signed"] != false}}
    end
  end

  defp respondent_attrs(_), do: invalid("respondent is an object", "respondent")

  # Google and Microsoft Forms: the admin pastes a pre-filled link with `ket-respondent` typed in the question that
  # holds the token; Ket keeps the link without that value and learns the `entry.<n>` parameter from it
  defp prefill(url, respondent, kind, current \\ nil)
  defp prefill(nil, respondent, _kind, current), do: {:ok, current, respondent}
  defp prefill("", respondent, _kind, _current), do: {:ok, nil, respondent}

  defp prefill(url, respondent, _kind, _current) when is_binary(url) do
    with %URI{scheme: s, query: q} = uri when s in ["http", "https"] and is_binary(q) <-
           URI.parse(url),
         params = URI.query_decoder(q) |> Enum.to_list(),
         {param, _} <- Enum.find(params, fn {_k, v} -> String.downcase(v) == @prefill_value end) do
      rest = Enum.reject(params, fn {k, _} -> k == param end)
      base = URI.to_string(%{uri | query: if(rest == [], do: nil, else: URI.encode_query(rest))})
      {:ok, base, Map.put(respondent, "param", param)}
    else
      _ ->
        invalid(
          "the pre-filled link must be an http(s) link with #{@prefill_value} typed in the respondent question",
          "prefill_url"
        )
    end
  rescue
    ArgumentError -> invalid("the pre-filled link is not a valid URL", "prefill_url")
  end

  defp prefill(_url, _respondent, _kind, _current),
    do: invalid("prefill_url is a URL", "prefill_url")

  defp hash(d),
    do:
      :sha256
      |> :crypto.hash(
        Jason.encode!(
          for q <- d["questions"] || [], do: [q["ref"], q["kind"], q["title"], q["choices"]]
        )
      )
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

  # --- push registration --------------------------------------------------------------------------------------------

  defp watch(%Integration{} = i, inst, form_id) do
    case Integrations.inbound(i) do
      nil ->
        %{"status" => "none"}

      e ->
        url = Ket.Webhooks.incoming_url(e)

        url =
          if e.scheme == :url_secret, do: Forms.with_query(url, %{"key" => e.secret}), else: url

        if String.starts_with?(url, "http"),
          do: register(i, inst, form_id, url, e.secret),
          else: %{
            "status" => "manual",
            "url" => url,
            "error" => "set KET_PUBLIC_URL so the platform can reach Ket"
          }
    end
  end

  defp register(i, inst, form_id, url, secret) do
    case Forms.watch(inst, form_id, %{url: url, secret: secret}) do
      :none ->
        %{"status" => "manual", "url" => url}

      {:ok, state} ->
        if s = state["secret"], do: adopt_secret(i, s)
        state |> Map.delete("secret") |> Map.merge(%{"status" => "registered", "at" => now_iso()})

      {:error, msg} ->
        %{"status" => "failed", "url" => url, "error" => msg}
    end
  end

  # the platform chose the signing secret (Formbricks, SurveyMonkey's app keys): the endpoint verifies with it
  defp adopt_secret(i, secret) do
    target = %{org_id: i.org_id, project_id: i.project_id, env_id: i.env_id}
    Integrations.rotate_inbound_secret(target, i.id, secret)
  end

  # --- links and tokens ---------------------------------------------------------------------------------------------

  @doc """
  The per-user link of linked survey `survey_ref` in `target.env_id` for `who` (`%{app_user_id}` or
  `%{anonymous_id}`), with `extra` query parameters: `{:ok, url}`.
  """
  @spec link_url(Integrations.target(), String.t(), map(), map()) ::
          {:ok, String.t()} | {:error, Error.t()}
  def link_url(target, survey_ref, who, extra \\ %{}) do
    with {:ok, s} <- Surveys.get(target.project_id, survey_ref),
         {:ok, ext} <- linked(s),
         {:ok, user} <- who(who) do
      {:ok, url(target.env_id, s, ext, user, extra || %{})}
    end
  end

  defp who(%{app_user_id: a}) when is_binary(a) and a != "", do: {:ok, {"u", a}}
  defp who(%{anonymous_id: a}) when is_binary(a) and a != "", do: {:ok, {"a", a}}
  defp who(_), do: invalid("app_user_id or anonymous_id is required", "user")

  @doc ~s<The link of linked survey `s` in `env_id` for `{"u" | "a", id}` (the evaluate response, `link_url/4`).>
  @spec url(String.t(), Survey.t(), map(), {String.t(), String.t()}, map()) :: String.t()
  def url(env_id, s, ext, {kind, id}, extra \\ %{}) do
    r = ext["respondent"] || %{}

    value = if r["signed"] != false, do: token(env_id, s.id, {kind, id}), else: id
    extra = Map.new(extra, fn {k, v} -> {to_string(k), to_string(v)} end)
    params = Map.put(extra, r["param"] || @default_param, value)
    base = ext["link_url"] || ext["url"] || ""

    case Forms.link_style(ext["kind"]) do
      :hash ->
        sep = if String.contains?(base, "#"), do: "&", else: "#"
        base <> sep <> URI.encode_query(params)

      :query ->
        Forms.with_query(base, params)
    end
  end

  @doc """
  The links of every form-linked survey of `project_id` for `who` in `env_id`, by survey key (the message template
  variable `survey_link`).
  """
  @spec links(String.t(), String.t(), {String.t(), String.t()}) :: %{String.t() => String.t()}
  def links(env_id, project_id, who) do
    from(s in Survey,
      where: s.project_id == ^project_id and not is_nil(s.external) and is_nil(s.archived_at)
    )
    |> Repo.all()
    |> Map.new(&{&1.key, url(env_id, &1, &1.external, who)})
  end

  @doc ~s<A respondent token for `{"u" | "a", id}` in `env_id` and survey `survey_id`.>
  @spec token(String.t(), String.t(), {String.t(), String.t()}) :: String.t()
  def token(env_id, survey_id, {kind, id}),
    do: "ket_rt_" <> Plug.Crypto.encrypt(secret(), salt(env_id, survey_id), [kind, id])

  @doc ~s<The user a respondent token names: `{:ok, {"u" | "a", id}}` or `:error`.>
  @spec verify_token(String.t(), String.t(), term()) :: {:ok, {String.t(), String.t()}} | :error
  def verify_token(env_id, survey_id, "ket_rt_" <> t) do
    case Plug.Crypto.decrypt(secret(), salt(env_id, survey_id), t, max_age: :infinity) do
      {:ok, [kind, id]} when kind in ["u", "a"] and is_binary(id) -> {:ok, {kind, id}}
      _ -> :error
    end
  end

  def verify_token(_env_id, _survey_id, _t), do: :error

  defp salt(env_id, survey_id), do: "#{@salt}:#{env_id}:#{survey_id}"

  defp secret,
    do:
      Application.get_env(:ket, :boot, [])[:secret_key_base] || "ket-dev-respondent-token-secret"

  # --- the import --------------------------------------------------------------------------------------------------

  @doc """
  An import run (the form kinds' `sync/3`, `Ket.Integrations.perform_run/1`): the surveys linked to `inst` named in
  `params.surveys` (all of them without it), in `inst.env_id` (every env where each runs, without one). `:backfill`
  starts from the beginning and fires no hooks. `{:ok, stats, cursor}` (the install's cursor unchanged).
  """
  def sync(inst, %{kind: kind, params: params}, _opts) do
    ids = (params || %{})["surveys"]

    stats =
      for s <- linked_surveys(inst),
          ids == nil or s.id in ids,
          env_id <- envs(s, inst.env_id),
          reduce: zero() do
        acc -> add(acc, sync_survey(inst, env_id, s, kind == :backfill))
      end

    {:ok, stats, inst.cursor || %{}}
  end

  @doc "A verified push to a form kind's inbound endpoint (the kinds' `receive/3`)."
  def receive(inst, request, _opts) do
    case Forms.push(inst, request) do
      {:ok, {:responses, form_id, rs}} ->
        {:ok, each_target(inst, form_id, fn s, env -> import_all(env, s, inst, rs, false) end)}

      {:ok, {:fetch, form_id, ids}} ->
        rs = for id <- ids, {:ok, r} <- [Forms.response(inst, form_id, id)], do: r
        {:ok, each_target(inst, form_id, fn s, env -> import_all(env, s, inst, rs, false) end)}

      {:ok, {:poll, form_id}} ->
        {:ok, each_target(inst, form_id, fn s, env -> sync_survey(inst, env, s, false) end)}

      {:ok, {:definition, form_id}} ->
        for s <- linked_surveys(inst),
            s.external["form_id"] == form_id,
            do: refresh_definition(inst, s, true)

        {:ok, zero()}

      {:ok, :ignore} ->
        {:ok, zero()}

      {:error, msg} ->
        {:error, msg}
    end
  end

  defp each_target(inst, form_id, fun) do
    for s <- linked_surveys(inst),
        s.external["form_id"] == form_id,
        env_id <- envs(s, inst.env_id),
        reduce: zero() do
      acc -> add(acc, fun.(Repo.get!(Survey, s.id), env_id))
    end
  end

  # the surveys linked to install `inst` in the projects it serves
  defp linked_surveys(inst) do
    projects =
      case inst.project_id do
        nil -> for p <- Tenancy.list_projects(inst.org_id), do: p.id
        p -> [p]
      end

    from(s in Survey,
      where: s.project_id in ^projects and not is_nil(s.external) and is_nil(s.archived_at),
      order_by: s.id
    )
    |> Repo.all()
    |> Enum.filter(&(&1.external["integration"] == inst.id))
  end

  defp envs(s, nil), do: running_envs(s.id)
  defp envs(s, env_id), do: if(env_id in running_envs(s.id), do: [env_id], else: [])

  defp sync_survey(inst, env_id, s, backfill?) do
    s = refresh_definition(inst, s, false)
    s = renew(inst, s)
    ext = s.external
    cursor = if backfill?, do: %{}, else: get_in(ext, ["cursors", env_id]) || %{}

    {stats, cursor, error} = pages(inst, env_id, s, cursor, backfill?, @max_pages, zero())

    save(s.id, fn e ->
      e
      |> put_in_map("cursors", env_id, cursor)
      |> put_in_map("polled_at", env_id, now_iso())
      |> put_in_map("last_import_at", env_id, now_iso())
      |> Map.put("last_error", error)
      |> then(&if stats["imported"] > 0, do: Map.put(&1, "last_response_at", now_iso()), else: &1)
    end)

    if error, do: Map.update!(stats, "failed", &(&1 + 1)), else: stats
  end

  defp pages(_inst, _env, _s, cursor, _backfill?, 0, acc), do: {acc, cursor, nil}

  defp pages(inst, env_id, s, cursor, backfill?, n, acc) do
    case Forms.responses(inst, s.external["form_id"], cursor) do
      {:ok, rs, cursor2, more?} ->
        acc = add(acc, import_all(env_id, s, inst, rs, backfill?))

        if more? and rs != [],
          do: pages(inst, env_id, s, cursor2, backfill?, n - 1, acc),
          else: {acc, cursor2, nil}

      {:error, msg} ->
        {acc, cursor, msg}
    end
  end

  defp import_all(env_id, s, inst, rs, backfill?) do
    Enum.reduce(rs, zero(), fn r, acc ->
      case import_one(env_id, s, inst, r, backfill?) do
        {:ok, what} -> Map.update!(acc, what, &(&1 + 1))
        {:error, _msg} -> Map.update!(acc, "failed", &(&1 + 1))
      end
    end)
  end

  @doc """
  Imports one platform response `r` into survey `s` in `env_id`: `{:ok, "imported" | "duplicates" | "updated" |
  "skipped"}` or `{:error, message}`.
  """
  def import_one(env_id, %Survey{external: ext} = s, inst, r, backfill?) do
    # platforms that keep hidden fields among the answers (Formbricks): the respondent token never reaches raw
    platform = Map.delete(r["answers"] || %{}, get_in(ext, ["respondent", "param"]))
    {answers, raw} = convert(ext["mapping"] || [], platform, ext["changed"] || [])
    {who, unlinked, verified?} = respondent(env_id, s, ext, r)

    if answers == %{} do
      {:ok, "skipped"}
    else
      f = %{
        id: uuid8([inst.id, ext["form_id"], to_string(r["id"])]),
        source: "survey",
        import: record(inst, ext, r, raw, backfill?, unlinked),
        metadata: %{"survey_id" => s.id, "answers" => answers},
        email: email(ext, who, r),
        app_user_id: who[:app_user_id],
        anonymous_id: who[:anonymous_id]
      }

      case Ingest.create(env_id, f,
             verified: verified?,
             with_row: true,
             at: submitted_at(r["submitted_at"])
           ) do
        {:ok, %{duplicate: false}} -> {:ok, "imported"}
        {:ok, %{duplicate: true, id: id, row: row}} -> {:ok, edited(id, row)}
        {:error, %Error{message: m}} -> {:error, m}
      end
    end
  end

  # `metadata.import` of a response
  defp record(inst, ext, r, raw, backfill?, unlinked) do
    %{
      "integration" => inst.id,
      "platform" => inst.kind,
      "form_id" => ext["form_id"],
      "response_id" => to_string(r["id"]),
      "submitted_at" => r["submitted_at"],
      "raw" => raw
    }
    |> then(&if backfill?, do: Map.put(&1, "backfill", true), else: &1)
    |> then(&if unlinked, do: Map.put(&1, "unlinked_reason", unlinked), else: &1)
  end

  # the platform's respondent email is kept only when the survey asks for it (or the respondent is the email)
  defp email(_ext, %{email: e}, _r), do: e
  defp email(%{"store_respondent_email" => true}, _who, r), do: r["email"]
  defp email(_ext, _who, _r), do: nil

  defp submitted_at(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> if DateTime.compare(dt, DateTime.utc_now()) == :gt, do: nil, else: dt
      _ -> nil
    end
  end

  defp submitted_at(_), do: nil

  # an edited response (Formbricks, SurveyMonkey, Google Forms edits): the stored row takes the new answers
  defp edited(id, row) do
    case Repo.get(Entry, id) do
      %Entry{metadata: meta} = e when is_map(meta) ->
        if meta["answers"] == row.metadata["answers"] do
          "duplicates"
        else
          e
          |> Ecto.Changeset.change(
            metadata: Map.merge(meta, Map.take(row.metadata, ["answers", "import"])),
            rating: row.rating,
            rating_scale: row.rating_scale,
            message: row.message,
            updated_at: DateTime.utc_now()
          )
          |> Repo.update!()

          {:ok, _} = Oban.insert(Submitted.new(%{id: id, mirror_only: true}))
          "updated"
        end

      _ ->
        "duplicates"
    end
  end

  @doc false
  # UUIDv8 (RFC 9562) of the parts: the dedupe key of one platform response
  def uuid8(parts) do
    <<a::48, _::4, b::12, _::2, c::62, _::binary>> =
      :crypto.hash(:sha256, Enum.join(parts, <<0>>))

    Ecto.UUID.load!(<<a::48, 8::4, b::12, 2::2, c::62>>)
  end

  @doc """
  Converts platform answers through a mapping: `{answers, raw}`, the Ket answers by question id and the answers of
  unmapped (or unconvertible, or `changed`) questions by platform ref, at most 64 KiB of them.
  """
  @spec convert([map()], map(), [String.t()]) :: {map(), map()}
  def convert(mapping, answers, changed \\ []) do
    by_ref = Map.new(mapping, &{&1["ref"], &1})

    {ket, raw} =
      Enum.reduce(answers, {%{}, %{}}, fn {ref, v}, {ket, raw} ->
        e = by_ref[ref]

        case e && e["type"] in @ket_types && ref not in changed && value(e, v) do
          nil -> {ket, Map.put(raw, ref, v)}
          false -> {ket, if(e && e["type"] == "respondent", do: raw, else: Map.put(raw, ref, v))}
          v2 -> {Map.put(ket, e["id"], v2), raw}
        end
      end)

    {ket, cap(raw)}
  end

  defp cap(raw) do
    if byte_size(Jason.encode!(raw)) <= @max_raw do
      raw
    else
      {kept, _} = Enum.reduce(raw, {%{}, 2}, &keep/2)
      kept
    end
  end

  defp keep({k, v}, {acc, size}) do
    n = byte_size(Jason.encode!(%{k => v}))
    if size + n <= @max_raw, do: {Map.put(acc, k, v), size + n}, else: {acc, size}
  end

  # a platform value as the Ket answer of entry `e`, or nil
  defp value(%{"type" => "nps"}, v), do: in_range(Forms.int(v), 0, 10)

  defp value(%{"type" => t, "low" => low} = e, v) when t in ~w(csat ces rating) do
    case Forms.int(v) do
      n when is_integer(n) -> in_range(n - low + 1, 1, e["high"] - low + 1)
      _ -> nil
    end
  end

  defp value(%{"type" => "single_choice"} = e, v) do
    case v do
      [one] -> choice(e, one)
      one when is_binary(one) -> choice(e, one)
      _ -> nil
    end
  end

  defp value(%{"type" => "multi_choice"} = e, v) do
    case v |> List.wrap() |> Enum.map(&choice(e, &1)) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] -> nil
      vs -> vs
    end
  end

  defp value(%{"type" => "open_text"}, v) do
    case v do
      s when is_binary(s) -> if String.trim(s) == "", do: nil, else: s
      n when is_number(n) or is_boolean(n) -> to_string(n)
      [_ | _] = l -> if Enum.all?(l, &is_binary/1), do: Enum.join(l, ", ")
      _ -> nil
    end
  end

  defp value(_e, _v), do: nil

  defp in_range(n, low, high) when is_integer(n) and n >= low and n <= high, do: n
  defp in_range(_n, _low, _high), do: nil

  defp choice(e, label) when is_binary(label) do
    Enum.find_value(e["choices"] || [], fn c ->
      if c["label"] == label or String.downcase(c["label"]) == String.downcase(label),
        do: c["value"]
    end)
  end

  defp choice(_e, _v), do: nil

  # {who, unlinked_reason, verified?}: who is %{app_user_id | anonymous_id | email}
  defp respondent(env_id, s, ext, r) do
    resp = ext["respondent"] || %{}

    case respondent_value(ext, r) do
      v when is_binary(v) and v != "" -> who(env_id, s, resp, v)
      _ -> {%{}, "missing", false}
    end
  end

  # the hidden field, else the answer of the question mapped as `respondent` (Google Forms' pre-filled question)
  defp respondent_value(ext, r) do
    held = Enum.find(ext["mapping"] || [], &(&1["type"] == "respondent"))
    hidden = (r["hidden"] || %{})[get_in(ext, ["respondent", "param"])]
    value = hidden || (held && (r["answers"] || %{})[held["ref"]])
    value = if is_list(value), do: List.first(value), else: value
    if is_binary(value), do: String.trim(value)
  end

  # a raw value, claimed, not verified
  defp who(_env_id, _s, %{"signed" => false} = resp, value) do
    case resp["kind"] do
      "distinct_id" -> {%{anonymous_id: String.slice(value, 0, 200)}, nil, false}
      "email" -> {%{email: String.slice(value, 0, 254)}, "email_only", false}
      _ -> {%{app_user_id: String.slice(value, 0, 200)}, nil, false}
    end
  end

  defp who(env_id, s, _resp, value) do
    case verify_token(env_id, s.id, value) do
      {:ok, {"u", id}} -> {%{app_user_id: id}, nil, true}
      {:ok, {"a", id}} -> {%{anonymous_id: id}, nil, true}
      :error -> {%{}, "invalid_token", false}
    end
  end

  # --- definitions and watches --------------------------------------------------------------------------------------

  # 14 §10.2: a changed definition re-runs the proposal: new questions are added as skip and flagged (`pending`),
  # removed ones keep their history, a mapped question whose platform type changed stops importing (`changed`)
  defp refresh_definition(inst, s, force?) do
    ext = s.external

    if force? or stale?(ext["definition_checked_at"]) do
      case Forms.definition(inst, ext["form_id"]) do
        {:ok, d} -> save(s.id, &definition_changes(&1, d))
        {:error, msg} -> save(s.id, &Map.put(&1, "last_error", msg))
      end
    else
      s
    end
  end

  defp definition_changes(ext, d) do
    h = hash(d)
    ext = Map.put(ext, "definition_checked_at", now_iso())

    if h == ext["last_definition_hash"], do: ext, else: changes(ext, d, h)
  end

  defp changes(ext, d, h) do
    by_ref = Map.new(ext["mapping"] || [], &{&1["ref"], &1})
    new = for e <- propose(d), not Map.has_key?(by_ref, e["ref"]), do: %{e | "type" => "skip"}

    changed =
      for q <- d["questions"] || [],
          e = by_ref[q["ref"]],
          e["type"] in @ket_types and e["kind"] != q["kind"],
          do: q["ref"]

    Map.merge(ext, %{
      "mapping" => (ext["mapping"] || []) ++ new,
      "pending" => Enum.uniq((ext["pending"] || []) ++ Enum.map(new, & &1["ref"])),
      "changed" => Enum.uniq((ext["changed"] || []) ++ changed),
      "last_definition_hash" => h
    })
  end

  defp stale?(nil), do: true

  defp stale?(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _} -> DateTime.diff(DateTime.utc_now(), at) >= @definition_every_s
      _ -> true
    end
  end

  # Google Forms watches lapse after 7 days: renewed a day before
  defp renew(
         inst,
         %Survey{external: %{"push" => %{"status" => "registered", "expires_at" => exp} = push}} =
           s
       )
       when is_binary(exp) do
    with {:ok, at, _} <- DateTime.from_iso8601(exp),
         true <- DateTime.diff(at, DateTime.utc_now()) < @renew_before_s,
         {:ok, push2} <- Forms.renew(inst, s.external["form_id"], push) do
      save(s.id, &Map.put(&1, "push", Map.merge(push, push2)))
    else
      {:error, msg} ->
        save(s.id, &Map.put(&1, "push", Map.merge(push, %{"status" => "failed", "error" => msg})))

      _ ->
        s
    end
  end

  defp renew(_inst, s), do: s

  # updates the stored `external` of survey `id` from its current value (no lost writes from a stale copy)
  defp save(id, fun) do
    case Repo.get(Survey, id) do
      %Survey{external: %{} = ext} = s ->
        s |> Ecto.Changeset.change(external: fun.(ext)) |> Repo.update!()

      s ->
        s
    end
  end

  defp put_in_map(map, key, k, v), do: Map.put(map, key, Map.put(map[key] || %{}, k, v))

  # --- polling ------------------------------------------------------------------------------------------------------

  @doc """
  Starts the due poll runs (the 5-minute job): one `sync` run per (integration, env) of the linked surveys whose
  platform interval has passed since their last poll in that env. Returns how many runs started.
  """
  @spec poll_due(DateTime.t()) :: non_neg_integer()
  def poll_due(now \\ DateTime.utc_now()) do
    from(s in Survey,
      join: st in SurveyState,
      on: st.survey_id == s.id,
      where:
        not is_nil(s.external) and is_nil(s.archived_at) and st.status in ["active", "paused"],
      select: {s, st.env_id}
    )
    |> Repo.all()
    |> Enum.filter(fn {s, env_id} -> due?(s.external, env_id, now) end)
    |> Enum.group_by(
      fn {s, env_id} -> {s.project_id, s.external["integration"], env_id} end,
      &elem(&1, 0).id
    )
    |> Enum.count(fn {{project_id, int, env_id}, ids} ->
      start_poll(project_id, int, env_id, ids)
    end)
  end

  defp due?(ext, env_id, now) do
    case get_in(ext, ["polled_at", env_id]) do
      nil ->
        true

      iso ->
        case DateTime.from_iso8601(iso) do
          {:ok, at, _} -> DateTime.diff(now, at) >= Forms.poll_minutes(ext["kind"]) * 60 - 30
          _ -> true
        end
    end
  end

  defp start_poll(project_id, int, env_id, ids) do
    with %{org_id: org_id} <- Tenancy.get_project(project_id),
         target = %{org_id: org_id, project_id: project_id, env_id: env_id},
         {:ok, _run} <- Integrations.start_run(target, int, :sync, %{"surveys" => ids}, "system") do
      true
    else
      _ -> false
    end
  end

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp install(target, ref) when is_binary(ref) do
    with {:ok, i} <- Integrations.get(target, ref),
         :ok <- form_install(i),
         {:ok, inst} <- Integrations.resolved(i, Map.get(target, :env_id)) do
      {:ok, i, inst}
    end
  end

  defp install(_target, _ref), do: invalid("integration is required", "integration")

  defp form_install(%Integration{kind: kind, provides: provides}) do
    cond do
      Forms.module(kind) == nil ->
        invalid("#{kind} is not a form platform", "not_form_platform")

      Forms.capability() not in provides ->
        invalid("the integration does not provide survey_source", "unsupported_capability")

      true ->
        :ok
    end
  end

  defp connector({:ok, v}), do: {:ok, v}
  defp connector({:error, msg}), do: {:error, Error.new(:connector_error, to_string(msg))}

  defp required(v, _k) when is_binary(v) and v != "", do: {:ok, v}
  defp required(_v, k), do: invalid("#{k} is required", k)

  defp zero,
    do: %{"imported" => 0, "duplicates" => 0, "updated" => 0, "skipped" => 0, "failed" => 0}

  defp add(a, b), do: Map.merge(a, b, fn _k, x, y -> x + y end)

  defp now_iso, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp invalid(msg, reason), do: {:error, Error.new(:invalid_input, msg, %{reason: reason})}
end
