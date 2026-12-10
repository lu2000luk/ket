defmodule Ket.Integrations.Kinds.Forms.Jotform do
  @moduledoc """
  Kind `jotform` (14 §11.1): an API key (`APIKEY` header), `region` `us` (default), `eu` or `hipaa`.

  Definitions from `GET /form/{id}/questions`: `control_scale` (`scaleFrom`, `scaleAmount`) and `control_rating`
  (`stars`) → rating (0..10 under an NPS title → NPS), `control_radio` / `control_dropdown` → single,
  `control_checkbox` → multi (options `a|b|c`), text, textarea, email, number, date, phone → open text; matrix,
  uploads, signatures and payments are not mapped; `control_hidden` boxes are the hidden fields (by unique name).
  Responses from `GET /form/{id}/submissions` with `filter {"created_at:gt": cursor}` ordered by creation; a
  malformed filter returns every submission, so the reply's dates are checked against the cursor. Daily API limits
  by plan: polled every 15 minutes. Webhooks (`POST /form/{id}/webhooks`) are unsigned: the URL carries the
  endpoint's `?key=` (scheme `url_secret`) and the submission is re-fetched by id before it is trusted.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Forms

  alias Ket.Integrations.Forms

  @page 1_000
  @single ~w(control_radio control_dropdown)
  @text ~w(control_textbox control_textarea control_email control_number control_datetime control_phone
    control_fullname control_address control_spinner)
  @skip ~w(control_matrix control_fileupload control_signature control_payment control_inline control_widget)

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Jotform",
      category: :forms,
      description: "Jotform forms and their submissions as Ket surveys.",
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
        "region" => %{"type" => "string", "enum" => ["us", "eu", "hipaa"], "title" => "Region"}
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
  def poll_minutes, do: 15

  @impl Ket.Integrations.Forms
  def link_style, do: :query

  defp base(inst) do
    case inst.config["region"] do
      "eu" -> Forms.base("jotform_eu")
      "hipaa" -> Forms.base("jotform_hipaa")
      _ -> Forms.base("jotform")
    end
  end

  defp headers(inst), do: [{"apikey", inst.credentials["api_key"] || ""}]

  defp get(inst, path, query \\ %{}) do
    with {:ok, body} <-
           "GET"
           |> Forms.request(base(inst) <> path, headers(inst), query: query)
           |> Forms.body("Jotform"),
         do: {:ok, body["content"]}
  end

  @impl Ket.Integrations.Forms
  def forms(inst, _opts) do
    with {:ok, list} <- get(inst, "/user/forms", %{"limit" => 1000}) do
      {:ok,
       for(f <- List.wrap(list), do: %{"id" => f["id"], "title" => f["title"], "url" => f["url"]})}
    end
  end

  @impl Ket.Integrations.Forms
  def definition(inst, form_id, _opts) do
    id = URI.encode_www_form(form_id)

    with {:ok, form} <- get(inst, "/form/" <> id),
         {:ok, qs} <- get(inst, "/form/#{id}/questions") do
      qs = qs |> map_values() |> Enum.sort_by(&Forms.int(&1["order"] || &1["qid"]))

      {:ok,
       %{
         "id" => form_id,
         "title" => (form || %{})["title"],
         "url" => (form || %{})["url"] || "https://form.jotform.com/#{form_id}",
         "questions" => for(q <- qs, x = question(q), do: x),
         "hidden" => for(%{"type" => "control_hidden", "name" => n} <- qs, do: n)
       }}
    end
  end

  defp map_values(m) when is_map(m), do: Map.values(m)
  defp map_values(l) when is_list(l), do: l
  defp map_values(_), do: []

  defp question(%{"qid" => id, "type" => type} = q) do
    title = q["text"] || q["name"]

    case classify(type, q, title) do
      nil -> nil
      {suggest, extra} -> Forms.question(id, title, type, suggest, extra)
    end
  end

  defp question(_q), do: nil

  defp classify("control_scale", q, title) do
    low = Forms.int(q["scaleFrom"] || "1")
    Forms.scaled(title, low, low + Forms.int(q["scaleAmount"] || "5") - 1)
  end

  defp classify("control_rating", q, title),
    do: Forms.scaled(title, 1, Forms.int(q["stars"] || "5"))

  defp classify(t, q, _title) when t in @single,
    do: {"single_choice", %{"choices" => options(q["options"])}}

  defp classify("control_checkbox", q, _title),
    do: {"multi_choice", %{"choices" => options(q["options"])}}

  defp classify(t, _q, _title) when t in @text, do: {"open_text", %{}}
  defp classify(t, _q, _title) when t in @skip, do: {"skip", %{}}
  defp classify(_t, _q, _title), do: nil

  defp options(s) when is_binary(s),
    do: s |> String.split("|") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  defp options(_), do: []

  @impl Ket.Integrations.Forms
  def responses(inst, form_id, cursor, _opts) do
    since = cursor["since"]

    query =
      %{"limit" => @page, "orderby" => "created_at", "direction" => "ASC"}
      |> then(
        &if since, do: Map.put(&1, "filter", Jason.encode!(%{"created_at:gt" => since})), else: &1
      )

    with {:ok, list} <- get(inst, "/form/#{URI.encode_www_form(form_id)}/submissions", query) do
      # a filter Jotform did not understand returns everything: keep only what is after the cursor
      subs =
        list
        |> List.wrap()
        |> Enum.filter(&(since == nil or to_string(&1["created_at"]) > since))
        |> Enum.sort_by(&to_string(&1["created_at"]))

      last = List.last(subs)
      cursor = if last, do: %{"since" => to_string(last["created_at"])}, else: cursor
      {:ok, Enum.map(subs, &submission/1), cursor, length(List.wrap(list)) >= @page}
    end
  end

  @impl Ket.Integrations.Forms
  def response(inst, _form_id, id, _opts) do
    with {:ok, s} <- get(inst, "/submission/" <> URI.encode_www_form(id)),
         do: {:ok, submission(s)}
  end

  defp submission(s) do
    {hidden, answers} =
      Enum.reduce(s["answers"] || %{}, {%{}, %{}}, fn {qid, a}, {h, acc} ->
        case a["type"] do
          "control_hidden" -> {Map.put(h, a["name"], a["answer"]), acc}
          _ -> {h, Map.put(acc, qid, answer(a["answer"]))}
        end
      end)

    %{
      "id" => s["id"],
      "submitted_at" => Forms.iso(s["created_at"]),
      "answers" => answers,
      "hidden" => hidden,
      "email" => nil
    }
  end

  defp answer(%{} = m), do: m |> Map.values() |> Enum.join(" ")
  defp answer(v), do: v

  # the webhook is multipart (or urlencoded) form data naming the form and the submission
  @impl Ket.Integrations.Forms
  def push(_inst, %{body: body}, _opts) do
    case {field(body, "formID"), field(body, "submissionID")} do
      {form, sub} when is_binary(form) and is_binary(sub) -> {:ok, {:fetch, form, [sub]}}
      _ -> {:ok, :ignore}
    end
  end

  defp field(body, name) do
    case Regex.run(~r/(?:name="#{name}"\r?\n\r?\n|\b#{name}=)([A-Za-z0-9_-]+)/, body,
           capture: :all_but_first
         ) do
      [v] -> v
      _ -> nil
    end
  end

  @impl Ket.Integrations.Forms
  def watch(inst, form_id, %{url: url}, _opts) do
    path = base(inst) <> "/form/#{URI.encode_www_form(form_id)}/webhooks"

    with {:ok, _} <- Forms.request("POST", path, headers(inst), form: %{"webhookURL" => url}),
         do: {:ok, %{"id" => url |> String.split("?") |> hd()}}
  end
end
