defmodule Ket.Integrations.Kinds.Forms.Formbricks do
  @moduledoc """
  Kind `formbricks` (14 §11.1): an API key (`x-api-key`) of Formbricks Cloud or a self-hosted instance (`api_url`).

  Definitions from `GET /api/v1/management/surveys/{id}`: `nps` → NPS, `rating` (`range`) → rating, `csat` /
  `ces` question types → rating 1..5 / 1..7, `multipleChoiceSingle` / `multipleChoiceMulti` → choice, `openText` →
  open text; matrix, ranking, file upload, contact info and CTA are not mapped. Hidden fields from `hiddenFields`.
  Responses from `GET /api/v2/management/responses` (`surveyId`, `filterDateField=updatedAt`, `startDate`,
  ascending, 250 a page); `data` holds the answers and the hidden fields by id. Webhooks are created by Ket
  (`POST /api/v2/management/webhooks`, triggers responseFinished) and signed with Standard Webhooks; Formbricks
  returns the signing secret, which the endpoint takes.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Forms

  alias Ket.Integrations.Forms

  @page 250
  @skip ~w(matrix ranking fileUpload contactInfo address cta consent date cal pictureSelection)

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Formbricks",
      category: :forms,
      description: "Formbricks surveys and their responses as Ket surveys.",
      inbound: [scheme: :standard_webhooks],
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
        },
        "api_url" => %{
          "type" => "string",
          "format" => "uri",
          "maxLength" => 512,
          "title" => "Instance URL",
          "description" => "A self-hosted Formbricks; empty for Formbricks Cloud"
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

  defp headers(inst), do: [{"x-api-key", inst.credentials["api_key"] || ""}]

  defp get(inst, path, query \\ %{}),
    do:
      "GET"
      |> Forms.request(Forms.api_url(inst, "formbricks") <> path, headers(inst), query: query)
      |> Forms.body("Formbricks")

  @impl Ket.Integrations.Forms
  def forms(inst, _opts) do
    with {:ok, %{"data" => data}} <- get(inst, "/api/v1/management/surveys") do
      {:ok,
       for(s <- data, do: %{"id" => s["id"], "title" => s["name"], "url" => link(inst, s["id"])})}
    end
  end

  defp link(inst, id), do: Forms.api_url(inst, "formbricks") <> "/s/" <> to_string(id)

  @impl Ket.Integrations.Forms
  def definition(inst, form_id, _opts) do
    with {:ok, %{"data" => s}} <-
           get(inst, "/api/v1/management/surveys/" <> URI.encode_www_form(form_id)) do
      {:ok,
       %{
         "id" => form_id,
         "title" => s["name"],
         "url" => link(inst, form_id),
         "questions" => for(q <- s["questions"] || [], x = question(q), do: x),
         "hidden" => get_in(s, ["hiddenFields", "fieldIds"]) || []
       }}
    end
  end

  defp question(%{"id" => id, "type" => type} = q) do
    title = text(q["headline"])

    case classify(type, q, title) do
      nil -> nil
      {suggest, extra} -> Forms.question(id, title, type, suggest, extra)
    end
  end

  defp question(_q), do: nil

  defp classify("nps", _q, _title), do: {"nps", %{"low" => 0, "high" => 10}}
  defp classify("rating", q, title), do: Forms.scaled(title, 1, Forms.int(q["range"] || 5))
  defp classify("csat", _q, _title), do: {"rating", %{"low" => 1, "high" => 5}}
  defp classify("ces", _q, _title), do: {"rating", %{"low" => 1, "high" => 7}}

  defp classify("multipleChoiceSingle", q, _title),
    do: {"single_choice", %{"choices" => choices(q)}}

  defp classify("multipleChoiceMulti", q, _title),
    do: {"multi_choice", %{"choices" => choices(q)}}

  defp classify("openText", _q, _title), do: {"open_text", %{}}
  defp classify(t, _q, _title) when t in @skip, do: {"skip", %{}}
  defp classify(_t, _q, _title), do: nil

  # i18n strings are `%{"default" => text, lang => text}`
  defp text(%{"default" => t}), do: t
  defp text(t) when is_binary(t), do: t
  defp text(_), do: ""

  defp choices(q), do: for(c <- q["choices"] || [], do: text(c["label"]))

  @impl Ket.Integrations.Forms
  def responses(inst, form_id, cursor, _opts) do
    query =
      %{
        "surveyId" => form_id,
        "limit" => @page,
        "skip" => cursor["skip"] || 0,
        "sortBy" => "updatedAt",
        "order" => "asc",
        "filterDateField" => "updatedAt"
      }
      |> then(&if cursor["since"], do: Map.put(&1, "startDate", cursor["since"]), else: &1)

    with {:ok, %{"data" => data}} <- get(inst, "/api/v2/management/responses", query) do
      more? = length(data) >= @page
      last = List.last(data)

      cursor =
        cond do
          more? -> Map.put(cursor, "skip", (cursor["skip"] || 0) + length(data))
          last -> %{"since" => last["updatedAt"]}
          true -> Map.delete(cursor, "skip")
        end

      {:ok, data |> Enum.filter(& &1["finished"]) |> Enum.map(&to_response/1), cursor, more?}
    end
  end

  defp to_response(r) do
    data = r["data"] || %{}

    %{
      "id" => r["id"],
      "submitted_at" => Forms.iso(r["updatedAt"] || r["createdAt"]),
      "answers" => data,
      "hidden" => data,
      "email" => get_in(r, ["contactAttributes", "email"])
    }
  end

  @impl Ket.Integrations.Forms
  def push(_inst, request, _opts) do
    with {:ok, m} <- Forms.json(request) do
      case m do
        %{"event" => e, "data" => %{"surveyId" => s, "finished" => true} = r}
        when e in ["responseFinished", "responseUpdated"] ->
          {:ok, {:responses, s, [to_response(r)]}}

        _ ->
          {:ok, :ignore}
      end
    end
  end

  @impl Ket.Integrations.Forms
  def watch(inst, form_id, %{url: url}, _opts) do
    body = %{
      "name" => "Ket",
      "url" => url,
      "source" => "user",
      "triggers" => ["responseFinished"],
      "surveyIds" => [form_id]
    }

    case Forms.request(
           "POST",
           Forms.api_url(inst, "formbricks") <> "/api/v2/management/webhooks",
           headers(inst),
           json: body
         ) do
      {:ok, %{body: %{"data" => %{"id" => id} = w}}} ->
        {:ok, Map.reject(%{"id" => id, "secret" => w["secret"]}, fn {_k, v} -> is_nil(v) end)}

      {:ok, _} ->
        {:error, "Formbricks returned an unexpected response"}

      error ->
        error
    end
  end
end
