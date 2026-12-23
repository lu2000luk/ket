defmodule Ket.Ops.Legal.AssistRun do
  @moduledoc "Op `legal_assist.run` (22 §17, §18): the legal helper (`Ket.Agent.LegalAssist`)."

  alias Ket.Agent
  alias Ket.Legal.Documents
  alias Ket.Ops.Legal.Common

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalAssistRunInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        task: Common.string("", %{enum: ~w(draft explain review check fill summarize)}),
        prompt:
          Common.string(
            "draft: what to write or change (required); other tasks: what to look at, or for fill what the customer asked for",
            %{maxLength: 8000}
          ),
        document_id:
          Common.string("explain, review, check, fill, summarize: the document, by id or number"),
        template_id:
          Common.string("draft (to change it), explain, review, fill: the template, by id or key"),
        version:
          Common.number(
            "version of the document or template to read; default: the current one",
            %{
              minimum: 1
            }
          ),
        text:
          Common.string("explain, review, check: the text itself instead of a file", %{
            maxLength: 4_194_304
          }),
        file: %Schema{
          type: :object,
          description:
            "explain, review, check: a DOCX (tracked changes are read), PDF or text file",
          properties: %{
            name: Common.string("file name", %{maxLength: 255}),
            data: Common.string("base64")
          },
          required: [:data],
          additionalProperties: false
        },
        selection: Common.string("explain: only this passage", %{maxLength: 20_000}),
        reader:
          Common.string(
            "explain: for whom, e.g. an engineer; default: someone without legal training",
            %{
              maxLength: 200
            }
          ),
        clause: %Schema{
          type: :boolean,
          description: "draft: one clause as text instead of a template"
        },
        type: Common.type(),
        audience: Common.audience(),
        locale: Common.locale(),
        party_id: Common.string("fill of a template: the counterparty (`lgp_...`)"),
        key: Common.string("draft with save: key of the new template", %{maxLength: 64}),
        name: Common.string("draft with save: its display name", %{maxLength: 200}),
        save: %Schema{
          type: :boolean,
          description:
            "store the draft in the template (unpublished), or the values in the document (not rendered); needs legal:write"
        },
        env_id:
          Common.env(
            "whose facts and AI providers are used; default: the document's, else the first production one"
          ),
        model_mode: Common.string("default: smart", %{enum: ~w(smart fast)}),
        include_personal: %Schema{
          type: :boolean,
          description:
            "let the model read names and emails of the counterparty's people (needs pii:read); hidden by default"
        }
      },
      required: [:project_id, :task],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias OpenApiSpex.Schema

    @verified %Schema{type: :boolean, description: "false: a quote is not in the text it names"}

    OpenApiSpex.schema(%{
      title: "LegalAssistResult",
      type: :object,
      properties: %{
        task: Common.string(""),
        status:
          Common.string("low_confidence: usable, look twice; failed: see errors", %{
            enum: ~w(ok low_confidence failed)
          }),
        disclaimer: Common.string("show it with every answer"),
        summary: Common.nullable(""),
        text:
          Common.nullable("draft of a clause: its Markdown; summarize: the note for the notice"),
        content: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description:
            "draft: the template content, checked like legal_templates.create; of a clause only its variables"
        },
        change_summary: Common.nullable("draft: what it does or changes"),
        diff: %Schema{
          type: :object,
          nullable: true,
          description: "draft of an existing template: its text before and after",
          properties: Common.diff_properties()
        },
        explanation: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              clause: Common.nullable("number or heading"),
              quote: Common.nullable(""),
              text: Common.string("in plain words"),
              verified: @verified
            }
          }
        },
        deviations: %Schema{
          type: :array,
          description: "review: worst first",
          items: %Schema{
            type: :object,
            properties: %{
              clause: Common.nullable("number or heading"),
              change: Common.string("", %{enum: ~w(added removed changed)}),
              risk: Common.string("", %{enum: ~w(high medium low)}),
              ours: Common.nullable("the words of our text"),
              theirs: Common.nullable("the counterparty's words"),
              issue: Common.string("what it changes"),
              suggestion: Common.nullable("the answer to give"),
              verified: @verified
            }
          }
        },
        findings: %Schema{
          type: :array,
          description: "check: worst first",
          items: %Schema{
            type: :object,
            properties: %{
              kind:
                Common.string("", %{
                  enum:
                    ~w(missing_recipient removed_recipient transfer_without_safeguard missing_location retention_differs
                       missing_legal_basis retention_unreadable contradiction)
                }),
              severity: Common.string("", %{enum: ~w(high medium low)}),
              item: Common.nullable(""),
              message: Common.string(""),
              fix: Common.nullable(""),
              quote: Common.nullable("the words of the document"),
              source:
                Common.string("facts: compared by Ket; model: read by the model", %{
                  enum: ~w(facts model)
                }),
              verified: @verified
            }
          }
        },
        risk: Common.nullable("the worst risk or severity", %{enum: ~w(high medium low)}),
        revisions: %Schema{
          type: :integer,
          nullable: true,
          description: "review: tracked changes in the counterparty's DOCX"
        },
        vars: Common.vars(),
        ask: %Schema{
          type: :array,
          description: "fill: what is still empty and nobody told",
          items: %Schema{
            type: :object,
            properties: %{name: Common.string("e.g. vars.months"), question: Common.string("")}
          }
        },
        saved: %Schema{
          type: :object,
          nullable: true,
          description: "the Op that stored the result and what it changed",
          properties: %{op: Common.string(""), id: Common.string("")}
        },
        masked: %Schema{type: :boolean, description: "people were hidden from the model"},
        repaired: %Schema{type: :boolean, description: "a second model call corrected the first"},
        warnings: %Schema{
          type: :array,
          items: Common.string(""),
          description:
            "what the answer leaves out: parts of a file that were not read, other locales, values that were kept"
        },
        errors: %Schema{
          type: :array,
          items: %Schema{type: :object, properties: %{message: Common.string("")}}
        },
        confidence: %Schema{type: :number},
        cost_micros: Common.number("")
      },
      required: [:task, :status, :disclaimer, :errors, :confidence, :cost_micros]
    })
  end

  use Ket.Op,
    name: "legal_assist.run",
    summary: "Draft, explain, review or check a legal text",
    description: """
    The legal helper; every answer carries a disclaimer to show: it is not legal advice. Tasks: draft (prompt → a
    checked template, a change to template_id with a diff, or one clause), explain (a document, template, file or text in
    plain words), review (the counterparty's DOCX/PDF/text against our document_id or template_id: deviations with
    risk and a suggested answer), check (a policy or DPA against what the install does: missing sub-processors, other
    retention periods, purposes without a legal basis), fill (a document's empty variables from its party, the settings
    and prompt; ask lists what is unknown), summarize (the sub-processor change, for the note of
    subprocessors.publish_notice). Quotes are looked up in the text: verified false means not found. save stores a draft
    or the values, never published, rendered or sent (legal:write; a model needs the member's approval). Calls the agent's
    model: needs agent:read; counted per member and minute; audited.
    """,
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/legal/assist"},
    risk: :read,
    # only with `save` (`Ket.Ops`); marks the tool as one that takes a confirmation_id
    confirm: :destructive,
    audit_read: true,
    toolset: :legal,
    pii_output: true,
    long_running: true,
    examples: [
      %{
        input: %{project_id: Common.ids().project, task: "check", document_id: "PRIV-2026-0001"},
        output: %{
          task: "check",
          status: "ok",
          disclaimer: "Not legal advice: have a lawyer check it before you rely on it.",
          summary: "One recipient is missing.",
          text: nil,
          content: nil,
          change_summary: nil,
          diff: nil,
          explanation: [],
          deviations: [],
          findings: [
            %{
              kind: "missing_recipient",
              severity: "high",
              item: "OpenAI",
              message:
                "The document names no AI provider, but the environment Production uses 1: OpenAI.",
              fix:
                "Render the document again (legal_documents.render), or change the text if it was written by hand.",
              quote: nil,
              source: "facts",
              verified: true
            }
          ],
          risk: "high",
          revisions: nil,
          vars: %{},
          ask: [],
          saved: nil,
          masked: true,
          repaired: false,
          warnings: [],
          errors: [],
          confidence: 0.9,
          cost_micros: 5200
        },
        note: "a privacy policy that misses an AI provider"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    attrs = Map.from_struct(input)

    with {:ok, ref} <- env_ref(target.project_id, input),
         {:ok, env} <- Common.env_for(actor, target.project_id, ref),
         {:ok, out} <-
           Agent.legal_assist(actor, target, env, attrs,
             mask: opts[:mask_pii] != nil,
             op_opts: Keyword.take(opts, [:ip, :user_agent, :proposal])
           ) do
      {:ok, view(out),
       %{
         task: [nil, out.task],
         status: [nil, out.status],
         document_id: [nil, input.document_id],
         template_id: [nil, input.template_id],
         env_id: [nil, env.id],
         include_personal: [nil, input.include_personal == true],
         saved: [nil, out.saved && out.saved.op]
       }}
    end
  end

  # a document is compared with the environment it was made for
  defp env_ref(_project_id, %{env_id: ref}) when is_binary(ref), do: {:ok, ref}

  defp env_ref(project_id, %{document_id: ref}) when is_binary(ref) do
    with {:ok, d} <- Documents.get(project_id, ref), do: {:ok, d.env_id}
  end

  defp env_ref(_project_id, _input), do: {:ok, nil}

  defp view(out) do
    {change, out} = Map.pop(out, :change)

    diff =
      case change do
        {before, new} -> Common.diff(before, new)
        nil -> nil
      end

    Map.put(out, :diff, diff)
  end
end
