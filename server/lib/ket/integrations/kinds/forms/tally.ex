defmodule Ket.Integrations.Kinds.Forms.Tally do
  @moduledoc """
  Kind `tally` (14 §11.1): an API key (Bearer, user-wide, no scopes), 100 requests a minute.

  Definitions from `GET /forms/{id}` `blocks[]`, grouped by `groupUuid` (a question is its title block plus its
  input or option blocks): `LINEAR_SCALE` (`start` / `end`, 0..10 under an NPS title → NPS), `RATING` (`stars`) →
  rating, `MULTIPLE_CHOICE_OPTION` / `DROPDOWN_OPTION` → single, `CHECKBOX` / `MULTI_SELECT_OPTION` → multi,
  `INPUT_TEXT`, `TEXTAREA`, `INPUT_EMAIL`, `INPUT_NUMBER`, `INPUT_DATE`, `INPUT_LINK` → open text; `MATRIX`,
  `RANKING_OPTION` and uploads are not mapped; `HIDDEN_FIELDS` lists the hidden fields. Responses from
  `GET /forms/{id}/submissions?afterId=&limit=500` (the cursor is the last submission id); choice values given as
  option ids are read back to labels through the reply's `questions`. Webhooks: `POST /webhooks` with the endpoint's
  secret as `signingSecret`, event `FORM_RESPONSE`, verified by the `tally` scheme (`Tally-Signature`, computed by
  Tally over the re-serialized JSON, so both forms are checked). Links: `?ket_respondent=<token>` (a hidden field).
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Forms

  alias Ket.Integrations.Forms

  @page 500
  @text ~w(INPUT_TEXT TEXTAREA INPUT_EMAIL INPUT_NUMBER INPUT_DATE INPUT_TIME INPUT_LINK INPUT_PHONE_NUMBER)
  @single ~w(MULTIPLE_CHOICE_OPTION DROPDOWN_OPTION MULTIPLE_CHOICE DROPDOWN)
  @multi ~w(CHECKBOX CHECKBOXES MULTI_SELECT_OPTION MULTI_SELECT)
  @skip ~w(MATRIX RANKING_OPTION RANKING FILE_UPLOAD SIGNATURE PAYMENT)

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Tally",
      category: :forms,
      description: "Tally forms and their responses as Ket surveys.",
      inbound: [scheme: :tally],
      docs: "docs/guides/form-platforms.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "api_key" => %{
          "type" => "string",
          "maxLength" => 512,
          "writeOnly" => true,
          "title" => "API key"
        }
      },
      "required" => ["api_key"]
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

  defp headers(inst), do: [{"authorization", "Bearer " <> (inst.credentials["api_key"] || "")}]

  defp get(inst, path, query \\ %{}),
    do:
      "GET"
      |> Forms.request(Forms.base("tally") <> path, headers(inst), query: query)
      |> Forms.body("Tally")

  @impl Ket.Integrations.Forms
  def forms(inst, _opts) do
    with {:ok, body} <- get(inst, "/forms", %{"limit" => 500}) do
      items = if is_list(body), do: body, else: List.wrap(body["items"])

      {:ok,
       for(
         f <- items,
         do: %{"id" => f["id"], "title" => f["name"], "url" => "https://tally.so/r/#{f["id"]}"}
       )}
    end
  end

  @impl Ket.Integrations.Forms
  def definition(inst, form_id, _opts) do
    with {:ok, f} <- get(inst, "/forms/" <> URI.encode_www_form(form_id)) do
      blocks = List.wrap(f["blocks"])

      {:ok,
       %{
         "id" => f["id"] || form_id,
         "title" => f["name"],
         "url" => "https://tally.so/r/#{f["id"] || form_id}",
         "questions" => questions(blocks),
         "hidden" =>
           for(
             %{"type" => "HIDDEN_FIELDS", "payload" => p} <- blocks,
             h <- List.wrap(p["hiddenFields"]),
             do: h["name"]
           )
       }}
    end
  end

  # blocks in order: a title block names the question whose input blocks follow it
  defp questions(blocks) do
    {qs, _title} =
      Enum.reduce(blocks, {[], nil}, fn b, {acc, title} ->
        p = b["payload"] || %{}

        cond do
          b["type"] in ["TITLE", "QUESTION"] ->
            {acc, text(p["html"] || p["title"] || p["text"])}

          b["type"] in ["HIDDEN_FIELDS", "FORM_TITLE", "TEXT", "PAGE_BREAK", "THANK_YOU_PAGE"] ->
            {acc, title}

          true ->
            {add(acc, b, title || text(p["label"] || p["placeholder"])), title}
        end
      end)

    qs |> Enum.reverse() |> Enum.map(fn {_g, q} -> q end)
  end

  defp add([{g, q} | rest], %{"groupUuid" => g} = b, _title) when is_binary(g) do
    [{g, Map.update!(q, "choices", &(&1 ++ option(b)))} | rest]
  end

  defp add(acc, b, title) do
    g = b["groupUuid"] || b["uuid"]

    case classify(b["type"], b, title) do
      nil -> acc
      {suggest, extra} -> [{g, Forms.question(g, title, b["type"], suggest, extra)} | acc]
    end
  end

  defp classify("LINEAR_SCALE", b, title),
    do: Forms.scaled(title, b["payload"]["start"] || 0, b["payload"]["end"] || 10)

  defp classify("RATING", b, title), do: Forms.scaled(title, 1, b["payload"]["stars"] || 5)
  defp classify(t, b, _title) when t in @single, do: {"single_choice", %{"choices" => option(b)}}
  defp classify(t, b, _title) when t in @multi, do: {"multi_choice", %{"choices" => option(b)}}
  defp classify(t, _b, _title) when t in @text, do: {"open_text", %{}}
  defp classify(t, _b, _title) when t in @skip, do: {"skip", %{}}
  defp classify(_t, _b, _title), do: nil

  defp option(%{"payload" => %{"text" => t}}) when is_binary(t), do: [t]
  defp option(_b), do: []

  defp text(nil), do: ""
  defp text(s) when is_binary(s), do: s |> String.replace(~r/<[^>]*>/, "") |> String.trim()
  defp text(_), do: ""

  @impl Ket.Integrations.Forms
  def responses(inst, form_id, cursor, _opts) do
    query =
      %{"limit" => @page}
      |> then(&if a = cursor["after_id"], do: Map.put(&1, "afterId", a), else: &1)

    with {:ok, body} <- get(inst, "/forms/#{URI.encode_www_form(form_id)}/submissions", query) do
      options = options(body["questions"])

      rs =
        for s <- List.wrap(body["submissions"]),
            s["isCompleted"] != false,
            do: submission(s, options)

      last = body["submissions"] |> List.wrap() |> List.last()
      cursor = if last, do: %{"after_id" => last["id"]}, else: cursor
      {:ok, rs, cursor, body["hasMore"] == true}
    end
  end

  # option id → label of every choice question of a submissions reply
  defp options(questions) do
    for q <- List.wrap(questions),
        f <- List.wrap(q["fields"]),
        o <- List.wrap(f["options"]),
        into: %{} do
      {o["id"], o["text"]}
    end
  end

  defp submission(s, options) do
    {hidden, answers} =
      Enum.reduce(List.wrap(s["responses"]), {%{}, %{}}, fn r, {h, a} ->
        case r["value"] do
          %{} = m -> {Map.merge(h, m), a}
          v -> {h, Map.put(a, r["questionId"], label(v, options))}
        end
      end)

    %{
      "id" => s["id"],
      "submitted_at" => Forms.iso(s["submittedAt"]),
      "answers" => answers,
      "hidden" => hidden,
      "email" => nil
    }
  end

  defp label(vs, options) when is_list(vs), do: Enum.map(vs, &(options[&1] || &1))
  defp label(v, options) when is_binary(v), do: options[v] || v
  defp label(v, _options), do: v

  @impl Ket.Integrations.Forms
  def push(_inst, request, _opts) do
    with {:ok, body} <- Forms.json(request) do
      case body do
        %{"eventType" => "FORM_RESPONSE", "data" => %{"formId" => form_id} = d} ->
          {:ok, {:responses, form_id, [webhook_response(d)]}}

        _ ->
          {:ok, :ignore}
      end
    end
  end

  # a webhook's `data.fields`: `key` "question_<id>", options carried inline, hidden fields by label
  defp webhook_response(d) do
    {hidden, answers} =
      Enum.reduce(List.wrap(d["fields"]), {%{}, %{}}, fn f, {h, a} ->
        ref = String.replace_prefix(to_string(f["key"]), "question_", "")
        options = for o <- List.wrap(f["options"]), into: %{}, do: {o["id"], o["text"]}

        if f["type"] == "HIDDEN_FIELDS",
          do: {Map.put(h, f["label"], f["value"]), a},
          else: {h, Map.put(a, ref, label(f["value"], options))}
      end)

    %{
      "id" => d["submissionId"] || d["responseId"],
      "submitted_at" => Forms.iso(d["createdAt"]),
      "answers" => answers,
      "hidden" => hidden,
      "email" => nil
    }
  end

  @impl Ket.Integrations.Forms
  def watch(inst, form_id, %{url: url, secret: secret}, _opts) do
    body = %{
      "formId" => form_id,
      "url" => url,
      "eventTypes" => ["FORM_RESPONSE"],
      "signingSecret" => secret
    }

    with {:ok, b} <-
           "POST"
           |> Forms.request(Forms.base("tally") <> "/webhooks", headers(inst), json: body)
           |> Forms.body("Tally"),
         do: {:ok, %{"id" => b["id"]}}
  end
end
