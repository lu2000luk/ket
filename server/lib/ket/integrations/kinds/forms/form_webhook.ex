defmodule Ket.Integrations.Kinds.Forms.FormWebhook do
  @moduledoc """
  Kind `form_webhook` (14 §11.2): any form tool that can POST JSON (Microsoft Forms through Power Automate,
  Zapier, Make, a script). The install declares the form: `questions` (`ref`, `title`, `type` as a Ket type,
  `low` / `high`, `choices`) and where a posted body keeps each part, as dotted paths (`data.answers`, `items.0.id`):
  `id_path` (default `id`), `submitted_at_path` (`submitted_at`, now when missing), `answers_path` (`answers`: an
  object ref → value, or a list of `{ref | question, value | answer}`), `respondent_path` (`respondent`: the
  per-user link's token or a raw user id, as hidden field `ket_respondent`) and `email_path` (`email`). Requests
  are verified by `scheme`: `url_secret` (default, `?key=` in the URL), `bearer` or `standard_webhooks`. There is
  nothing to poll: import runs only see pushes. Body paths are read as is; a body larger than the edge's limit is
  refused there.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Forms

  alias Ket.Integrations.Forms

  @types ~w(nps csat ces rating single_choice multi_choice open_text)
  # the scale a typed question has when the config gives none
  @scales %{"nps" => {0, 10}, "csat" => {1, 5}, "ces" => {1, 7}, "rating" => {1, 5}}

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Form webhook",
      category: :forms,
      description:
        "Form responses POSTed as JSON (Microsoft Forms via Power Automate, Zapier, Make).",
      inbound: [
        scheme: :url_secret,
        config_scheme: {"scheme", [:url_secret, :bearer, :standard_webhooks]}
      ],
      docs: "docs/guides/form-platforms.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "form_id" => %{"type" => "string", "maxLength" => 128, "title" => "Form ID"},
        "title" => %{"type" => "string", "maxLength" => 200, "title" => "Form title"},
        "url" => %{
          "type" => "string",
          "format" => "uri",
          "maxLength" => 2048,
          "title" => "Form URL"
        },
        "scheme" => %{
          "type" => "string",
          "enum" => ["url_secret", "bearer", "standard_webhooks"],
          "title" => "Verification"
        },
        "questions" => %{
          "type" => "array",
          "maxItems" => 50,
          "title" => "Questions",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "ref" => %{"type" => "string", "maxLength" => 128},
              "title" => %{"type" => "string", "maxLength" => 500},
              "type" => %{"type" => "string", "enum" => @types},
              "low" => %{"type" => "integer"},
              "high" => %{"type" => "integer"},
              "choices" => %{
                "type" => "array",
                "items" => %{"type" => "string", "maxLength" => 200}
              }
            },
            "required" => ["ref", "type"]
          }
        },
        "id_path" => %{"type" => "string", "maxLength" => 200, "title" => "Response ID path"},
        "submitted_at_path" => %{
          "type" => "string",
          "maxLength" => 200,
          "title" => "Submitted at path"
        },
        "answers_path" => %{"type" => "string", "maxLength" => 200, "title" => "Answers path"},
        "respondent_path" => %{
          "type" => "string",
          "maxLength" => 200,
          "title" => "Respondent path"
        },
        "email_path" => %{"type" => "string", "maxLength" => 200, "title" => "Email path"}
      },
      "required" => ["questions"]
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

  defp form_id(inst), do: inst.config["form_id"] || "form"

  @impl Ket.Integrations.Forms
  def forms(inst, _opts),
    do: {:ok, [%{"id" => form_id(inst), "title" => title(inst), "url" => inst.config["url"]}]}

  defp title(inst), do: inst.config["title"] || "Form webhook"

  @impl Ket.Integrations.Forms
  def definition(inst, form_id, _opts) do
    if form_id == form_id(inst) do
      {:ok,
       %{
         "id" => form_id,
         "title" => title(inst),
         "url" => inst.config["url"],
         "questions" =>
           for q <- inst.config["questions"] || [] do
             {low, high} = @scales[q["type"]] || {nil, nil}

             extra = %{
               "low" => q["low"] || low,
               "high" => q["high"] || high,
               "choices" => q["choices"] || []
             }

             Forms.question(q["ref"], q["title"] || q["ref"], "webhook", q["type"], extra)
           end,
         "hidden" => ["ket_respondent"]
       }}
    else
      {:error, "the form webhook has no form #{form_id}"}
    end
  end

  @impl Ket.Integrations.Forms
  def responses(_inst, _form_id, cursor, _opts), do: {:ok, [], cursor, false}

  @impl Ket.Integrations.Forms
  def push(inst, request, _opts) do
    with {:ok, m} <- Forms.json(request) do
      path = fn key, default -> at(m, inst.config[key] || default) end

      case path.("id_path", "id") do
        id when is_binary(id) or is_integer(id) ->
          r = %{
            "id" => to_string(id),
            "submitted_at" => Forms.iso(path.("submitted_at_path", "submitted_at")),
            "answers" => answers(path.("answers_path", "answers")),
            "hidden" => %{"ket_respondent" => path.("respondent_path", "respondent")},
            "email" => path.("email_path", "email")
          }

          {:ok, {:responses, form_id(inst), [r]}}

        _ ->
          {:error, "the push has no response id"}
      end
    end
  end

  @doc "The value at dotted `path` (`a.b.0.c`; numbers index lists) of `m`, or nil."
  @spec at(term(), String.t()) :: term()
  def at(m, path) do
    path
    |> String.split(".", trim: true)
    |> Enum.reduce_while(m, fn key, acc ->
      case {acc, Integer.parse(key)} do
        {%{} = map, _} -> {:cont, Map.get(map, key)}
        {list, {i, ""}} when is_list(list) -> {:cont, Enum.at(list, i)}
        _ -> {:halt, nil}
      end
    end)
  end

  defp answers(%{} = m), do: m

  defp answers(list) when is_list(list) do
    for %{} = a <- list,
        ref = a["ref"] || a["question"],
        into: %{},
        do: {to_string(ref), a["value"] || a["answer"]}
  end

  defp answers(_), do: %{}
end
