defmodule Ket.Integrations.Kinds.Forms.LimeSurvey do
  @moduledoc """
  Kind `limesurvey` (14 §11.1): a self-hosted LimeSurvey's RemoteControl 2 JSON-RPC API (`api_url`, the site root;
  RPC enabled in the global settings), a `username` and its `password`. LimeSurvey has no push: Ket polls every
  5 minutes, resuming from the last response id it imported (`iFromResponseID`).

  Definitions from `list_questions` and `get_question_properties` (answer options), by question code: list (`L`,
  `!`, `O`) → single choice, or a scale when its options are the numbers low..high (0..10 under an NPS title → NPS),
  `M` / `P` multiple choice → multi choice (subquestion texts), `5` five point → rating 1..5, `T` / `U` → open text;
  arrays, ranking, uploads and equations are not mapped. Short text (`S`) questions whose code names `ket`,
  `user` or `respondent` are the hidden fields (fill them from the URL with the survey's panel integration).
  Responses from `export_responses` (JSON, completed only, answer codes as headings, labels as values).
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Forms

  alias Ket.Integrations.Forms

  @single ~w(L ! O)
  @multi ~w(M P)
  @text ~w(T U)
  @skip ~w(A B C E F H 1 : ; R | * X Q K N D G Y I)

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "LimeSurvey",
      category: :forms,
      description: "LimeSurvey surveys and their responses as Ket surveys.",
      docs: "docs/guides/form-platforms.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "api_url" => %{
          "type" => "string",
          "format" => "uri",
          "maxLength" => 512,
          "title" => "LimeSurvey URL"
        },
        "username" => %{"type" => "string", "maxLength" => 256, "title" => "Username"},
        "password" => %{
          "type" => "string",
          "maxLength" => 512,
          "writeOnly" => true,
          "title" => "Password"
        }
      },
      "required" => ["api_url", "username", "password"]
    }

  @impl Ket.Integrations.Kind
  def capabilities, do: ["survey_source"]

  @impl Ket.Integrations.Kind
  def test(inst, opts), do: Forms.test(inst, opts)

  @impl Ket.Integrations.Kind
  def health(_inst, _opts), do: :skip

  @impl Ket.Integrations.Kind
  def sync(inst, args, opts), do: Forms.sync(inst, args, opts)

  @impl Ket.Integrations.Kind
  def receive(inst, request, opts), do: Forms.receive(inst, request, opts)

  @impl Ket.Integrations.Forms
  def poll_minutes, do: 5

  @impl Ket.Integrations.Forms
  def link_style, do: :query

  defp root(inst), do: String.trim_trailing(inst.config["api_url"] || "", "/")

  # --- JSON-RPC -----------------------------------------------------------------------------------------------------

  defp rpc(inst, method, params) do
    url = root(inst) <> "/index.php/admin/remotecontrol"
    body = %{"method" => method, "params" => params, "id" => 1}

    case Forms.request("POST", url, [], json: body) do
      {:ok, %{body: %{"error" => nil, "result" => %{"status" => s}}}} when is_binary(s) ->
        {:error, "LimeSurvey: " <> s}

      {:ok, %{body: %{"error" => nil, "result" => r}}} ->
        {:ok, r}

      {:ok, %{body: %{"error" => e}}} ->
        {:error, "LimeSurvey: #{inspect(e)}"}

      {:ok, _} ->
        {:error, "LimeSurvey returned an unexpected response"}

      error ->
        error
    end
  end

  defp session(inst, fun) do
    case rpc(inst, "get_session_key", [inst.config["username"], inst.credentials["password"]]) do
      {:ok, key} when is_binary(key) ->
        try do
          fun.(key)
        after
          rpc(inst, "release_session_key", [key])
        end

      {:ok, _} ->
        {:error, "LimeSurvey refused the login"}

      error ->
        error
    end
  end

  @impl Ket.Integrations.Forms
  def forms(inst, _opts) do
    session(inst, fn key ->
      with {:ok, list} when is_list(list) <- rpc(inst, "list_surveys", [key]) do
        {:ok,
         for(
           s <- list,
           do: %{
             "id" => to_string(s["sid"]),
             "title" => s["surveyls_title"],
             "url" => link(inst, s["sid"])
           }
         )}
      end
    end)
  end

  defp link(inst, sid), do: root(inst) <> "/index.php/#{sid}"

  @impl Ket.Integrations.Forms
  def definition(inst, form_id, _opts) do
    session(inst, fn key ->
      with {:ok, qs} when is_list(qs) <- rpc(inst, "list_questions", [key, Forms.int(form_id)]),
           {:ok, props} <- survey_props(inst, key, form_id) do
        top = Enum.filter(qs, &(to_string(&1["parent_qid"]) in ["0", ""]))
        subs = Enum.group_by(qs -- top, &to_string(&1["parent_qid"]))

        {:ok,
         %{
           "id" => form_id,
           "title" => props["surveyls_title"],
           "url" => link(inst, form_id),
           "questions" =>
             for(
               q <- Enum.sort_by(top, &Forms.int(&1["question_order"] || 0)),
               x = question(inst, key, q, subs),
               do: x
             ),
           "hidden" => for(q <- top, hidden?(q), do: q["title"])
         }}
      end
    end)
  end

  defp survey_props(inst, key, form_id) do
    case rpc(inst, "get_language_properties", [key, Forms.int(form_id), ["surveyls_title"]]) do
      {:ok, %{} = p} -> {:ok, p}
      _ -> {:ok, %{}}
    end
  end

  defp hidden?(q), do: q["type"] == "S" and to_string(q["title"]) =~ ~r/ket|user|respondent/i

  defp question(inst, key, %{"title" => code, "type" => type} = q, subs) do
    title = q["question"] |> to_string() |> String.replace(~r/<[^>]*>/, "") |> String.trim()

    case classify(type, q, title, {inst, key, subs}) do
      nil -> nil
      {suggest, extra} -> Forms.question(code, title, type, suggest, extra)
    end
  end

  defp classify(t, q, title, {inst, key, _subs}) when t in @single do
    labels = options(inst, key, q["qid"])

    case numeric(labels) do
      {low, high} -> Forms.scaled(title, low, high)
      nil -> {"single_choice", %{"choices" => labels}}
    end
  end

  defp classify(t, q, _title, {_inst, _key, subs}) when t in @multi do
    sq = for s <- subs[to_string(q["qid"])] || [], do: s["question"]
    {"multi_choice", %{"choices" => sq, "codes" => subcodes(subs, q)}}
  end

  defp classify("5", _q, title, _ctx), do: Forms.scaled(title, 1, 5)
  defp classify(t, _q, _title, _ctx) when t in @text, do: {"open_text", %{}}

  defp classify("S", q, _title, _ctx),
    do: {if(hidden?(q), do: "respondent", else: "open_text"), %{}}

  defp classify(t, _q, _title, _ctx) when t in @skip, do: {"skip", %{}}
  defp classify(_t, _q, _title, _ctx), do: nil

  defp subcodes(subs, q),
    do: for(s <- subs[to_string(q["qid"])] || [], into: %{}, do: {s["title"], s["question"]})

  defp options(inst, key, qid) do
    case rpc(inst, "get_question_properties", [key, Forms.int(qid), ["answeroptions"]]) do
      {:ok, %{"answeroptions" => %{} = opts}} ->
        opts
        |> Enum.sort_by(fn {_c, o} -> Forms.int(o["order"] || 0) end)
        |> Enum.map(fn {_c, o} -> o["answer"] end)

      _ ->
        []
    end
  end

  defp numeric(labels) do
    ns = Enum.map(labels, &Forms.int/1)

    if ns != [] and Enum.all?(ns, &is_integer/1) and ns == Enum.to_list(hd(ns)..List.last(ns)//1),
      do: {hd(ns), List.last(ns)}
  end

  # shortcut: one export from the cursor to the newest response; page with iToResponseID if surveys get very large
  @impl Ket.Integrations.Forms
  def responses(inst, form_id, cursor, opts) do
    from = cursor["after_id"] && cursor["after_id"] + 1

    with {:ok, d} <- definition(inst, form_id, opts) do
      session(inst, fn key ->
        params = [key, Forms.int(form_id), "json", nil, "complete", "code", "long", from]
        exported(rpc(inst, "export_responses", params), d, cursor)
      end)
    end
  end

  defp exported({:ok, b64}, d, cursor) when is_binary(b64) do
    rs = b64 |> Base.decode64!() |> Jason.decode!() |> Map.get("responses", []) |> flatten()
    last = rs |> Enum.map(&Forms.int(&1["id"])) |> Enum.max(fn -> nil end)
    cursor = if last, do: %{"after_id" => last}, else: cursor
    {:ok, Enum.map(rs, &to_response(&1, d)), cursor, false}
  end

  defp exported({:error, "LimeSurvey: No " <> _}, _d, cursor), do: {:ok, [], cursor, false}
  defp exported(other, _d, _cursor), do: other

  # older LimeSurvey: `[%{"<id>" => response}]`; newer: `[response]`
  defp flatten(list) do
    Enum.flat_map(list, fn
      %{"id" => _} = r -> [r]
      %{} = m -> Map.values(m)
    end)
  end

  defp to_response(r, d) do
    answers =
      for q <- d["questions"], q["suggest"] not in ["skip", "respondent"], into: %{} do
        {q["ref"], answer(r, q)}
      end

    %{
      "id" => to_string(r["id"]),
      "submitted_at" => Forms.iso(r["submitdate"]),
      "answers" => answers,
      "hidden" => Map.new(d["hidden"], &{&1, r[&1]}),
      "email" => nil
    }
  end

  defp answer(r, %{"ref" => code, "codes" => %{} = codes}) do
    for {sq, label} <- codes, r["#{code}[#{sq}]"] in ["Y", "Yes"], do: label
  end

  defp answer(r, %{"ref" => code}), do: Forms.int(r[code])
end
