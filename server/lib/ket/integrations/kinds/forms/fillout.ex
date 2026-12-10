defmodule Ket.Integrations.Kinds.Forms.Fillout do
  @moduledoc """
  Kind `fillout` (14 §11.1): an API key (Bearer), `region` `us` (default) or `eu`.

  Definitions from `GET /v1/api/forms/{id}`: `OpinionScale` / `Slider` / `StarRating` (`min` / `max` or
  `maxRating`) → rating (0..10 under an NPS title → NPS), `MultipleChoice` / `Dropdown` / `Switch` → single choice,
  `Checkboxes` / `MultiSelect` → multi choice, text, email, number, phone and URL inputs → open text; matrix,
  ranking, file upload, signature and payment are not mapped. URL parameters are the hidden fields. Responses
  from `GET /v1/api/forms/{id}/submissions` (`afterDate`, ascending, 150 a page). Webhooks are created by Ket
  (`POST /v1/api/webhook/create`) and are unsigned: the URL carries the endpoint's `?key=` (scheme `url_secret`)
  and the submission is re-fetched by id before it is trusted.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Forms

  alias Ket.Integrations.Forms

  @page 150
  @scale ~w(OpinionScale Slider StarRating)
  @single ~w(MultipleChoice Dropdown Switch)
  @multi ~w(Checkboxes MultiSelect)
  @text ~w(ShortAnswer LongAnswer EmailInput NumberInput PhoneNumber URLInput)
  @skip ~w(Matrix Ranking FileUpload Signature Payment ImagePicker DatePicker Address)

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Fillout",
      category: :forms,
      description: "Fillout forms and their submissions as Ket surveys.",
      inbound: [scheme: :url_secret],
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
        "region" => %{"type" => "string", "enum" => ["us", "eu"], "title" => "Region"}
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

  defp base(inst),
    do: Forms.base(if inst.config["region"] == "eu", do: "fillout_eu", else: "fillout")

  defp headers(inst), do: [{"authorization", "Bearer " <> (inst.credentials["api_key"] || "")}]

  defp get(inst, path, query \\ %{}),
    do:
      "GET"
      |> Forms.request(base(inst) <> "/v1/api" <> path, headers(inst), query: query)
      |> Forms.body("Fillout")

  @impl Ket.Integrations.Forms
  def forms(inst, _opts) do
    with {:ok, list} when is_list(list) <- get(inst, "/forms") do
      {:ok,
       for(
         f <- list,
         do: %{"id" => f["formId"], "title" => f["name"], "url" => link(f["formId"])}
       )}
    end
  end

  defp link(id), do: "https://forms.fillout.com/t/#{id}"

  @impl Ket.Integrations.Forms
  def definition(inst, form_id, _opts) do
    with {:ok, f} <- get(inst, "/forms/" <> URI.encode_www_form(form_id)) do
      {:ok,
       %{
         "id" => form_id,
         "title" => f["name"],
         "url" => link(form_id),
         "questions" => for(q <- f["questions"] || [], x = question(q), do: x),
         "hidden" => for(p <- f["urlParameters"] || [], do: p["name"] || p["id"])
       }}
    end
  end

  defp question(%{"id" => id, "type" => type} = q) do
    case classify(type, q) do
      nil -> nil
      {suggest, extra} -> Forms.question(id, q["name"], type, suggest, extra)
    end
  end

  defp question(_q), do: nil

  defp classify(t, q) when t in @scale do
    {low, high} = if t == "StarRating", do: {1, 5}, else: {0, 10}

    Forms.scaled(
      q["name"],
      Forms.int(q["min"] || low),
      Forms.int(q["max"] || q["maxRating"] || high)
    )
  end

  defp classify(t, q) when t in @single, do: {"single_choice", %{"choices" => choices(q, t)}}
  defp classify(t, q) when t in @multi, do: {"multi_choice", %{"choices" => choices(q, t)}}
  defp classify(t, _q) when t in @text, do: {"open_text", %{}}
  defp classify(t, _q) when t in @skip, do: {"skip", %{}}
  defp classify(_t, _q), do: nil

  defp choices(_q, "Switch"), do: ["Yes", "No"]
  defp choices(q, _type), do: for(o <- q["options"] || [], do: o["label"] || o["value"])

  @impl Ket.Integrations.Forms
  def responses(inst, form_id, cursor, _opts) do
    query =
      %{"limit" => @page, "sort" => "asc", "offset" => cursor["offset"] || 0}
      |> then(&if cursor["since"], do: Map.put(&1, "afterDate", cursor["since"]), else: &1)

    with {:ok, %{"responses" => rs} = b} <-
           get(inst, "/forms/#{URI.encode_www_form(form_id)}/submissions", query) do
      more? = (cursor["offset"] || 0) + length(rs) < Forms.int(b["totalResponses"] || 0)
      last = List.last(rs)

      cursor =
        cond do
          more? -> Map.put(cursor, "offset", (cursor["offset"] || 0) + length(rs))
          last -> %{"since" => last["submissionTime"]}
          true -> Map.delete(cursor, "offset")
        end

      {:ok, Enum.map(rs, &to_response/1), cursor, more?}
    end
  end

  @impl Ket.Integrations.Forms
  def response(inst, form_id, id, _opts) do
    path = "/forms/#{URI.encode_www_form(form_id)}/submissions/#{URI.encode_www_form(id)}"
    with {:ok, %{"submission" => s}} <- get(inst, path), do: {:ok, to_response(s)}
  end

  defp to_response(s) do
    %{
      "id" => s["submissionId"],
      "submitted_at" => Forms.iso(s["submissionTime"]),
      "answers" =>
        for(q <- s["questions"] || [], into: %{}, do: {q["id"], Forms.int(q["value"])}),
      "hidden" =>
        for(p <- s["urlParameters"] || [], into: %{}, do: {p["name"] || p["id"], p["value"]}),
      "email" => nil
    }
  end

  @impl Ket.Integrations.Forms
  def push(_inst, request, _opts) do
    with {:ok, m} <- Forms.json(request) do
      case m do
        %{"formId" => f, "submission" => %{"submissionId" => id}} -> {:ok, {:fetch, f, [id]}}
        %{"formId" => f, "submissionId" => id} -> {:ok, {:fetch, f, [id]}}
        _ -> {:ok, :ignore}
      end
    end
  end

  @impl Ket.Integrations.Forms
  def watch(inst, form_id, %{url: url}, _opts) do
    case Forms.request("POST", base(inst) <> "/v1/api/webhook/create", headers(inst),
           json: %{"formId" => form_id, "url" => url}
         ) do
      {:ok, %{body: %{"id" => id}}} -> {:ok, %{"id" => id}}
      {:ok, _} -> {:error, "Fillout returned an unexpected response"}
      error -> error
    end
  end
end
