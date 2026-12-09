defmodule Ket.Integrations.Kinds.Forms.SurveyMonkey do
  @moduledoc """
  Kind `surveymonkey` (14 §11.1): an access token of a SurveyMonkey app (scopes surveys_read, responses_read_detail,
  webhooks_write), `region` `us` (default), `eu` or `ca`. Webhook pushes are signed with the app's `client_id` and
  `client_secret` (HMAC-SHA1, `Sm-Signature`), so both are set for push; without them Ket polls only.

  Definitions from `GET /v3/surveys/{id}/details` and the first web link collector: `single_choice` /
  `multiple_choice` → choice (an 11-choice 0..10 question under an NPS title → NPS, other 2..10 numeric choice
  lists → rating), one-row `matrix` `rating` → rating, `open_ended` single / essay → open text; other matrix,
  ranking, multi-row text and file uploads are not mapped. Custom variables are the hidden fields. Responses from
  `GET /v3/surveys/{id}/responses/bulk` (`simple=true`, `start_modified_at`, ascending, 100 a page); answers carry
  choice ids that are read through the definition. Rate limits are per app and day: polled hourly, pushes carry the
  response id and Ket fetches it.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Forms

  alias Ket.Integrations.Forms

  @page 100

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "SurveyMonkey",
      category: :forms,
      description: "SurveyMonkey surveys and their responses as Ket surveys.",
      inbound: [scheme: :surveymonkey],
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
          "title" => "Access token"
        },
        "region" => %{"type" => "string", "enum" => ["us", "eu", "ca"], "title" => "Data center"},
        "client_id" => %{"type" => "string", "maxLength" => 256, "title" => "App client ID"},
        "client_secret" => %{
          "type" => "string",
          "maxLength" => 512,
          "writeOnly" => true,
          "title" => "App client secret",
          "description" => "Signs the webhook pushes"
        }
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
  def poll_minutes, do: 60

  @impl Ket.Integrations.Forms
  def link_style, do: :query

  defp base(inst) do
    case inst.config["region"] do
      "eu" -> Forms.base("surveymonkey_eu")
      "ca" -> Forms.base("surveymonkey_ca")
      _ -> Forms.base("surveymonkey")
    end
  end

  defp headers(inst), do: [{"authorization", "Bearer " <> (inst.credentials["token"] || "")}]

  defp get(inst, path, query \\ %{}),
    do:
      "GET"
      |> Forms.request(base(inst) <> "/v3" <> path, headers(inst), query: query)
      |> Forms.body("SurveyMonkey")

  @impl Ket.Integrations.Forms
  def forms(inst, _opts) do
    with {:ok, %{"data" => data}} <- get(inst, "/surveys", %{"per_page" => 1000}) do
      {:ok, for(s <- data, do: %{"id" => s["id"], "title" => s["title"], "url" => s["href"]})}
    end
  end

  @impl Ket.Integrations.Forms
  def definition(inst, form_id, _opts) do
    id = URI.encode_www_form(form_id)

    with {:ok, d} <- get(inst, "/surveys/#{id}/details") do
      qs = for p <- d["pages"] || [], q <- p["questions"] || [], do: q

      {:ok,
       %{
         "id" => form_id,
         "title" => d["title"],
         "url" => weblink(inst, id) || d["preview"],
         "questions" => for(q <- qs, x = question(q), do: x),
         "hidden" => Map.keys(d["custom_variables"] || %{}),
         # choice ids → labels, read by responses/4
         "choice_labels" => labels(qs)
       }}
    end
  end

  defp weblink(inst, id) do
    case get(inst, "/surveys/#{id}/collectors", %{"include" => "type,url"}) do
      {:ok, %{"data" => cs}} -> Enum.find_value(cs, &(&1["type"] == "weblink" && &1["url"]))
      _ -> nil
    end
  end

  defp title(q),
    do: q |> get_in(["headings", Access.at(0), "heading"]) |> to_string() |> strip_html()

  defp strip_html(s), do: s |> String.replace(~r/<[^>]*>/, "") |> String.trim()

  defp question(%{"id" => id, "family" => fam} = q) do
    title = title(q)
    choices = for c <- get_in(q, ["answers", "choices"]) || [], do: c["text"]
    {kind, suggest, extra} = classify({fam, q["subtype"]}, q, title, choices)
    Forms.question(id, title, kind, suggest, extra)
  end

  defp question(_q), do: nil

  defp classify({"single_choice", _sub}, _q, title, choices) do
    case numeric(choices) do
      {low, high} -> Tuple.insert_at(Forms.scaled(title, low, high), 0, "single_choice")
      nil -> {"single_choice", "single_choice", %{"choices" => choices}}
    end
  end

  defp classify({"multiple_choice", _sub}, _q, _title, choices),
    do: {"multiple_choice", "multi_choice", %{"choices" => choices}}

  # a one-row rating matrix is a rating
  defp classify({"matrix", "rating"}, q, title, choices) do
    with [_] <- get_in(q, ["answers", "rows"]) || [],
         {low, high} <- numeric(choices) || {1, length(choices)} do
      Tuple.insert_at(Forms.scaled(title, low, high), 0, "matrix_rating")
    else
      _ -> {"matrix", "skip", %{}}
    end
  end

  defp classify({"open_ended", sub}, _q, _title, _choices) when sub in ["single", "essay"],
    do: {"open_ended", "open_text", %{}}

  defp classify({fam, _sub}, _q, _title, _choices), do: {fam, "skip", %{}}

  # a choice list "0".."10" or "1".."5": its bounds
  defp numeric(choices) do
    ns = Enum.map(choices, &Forms.int/1)

    if ns != [] and Enum.all?(ns, &is_integer/1) and ns == Enum.to_list(hd(ns)..List.last(ns)//1),
      do: {hd(ns), List.last(ns)}
  end

  defp labels(qs) do
    for q <- qs, c <- get_in(q, ["answers", "choices"]) || [], into: %{}, do: {c["id"], c["text"]}
  end

  @impl Ket.Integrations.Forms
  def responses(inst, form_id, cursor, opts) do
    query =
      %{
        "simple" => "true",
        "per_page" => @page,
        "sort_order" => "ASC",
        "sort_by" => "date_modified"
      }
      |> then(
        &if cursor["since"], do: Map.put(&1, "start_modified_at", cursor["since"]), else: &1
      )
      |> then(&if cursor["page"], do: Map.put(&1, "page", cursor["page"]), else: &1)

    with {:ok, labels} <- choice_labels(inst, form_id, opts),
         {:ok, %{"data" => data} = b} <-
           get(inst, "/surveys/#{URI.encode_www_form(form_id)}/responses/bulk", query) do
      more? = is_binary(get_in(b, ["links", "next"]))
      last = List.last(data)

      cursor =
        cond do
          more? -> Map.put(cursor, "page", (cursor["page"] || 1) + 1)
          last -> %{"since" => String.slice(to_string(last["date_modified"]), 0, 19)}
          true -> Map.delete(cursor, "page")
        end

      {:ok, Enum.map(data, &to_response(&1, labels)), cursor, more?}
    end
  end

  defp choice_labels(inst, form_id, opts),
    do: with({:ok, d} <- definition(inst, form_id, opts), do: {:ok, d["choice_labels"]})

  @impl Ket.Integrations.Forms
  def response(inst, form_id, id, opts) do
    path = "/surveys/#{URI.encode_www_form(form_id)}/responses/#{URI.encode_www_form(id)}/details"

    with {:ok, labels} <- choice_labels(inst, form_id, opts),
         {:ok, r} <- get(inst, path),
         do: {:ok, to_response(r, labels)}
  end

  defp to_response(r, labels) do
    answers =
      for p <- r["pages"] || [], q <- p["questions"] || [], into: %{} do
        {q["id"], answer(q["answers"] || [], labels)}
      end

    %{
      "id" => r["id"],
      "submitted_at" => Forms.iso(r["date_modified"] || r["date_created"]),
      "answers" => answers,
      "hidden" => r["custom_variables"] || %{},
      "email" => nil
    }
  end

  defp answer(answers, labels) do
    vals =
      for a <- answers do
        if a["choice_id"],
          do: Forms.int(labels[a["choice_id"]] || a["simple_text"]),
          else: a["text"] || a["simple_text"]
      end

    case vals do
      [v] -> v
      vs -> vs
    end
  end

  # the push names the survey and the response: Ket fetches it (pushes are not the response itself)
  @impl Ket.Integrations.Forms
  def push(_inst, request, _opts) do
    with {:ok, m} <- Forms.json(request) do
      case m do
        %{"event_type" => e, "object_id" => id, "resources" => %{"survey_id" => s}}
        when e in ["response_completed", "response_updated"] ->
          {:ok, {:fetch, to_string(s), [to_string(id)]}}

        _ ->
          {:ok, :ignore}
      end
    end
  end

  @impl Ket.Integrations.Forms
  def watch(inst, form_id, %{url: url}, _opts) do
    body = %{
      "name" => "Ket #{form_id}",
      "event_type" => "response_completed",
      "object_type" => "survey",
      "object_ids" => [form_id],
      "subscription_url" => url
    }

    case Forms.request("POST", base(inst) <> "/v3/webhooks", headers(inst), json: body) do
      {:ok, %{body: %{"id" => id}}} -> {:ok, signing(inst, %{"id" => id})}
      {:ok, _} -> {:error, "SurveyMonkey returned an unexpected response"}
      error -> error
    end
  end

  # the endpoint verifies with `client_id&client_secret`, the key SurveyMonkey signs with
  defp signing(inst, state) do
    case {inst.config["client_id"], inst.credentials["client_secret"]} do
      {cid, sec} when is_binary(cid) and is_binary(sec) ->
        Map.put(state, "secret", cid <> "&" <> sec)

      _ ->
        state
    end
  end
end
