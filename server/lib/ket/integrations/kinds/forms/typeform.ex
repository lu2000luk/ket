defmodule Ket.Integrations.Kinds.Forms.Typeform do
  @moduledoc """
  Kind `typeform` (14 §11.1): a personal access token or an OAuth access token (scopes forms:read, responses:read,
  webhooks:read, webhooks:write), `region` `eu` for accounts on `api.eu.typeform.com`.

  Definitions from `GET /forms/{id}` (groups flattened): `nps` → NPS, `opinion_scale` (`steps`, `start_at_one`) and
  `rating` (`steps`) → rating (0..10 under an NPS title → NPS), `multiple_choice` / `picture_choice`
  (`allow_multiple_selection`), `dropdown`, `yes_no` → choice, text, email, number, date, URL and phone → open text;
  matrix, ranking, file upload, payment and statements are not mapped. Responses from `GET /forms/{id}/responses`
  (`since`, ascending by submit time, 1000 a page, completed only); very recent responses may be missing from that
  API, so each poll re-reads the last hour and webhooks are the fresh path. Webhooks are created by Ket
  (`PUT /forms/{id}/webhooks/{tag}` with the endpoint's secret, event `form_response`) and verified by the
  `typeform` scheme (`Typeform-Signature`). The per-user link puts the respondent hidden field in the URL hash.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Forms

  alias Ket.Integrations.Forms

  @overlap_s 3_600
  @page 1_000
  @choice ~w(multiple_choice picture_choice dropdown)
  @text ~w(short_text long_text email number date website phone_number)

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Typeform",
      category: :forms,
      description: "Typeform forms and their responses as Ket surveys.",
      inbound: [scheme: :typeform],
      docs: "docs/guides/form-platforms.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "token" => %{
          "type" => "string",
          "maxLength" => 2048,
          "writeOnly" => true,
          "title" => "Access token",
          "description" => "A personal access token or an OAuth access token"
        },
        "region" => %{"type" => "string", "enum" => ["us", "eu"], "title" => "Data region"}
      },
      "required" => ["token"]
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
  def link_style, do: :hash

  defp base(inst),
    do: Forms.base(if inst.config["region"] == "eu", do: "typeform_eu", else: "typeform")

  defp headers(inst), do: [{"authorization", "Bearer " <> (inst.credentials["token"] || "")}]

  defp get(inst, path, query \\ %{}),
    do:
      "GET"
      |> Forms.request(base(inst) <> path, headers(inst), query: query)
      |> Forms.body("Typeform")

  @impl Ket.Integrations.Forms
  def forms(inst, _opts) do
    with {:ok, body} <- get(inst, "/forms", %{"page_size" => 200}) do
      forms =
        for f <- List.wrap(body["items"]),
            do: %{
              "id" => f["id"],
              "title" => f["title"],
              "url" => get_in(f, ["_links", "display"])
            }

      {:ok, forms}
    end
  end

  @impl Ket.Integrations.Forms
  def definition(inst, form_id, _opts) do
    with {:ok, f} <- get(inst, "/forms/" <> URI.encode_www_form(form_id)) do
      {:ok,
       %{
         "id" => f["id"] || form_id,
         "title" => f["title"],
         "url" => get_in(f, ["_links", "display"]),
         "questions" => f["fields"] |> List.wrap() |> flatten() |> Enum.map(&question/1),
         "hidden" => List.wrap(f["hidden"])
       }}
    end
  end

  defp flatten(fields),
    do:
      Enum.flat_map(fields, fn
        %{"type" => "group", "properties" => %{"fields" => inner}} -> flatten(List.wrap(inner))
        f -> [f]
      end)

  defp question(%{"id" => id, "title" => title, "type" => type} = f) do
    {suggest, extra} = classify(type, title, f["properties"] || %{})
    Forms.question(id, title, type, suggest, extra)
  end

  defp classify("nps", _title, _p), do: {"nps", %{"low" => 0, "high" => 10}}

  defp classify("opinion_scale", title, p) do
    low = if p["start_at_one"] == true, do: 1, else: 0
    Forms.scaled(title, low, low + (p["steps"] || 11) - 1)
  end

  defp classify("rating", title, p), do: Forms.scaled(title, 1, p["steps"] || 5)
  defp classify("yes_no", _title, _p), do: {"single_choice", %{"choices" => ["Yes", "No"]}}

  defp classify(t, _title, p) when t in @choice do
    suggest = if p["allow_multiple_selection"] == true, do: "multi_choice", else: "single_choice"
    {suggest, %{"choices" => for(c <- List.wrap(p["choices"]), do: c["label"])}}
  end

  defp classify(t, _title, _p) when t in @text, do: {"open_text", %{}}
  defp classify(_t, _title, _p), do: {"skip", %{}}

  @impl Ket.Integrations.Forms
  def responses(inst, form_id, cursor, _opts) do
    query =
      %{"page_size" => @page, "completed" => "true", "sort" => "submitted_at,asc"}
      |> then(&if s = cursor["since"], do: Map.put(&1, "since", s), else: &1)

    with {:ok, body} <- get(inst, "/forms/#{URI.encode_www_form(form_id)}/responses", query) do
      items = List.wrap(body["items"])
      rs = Enum.map(items, &response_map/1)

      last =
        rs |> Enum.map(& &1["submitted_at"]) |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end)

      more = length(items) >= @page

      # a full page continues right after its last response; a short one re-reads the lagging last hour next time
      since =
        cond do
          last == nil -> cursor["since"]
          more -> last
          true -> shift(last, -@overlap_s)
        end

      {:ok, rs, %{"since" => since}, more}
    end
  end

  defp shift(iso, s) do
    {:ok, dt, _} = DateTime.from_iso8601(iso)
    dt |> DateTime.add(s, :second) |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  end

  @doc false
  # a response item (API or webhook `form_response`) in the shared shape
  def response_map(r) do
    %{
      "id" => r["response_id"] || r["token"],
      "submitted_at" => Forms.iso(r["submitted_at"]),
      "answers" =>
        for(a <- List.wrap(r["answers"]), into: %{}, do: {get_in(a, ["field", "id"]), value(a)}),
      "hidden" => r["hidden"] || %{},
      "email" => Enum.find_value(List.wrap(r["answers"]), &(&1["type"] == "email" && &1["email"]))
    }
  end

  defp value(%{"type" => "choice", "choice" => c}), do: c["label"] || c["other"]

  defp value(%{"type" => "choices", "choices" => c}),
    do: List.wrap(c["labels"]) ++ List.wrap(c["other"])

  defp value(%{"type" => "boolean", "boolean" => b}), do: if(b, do: "Yes", else: "No")
  defp value(%{"type" => "file_url", "file_url" => u}), do: %{"file_url" => u}
  defp value(%{"type" => t} = a), do: a[t]
  defp value(_a), do: nil

  @impl Ket.Integrations.Forms
  def push(_inst, request, _opts) do
    with {:ok, body} <- Forms.json(request) do
      case body do
        %{"event_type" => "form_response", "form_response" => %{"form_id" => form_id} = r} ->
          {:ok, {:responses, form_id, [response_map(r)]}}

        _ ->
          {:ok, :ignore}
      end
    end
  end

  @impl Ket.Integrations.Forms
  def watch(inst, form_id, %{url: url, secret: secret}, _opts) do
    tag = "ket-" <> String.slice(String.replace(inst.id || "test", "int_", ""), -12, 12)
    path = "/forms/#{URI.encode_www_form(form_id)}/webhooks/#{tag}"

    body = %{
      "url" => url,
      "enabled" => true,
      "secret" => secret,
      "verify_ssl" => true,
      "event_types" => %{"form_response" => true}
    }

    with {:ok, _} <- Forms.request("PUT", base(inst) <> path, headers(inst), json: body),
         do: {:ok, %{"id" => tag}}
  end
end
