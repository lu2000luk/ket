defmodule Ket.Ops.Legal.SubprocessorItem do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Compliance.Subprocessors, as: Generator
  alias Ket.Legal.Subprocessors
  alias Ket.Ops.Legal.Common
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "LegalSubprocessor",
    type: :object,
    nullable: true,
    properties: %{
      key: Common.string("names the entry in subprocessors.update_entry"),
      source:
        Common.string(
          "generated: found in the install's configuration; manual: added by a member",
          %{enum: ~w(generated manual)}
        ),
      category:
        Common.string(
          "e.g. ai_provider, integration, messaging, crm, webhook, infrastructure, service"
        ),
      name: Common.string("legal name"),
      host: Common.nullable(""),
      purpose: Common.nullable(""),
      data: Common.nullable("personal data it gets"),
      location: Common.nullable("where the data lies, e.g. a region"),
      country: Common.nullable("ISO 3166-1 code of the company's country, e.g. US"),
      mechanism:
        Common.nullable("what covers a transfer outside the EEA (GDPR Chapter V)", %{
          enum: Generator.mechanisms() ++ [nil]
        }),
      dpa_url: Common.nullable("its data processing agreement"),
      since: Common.date("first configured"),
      transfer: %Schema{type: :boolean, description: "the country is outside the EEA"},
      missing: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "what a complete record still needs: location, mechanism"
      },
      hidden: %Schema{type: :boolean, description: "left out of documents and notices"},
      overridden: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "fields a member replaced"
      },
      change:
        Common.nullable("against the published list; null: unchanged, or nothing published", %{
          enum: ["added", "changed", nil]
        })
    }
  })

  @doc false
  def view(e, change \\ nil) do
    e
    |> Map.take([:key, :source, :transfer, :missing, :hidden | Subprocessors.fields()])
    |> Map.merge(%{overridden: Enum.map(e.overridden, &to_string/1), change: change})
  end

  @doc false
  def example(over \\ %{}) do
    Map.merge(
      %{
        key: "ai_provider: OpenAI (api.openai.com)",
        source: "generated",
        category: "ai_provider",
        name: "OpenAI",
        host: "api.openai.com",
        purpose: "AI features",
        data: "prompts, answers and files of AI features",
        location: nil,
        country: "US",
        mechanism: "sccs",
        dpa_url: "https://openai.com/policies/data-processing-addendum/",
        since: "2026-12-10",
        transfer: true,
        missing: [],
        hidden: false,
        overridden: [],
        change: "added"
      },
      over
    )
  end
end

defmodule Ket.Ops.Legal.SubprocessorsList do
  @moduledoc "Op `subprocessors.list` (22 §13.1, §18)."

  alias Ket.Legal.{Documents, DocumentVersion, Facts, Notices, Subprocessors}
  alias Ket.Ops.Legal.{Common, FactChange, SubprocessorItem}
  alias Ket.Ops.Page
  alias Ket.Repo

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "SubprocessorsListInput",
      type: :object,
      properties:
        Map.merge(Page.search_input("name, category or purpose"), %{
          project_id: Common.project(),
          env_id: Common.env("the environment to read; default: the first production one")
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, FactChange, SubprocessorItem}
    alias Ket.Ops.Page
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "SubprocessorsPage",
      type: :object,
      properties: %{
        entries: %Schema{type: :array, items: SubprocessorItem},
        next: Page.next(),
        document_id: Common.nullable("the project's sub-processor document"),
        published_version: %Schema{
          type: :integer,
          nullable: true,
          description: "null: the list is not public"
        },
        pending: %Schema{
          type: :array,
          items: FactChange,
          description: "changes since the published version"
        }
      }
    })
  end

  use Ket.Op,
    name: "subprocessors.list",
    summary: "List the sub-processors",
    description: """
    Lists the third parties one environment sends personal data to, as legal documents print them: found in the install's
    configuration (integrations, AI and search providers, message channels, CRMs, backups, exports, webhooks, hosted
    databases), with a member's corrections, plus entries added by hand. missing says what a complete record still needs,
    pending what changed since the published list. Correct one with subprocessors.update_entry. Paged with limit/after.
    """,
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/subprocessors"},
    risk: :read,
    toolset: :legal,
    page_items: :entries,
    examples: [
      %{
        input: %{project_id: Common.ids().project},
        output: %{
          entries: [SubprocessorItem.example()],
          next: nil,
          document_id: Common.ids().document,
          published_version: 1,
          pending: [FactChange.example()]
        },
        note: "one provider was added since version 1"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    pid = target.project_id

    with {:ok, env} <- Common.env_for(actor, pid, input.env_id),
         all = Subprocessors.list(target.org_id, env, Documents.settings(pid)),
         rows = Enum.filter(all, &Repo.Page.matches?(input.q, [&1.name, &1.category, &1.purpose])),
         {:ok, {rows, next}} <- Repo.Page.list(rows, & &1.key, input.limit, input.after) do
      d = pid |> Notices.document(nil) |> found()
      pending = pending(d, all)
      changes = Map.new(pending, &{&1.item, &1.change})

      {:ok,
       %{
         entries: Enum.map(rows, &SubprocessorItem.view(&1, changes[&1.key])),
         next: next,
         document_id: d && d.id,
         published_version: d && d.published_version,
         pending: pending
       }}
    end
  end

  defp found({:ok, d}), do: d
  defp found(_none), do: nil

  defp pending(%{published_version: n} = d, all) when n != nil do
    %DocumentVersion{facts: facts} = Repo.get_by!(DocumentVersion, document_id: d.id, version: n)
    shown = Enum.reject(all, & &1.hidden)
    {infra, others} = Enum.split_with(shown, &(&1.category in Subprocessors.infrastructure()))

    now = %{
      "subprocessors" => Enum.map(others, &Subprocessors.fact/1),
      "infrastructure" => Enum.map(infra, &Subprocessors.fact/1)
    }

    facts |> Map.take(Map.keys(now)) |> Facts.diff(now)
  end

  defp pending(_, _), do: []
end

defmodule Ket.Ops.Legal.SubprocessorsUpdateEntry do
  @moduledoc "Op `subprocessors.update_entry` (22 §13.1, §18)."

  alias Ket.{Legal, Op}
  alias Ket.Legal.{Documents, Overrides, Subprocessors}
  alias Ket.Ops.Legal.{Common, SubprocessorItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Compliance.Subprocessors
    alias Ket.Ops.Legal.Common
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "SubprocessorsUpdateEntryInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        key:
          Common.string("an entry of subprocessors.list; leave it out to add one", %{
            maxLength: 600
          }),
        name: Common.nullable("legal name", %{maxLength: 300}),
        category: Common.nullable("e.g. hosting, support, payments", %{maxLength: 60}),
        host: Common.nullable("", %{maxLength: 255}),
        purpose: Common.nullable("", %{maxLength: 500}),
        data: Common.nullable("personal data it gets", %{maxLength: 500}),
        location: Common.nullable("where the data lies", %{maxLength: 200}),
        country: Common.nullable("two-letter code, e.g. US", %{pattern: "^[A-Z]{2}$"}),
        mechanism:
          Common.nullable("what covers a transfer outside the EEA", %{
            enum: Subprocessors.mechanisms() ++ [nil]
          }),
        dpa_url:
          Common.nullable("http(s) URL", %{maxLength: 500, pattern: "^https?://[^\\s<>\"]+$"}),
        since: Common.date(""),
        hidden: %Schema{type: :boolean, description: "leave it out of documents and notices"},
        remove: %Schema{
          type: :boolean,
          description:
            "delete an entry added by hand, or drop every correction of a generated one"
        }
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, SubprocessorItem}

    OpenApiSpex.schema(%{
      title: "SubprocessorEntryResult",
      type: :object,
      properties: %{key: Common.string(""), entry: SubprocessorItem}
    })
  end

  use Ket.Op,
    name: "subprocessors.update_entry",
    summary: "Correct, hide or add a sub-processor",
    description: """
    Changes what legal documents say about one sub-processor (a location, legal name, transfer mechanism; null gives the
    generated value back), hides it, or without key adds a company Ket cannot see (hosting, support, payments: name,
    purpose and data are needed). The published list stays as it is until the next version is published. entry is null
    after a manual one was removed.
    """,
    permission: "legal:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:patch, "/api/v1/projects/:project_id/legal/subprocessors"},
    risk: :write,
    toolset: :legal,
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          key: "ai_provider: OpenAI (api.openai.com)",
          location: "EU (data residency)"
        },
        output: %{
          key: "ai_provider: OpenAI (api.openai.com)",
          entry:
            SubprocessorItem.example(%{
              location: "EU (data residency)",
              overridden: ["location"],
              change: nil
            })
        },
        note: "where the data really lies"
      },
      %{
        input: %{
          project_id: Common.ids().project,
          name: "Example Hosting GmbH",
          category: "hosting",
          purpose: "servers",
          data: "all data of the service",
          location: "Falkenstein",
          country: "DE"
        },
        output: %{
          key: "manual:1",
          entry:
            SubprocessorItem.example(%{
              key: "manual:1",
              source: "manual",
              category: "hosting",
              name: "Example Hosting GmbH",
              host: nil,
              purpose: "servers",
              data: "all data of the service",
              location: "Falkenstein",
              country: "DE",
              mechanism: nil,
              dpa_url: nil,
              since: nil,
              transfer: false,
              change: nil
            })
        },
        note: "a company Ket cannot see"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    pid = target.project_id
    fields = Subprocessors.fields()

    patch =
      input
      |> Op.params()
      |> Map.take([:hidden, :remove | fields])
      |> Map.merge(Op.nulls(opts, fields))

    with {:ok, env} <- Common.env_for(actor, pid, nil),
         known =
           for(e <- Subprocessors.list(target.org_id, env, Documents.settings(pid)), do: e.key),
         rules = %{
           known: known ++ elsewhere(target.org_id, pid),
           required: ~w(name purpose data)a
         },
         {:ok, key, old, new} <- Overrides.update(pid, :subprocessors, input.key, patch, rules) do
      entry =
        target.org_id
        |> Subprocessors.list(env, Legal.settings(pid))
        |> Enum.find(&(&1.key == key))

      {:ok, %{key: key, entry: entry && SubprocessorItem.view(entry)}, %{key => [old, new]}}
    end
  end

  # an entry of another environment of the project can be corrected too
  defp elsewhere(org_id, project_id) do
    for e <- Ket.Tenancy.list_environments(project_id),
        s <- Subprocessors.list(org_id, e, %Ket.Legal.Settings{project_id: project_id}),
        uniq: true,
        do: s.key
  end
end

defmodule Ket.Ops.Legal.SubprocessorsPublishNotice do
  @moduledoc "Op `subprocessors.publish_notice` (22 §13.2, §18)."

  alias Ket.Error
  alias Ket.Legal.{Documents, Notices, Publishing}
  alias Ket.Ops.Legal.{Common, FactChange}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "SubprocessorsPublishNoticeInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        document_id:
          Common.string(
            "the sub-processor document (id or number); default: the project's published one"
          ),
        effective_at:
          Common.date(
            "the day the change takes effect; default: today plus notice_days of the legal settings"
          ),
        note:
          Common.string("a sentence for the mail and the changelog, e.g. why", %{maxLength: 500}),
        parties: %Schema{
          type: :boolean,
          description: "mail the contacts of customers with a DPA (default true)"
        },
        subscribers: %Schema{
          type: :boolean,
          description: "mail the confirmed subscribers (default true)"
        },
        dry_run: %Schema{
          type: :boolean,
          description: "only return the changes and how many would be told"
        }
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, FactChange}
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "SubprocessorsNotice",
      type: :object,
      properties: %{
        document_id: Common.string(""),
        version: Common.number("the version the notice is about"),
        effective_at: Common.date(""),
        url: Common.nullable("the public list; null before the first publish"),
        changes: %Schema{type: :array, items: FactChange},
        parties: Common.number("addresses of DPA parties"),
        subscribers: Common.number("subscribers"),
        published: %Schema{type: :boolean, description: "false for a dry run"}
      }
    })
  end

  use Ket.Op,
    name: "subprocessors.publish_notice",
    summary: "Publish the sub-processor list and tell customers",
    description: """
    Publishes the current version of the sub-processor document and emails what changed, the effective date and a link to
    object to every confirmed subscriber and the contacts of every customer with a DPA (unless the party has notices
    off). Objections arrive as legal_requests. The daily check renders the version when the install changed; otherwise use
    legal_documents.render first. dry_run: true shows the changes and the number of recipients. Sent emails cannot be
    taken back.
    """,
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/legal/subprocessors/notice"},
    risk: :egress,
    confirm: :always,
    dry_run: true,
    toolset: :legal,
    undo: :irreversible,
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          note: "We add an AI provider for support answers."
        },
        output: %{
          document_id: Common.ids().document,
          version: 2,
          effective_at: "2027-01-09",
          url: "https://ket.example.com/p/v1/legal/acme/app/subprocessors",
          changes: [FactChange.example()],
          parties: 12,
          subscribers: 3,
          published: true
        },
        note: "publish and notify"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    pid = target.project_id

    day =
      Common.date_in(input.effective_at) ||
        Date.add(Date.utc_today(), Documents.settings(pid).notice_days)

    who = %{parties: input.parties, subscribers: input.subscribers}

    with :ok <- future(day),
         {:ok, d} <- Notices.document(pid, input.document_id),
         {:ok, plan} <- Notices.plan(d, who) do
      if input.dry_run == true do
        {:ok, view(d, plan, day, false), :unchanged}
      else
        announce(d, plan, %{effective_at: day, note: input.note}, {target.org_id, actor})
      end
    end
  end

  defp announce(d, plan, attrs, who) do
    with {:ok, {new, v}} <- Notices.send(d, plan, attrs, who) do
      {:ok, view(new, plan, attrs.effective_at, true),
       %{
         published_version: [d.published_version, v.version],
         effective_at: [nil, attrs.effective_at],
         recipients: [nil, length(plan.recipients)]
       }}
    end
  end

  defp future(day) do
    if Date.compare(day, Date.utc_today()) == :gt,
      do: :ok,
      else:
        {:error,
         Error.new(
           :invalid_input,
           "effective_at must be after today: the people you tell need time to object"
         )}
  end

  defp view(d, plan, day, published?) do
    {parties, subscribers} = Enum.split_with(plan.recipients, &Map.has_key?(&1, :party_id))

    %{
      document_id: d.id,
      version: plan.version.version,
      effective_at: day,
      url: if(d.published_version, do: Publishing.url(d)),
      changes: plan.changes,
      parties: length(parties),
      subscribers: length(subscribers),
      published: published?
    }
  end
end

defmodule Ket.Ops.Legal.SubscriberItem do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Legal.Subscriber
  alias Ket.Ops.Legal.Common
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "SubprocessorSubscriber",
    type: :object,
    properties: %{
      id: Common.string("`sps_` id"),
      email: Common.nullable("null after unsubscribing, or without `pii:read`"),
      masked: %Schema{type: :boolean, description: "the caller lacks `pii:read`"},
      status:
        Common.string("pending: the address is not confirmed and gets no notice", %{
          enum: Subscriber.statuses()
        }),
      locale: Common.nullable(""),
      confirmed_at: Common.at_or_null(""),
      unsubscribed_at: Common.at_or_null(""),
      created_at: Common.at("")
    }
  })

  @doc false
  def view(s, mask?) do
    s
    |> Map.take(~w(id status locale confirmed_at unsubscribed_at)a)
    |> Map.merge(%{
      email: if(mask?, do: nil, else: s.email),
      masked: mask?,
      created_at: s.inserted_at
    })
  end

  @doc false
  def example do
    %{
      id: "sps_01h455vb4pex5vsknk084sn02q",
      email: "privacy@example.com",
      masked: false,
      status: "confirmed",
      locale: "en",
      confirmed_at: Common.now(),
      unsubscribed_at: nil,
      created_at: Common.now()
    }
  end
end

defmodule Ket.Ops.Legal.SubscribersList do
  @moduledoc "Op `subprocessor_subscribers.list` (22 §13.2, §18)."

  alias Ket.Legal.Subscribers
  alias Ket.Ops.Legal.{Common, SubscriberItem}
  alias Ket.Ops.Page

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Legal.Subscriber
    alias Ket.Ops.Legal.Common
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "SubprocessorSubscribersListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          project_id: Common.project(),
          status: Common.string("", %{enum: Subscriber.statuses()})
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.SubscriberItem
    alias Ket.Ops.Page
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "SubprocessorSubscribersPage",
      type: :object,
      properties: %{subscribers: %Schema{type: :array, items: SubscriberItem}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "subprocessor_subscribers.list",
    summary: "List who gets sub-processor notices",
    description:
      "Lists who signed up on the public sub-processor page for change notices, newest first, with the state of each " <>
        "address. Customers with a DPA are told anyway and are not listed here. Addresses are null without pii:read. " <>
        "Paged with limit/after.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/subprocessors/subscribers"},
    risk: :read,
    toolset: :legal,
    pii_output: true,
    examples: [
      %{
        input: %{project_id: Common.ids().project, status: "confirmed"},
        output: %{subscribers: [SubscriberItem.example()], next: nil},
        note: "who gets the next notice"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <-
           Subscribers.list(opts[:target].project_id, %{status: input.status}, Page.opts(input)),
         do:
           {:ok,
            %{
              subscribers: Enum.map(rows, &SubscriberItem.view(&1, opts[:mask_pii] != nil)),
              next: next
            }}
  end
end

defmodule Ket.Ops.Legal.SubscribersRemove do
  @moduledoc "Op `subprocessor_subscribers.remove` (22 §13.2, §18)."

  alias Ket.Legal.Subscribers
  alias Ket.Ops.Legal.Common

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "SubprocessorSubscribersRemoveInput",
      type: :object,
      properties: %{project_id: Common.project(), id: Common.string("`sps_` id")},
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "SubprocessorSubscriberRemoved",
      type: :object,
      properties: %{id: Common.string("")}
    })
  end

  use Ket.Op,
    name: "subprocessor_subscribers.remove",
    summary: "Delete a sub-processor notice subscriber",
    description:
      "Deletes a subscriber and its address, for example when a person asks for erasure. It gets no more notices, and " <>
        "can sign up again. Cannot be undone.",
    permission: "legal:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:delete, "/api/v1/projects/:project_id/legal/subprocessors/subscribers/:id"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :legal,
    undo: :irreversible,
    examples: [
      %{
        input: %{project_id: Common.ids().project, id: "sps_01h455vb4pex5vsknk084sn02q"},
        output: %{id: "sps_01h455vb4pex5vsknk084sn02q"},
        note: "on request of the person"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- Subscribers.remove(opts[:target].project_id, input.id),
         do: {:ok, %{id: s.id}, %{status: [s.status, nil]}}
  end
end
