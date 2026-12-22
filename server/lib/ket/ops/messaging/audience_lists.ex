defmodule Ket.Ops.Messaging.AudienceListView do
  @moduledoc false
  # an audience list (22 §4.2, #417): its definition and the latest import's counts; storage keys never leave
  require OpenApiSpex
  alias Ket.Messaging.AudienceList
  alias Ket.Ops.Messaging.Schemas
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AudienceList",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`aul_` id"},
      env_id: %Schema{type: :string},
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      source: %Schema{type: :string, enum: ~w(upload url)},
      url: %Schema{
        type: :string,
        nullable: true,
        description: "https CSV or Google Sheets publish-to-web link"
      },
      refresh_s: %Schema{
        type: :integer,
        nullable: true,
        description: "URL refresh interval (≥ 3600)"
      },
      next_refresh_at: %Schema{type: :string, format: :"date-time", nullable: true},
      id_column: %Schema{
        type: :string,
        nullable: true,
        description: "column holding the identifier"
      },
      id_kind: %Schema{type: :string, enum: AudienceList.id_kinds()},
      columns: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "extra columns kept as list.<column> template variables"
      },
      parse: %Schema{
        type: :object,
        additionalProperties: true,
        description: "delimiter, encoding, sheet, header"
      },
      default_region: %Schema{
        type: :string,
        nullable: true,
        description: "phone region (ISO alpha-2)"
      },
      unmatched_policy: %Schema{type: :string, enum: AudienceList.policies()},
      consent_basis: %Schema{type: :string, nullable: true},
      size: %Schema{type: :integer, description: "members of the current import"},
      status: %Schema{type: :string, enum: ~w(empty importing ready failed)},
      import: %Schema{
        type: :object,
        nullable: true,
        additionalProperties: true,
        description:
          "latest import: id, status (awaiting_upload queued running done failed), source, rows, matched, " <>
            "unmatched, invalid, duplicates, created, members, error, invalid_rows, queued_at, finished_at"
      },
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @hidden ~w(key file_key unmatched_key)

  def render(l) do
    %{
      id: l.id,
      env_id: l.env_id,
      name: l.name,
      description: l.description,
      source: l.source,
      url: l.url,
      refresh_s: l.refresh_s,
      next_refresh_at: l.next_refresh_at,
      id_column: l.id_column,
      id_kind: l.id_kind,
      columns: l.columns || [],
      parse: l.parse || %{},
      default_region: l.default_region,
      unmatched_policy: l.unmatched_policy,
      consent_basis: l.consent_basis,
      size: l.size,
      status: l.status,
      import: l.import && Map.drop(l.import, @hidden),
      created_at: l.inserted_at,
      updated_at: l.updated_at
    }
  end

  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: "aul_01h455vb4pex5vsknk084sn02q",
          env_id: Schemas.env_example(),
          name: "Webinar attendees",
          description: nil,
          source: "upload",
          url: nil,
          refresh_s: nil,
          next_refresh_at: nil,
          id_column: "Email",
          id_kind: "email",
          columns: ["First name"],
          parse: %{},
          default_region: nil,
          unmatched_policy: "skip",
          consent_basis: nil,
          size: 1840,
          status: "ready",
          import: %{
            "id" => "6f1c2b8e-3f43-4e57-9f0a-1d2c3b4a5e6f",
            "status" => "done",
            "source" => "upload",
            "rows" => 2000,
            "matched" => 1840,
            "unmatched" => 150,
            "invalid" => 10
          },
          created_at: Schemas.at_example(),
          updated_at: Schemas.at_example()
        },
        over
      )

  @doc false
  # the definition fields shared by create and update
  def fields,
    do: %{
      name: %Schema{type: :string, minLength: 1, maxLength: 200},
      description: %Schema{type: :string, maxLength: 2000},
      url: %Schema{
        type: :string,
        maxLength: 2048,
        description: "https:// CSV or Google Sheets publish-to-web link"
      },
      refresh_s: %Schema{
        type: :integer,
        minimum: 3600,
        description: "URL lists: refresh every n seconds"
      },
      id_column: %Schema{
        type: :string,
        maxLength: 200,
        description: "header name (or 1-based column number)"
      },
      id_kind: %Schema{type: :string, enum: AudienceList.id_kinds()},
      columns: %Schema{type: :array, maxItems: 50, items: %Schema{type: :string, maxLength: 200}},
      parse: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "delimiter (, ; tab |), encoding (utf-8 utf-16le utf-16be latin-1), sheet (1-based), header (bool)"
      },
      default_region: %Schema{type: :string, pattern: "^[A-Z]{2}$", description: "phone region"},
      unmatched_policy: %Schema{type: :string, enum: AudienceList.policies()},
      consent_basis: %Schema{
        type: :string,
        enum: ["attested"],
        description: "create_profiles: you attest the members gave marketing consent"
      }
    }

  @doc false
  def params(input) do
    p = Ket.Op.params(input)
    if p[:parse], do: %{p | parse: Schemas.plain(p.parse)}, else: p
  end
end

defmodule Ket.Ops.Messaging.AudienceListRef do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Messaging.Schemas
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AudienceListRef",
    type: :object,
    properties: %{env_id: Schemas.env_id(), id: %Schema{type: :string, description: "`aul_` id"}},
    required: [:env_id, :id],
    additionalProperties: false
  })
end

defmodule Ket.Ops.Messaging.AudienceListsList do
  @moduledoc "Op `audience_lists.list` (22 §4.2)."

  alias Ket.Messaging.AudienceLists
  alias Ket.Ops.Messaging.{AudienceListView, Schemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.Schemas
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "AudienceListsListInput",
      type: :object,
      properties:
        Map.merge(Page.search_input("name"), %{
          env_id: Schemas.env_id(),
          source: %Schema{type: :string, enum: ~w(upload url)}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "AudienceListsListOutput",
      type: :object,
      properties: %{
        audience_lists: %Schema{type: :array, items: Ket.Ops.Messaging.AudienceListView},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "audience_lists.list",
    summary: "List audience lists",
    description:
      "Lists the environment's audience lists (uploaded CSV/XLSX or refreshed URL lists used as broadcast " <>
        "audience parts {list: aul_}) by name, with size, status and the latest import's counts; filter source, " <>
        "search q; limit per page (default 50; pass next as after).",
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/audience-lists"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example()},
        output: %{audience_lists: [AudienceListView.example()], next: nil},
        note: "every list"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {ls, next}} <-
           AudienceLists.page(opts[:target].env_id, %{source: input.source}, Page.opts(input)),
         do: {:ok, %{audience_lists: Enum.map(ls, &AudienceListView.render/1), next: next}}
  end
end

defmodule Ket.Ops.Messaging.AudienceListsGet do
  @moduledoc "Op `audience_lists.get` (22 §4.2)."

  alias Ket.Messaging.AudienceLists
  alias Ket.Ops.Messaging.{AudienceListRef, AudienceListView, Schemas}

  use Ket.Op,
    name: "audience_lists.get",
    summary: "Get an audience list",
    description:
      "One audience list: its mapping, refresh schedule, size and the latest import (status, rows, matched, " <>
        "unmatched, invalid, duplicates, created profiles, the first invalid rows' line numbers and reasons).",
    permission: "messaging:read",
    scope: :environment,
    input: AudienceListRef,
    output: AudienceListView,
    http: {:get, "/api/v1/environments/:env_id/audience-lists/:id"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "aul_01h455vb4pex5vsknk084sn02q"},
        output: AudienceListView.example(),
        note: "a ready list"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, l} <- AudienceLists.get(opts[:target].env_id, input.id),
         do: {:ok, AudienceListView.render(l)}
  end
end

defmodule Ket.Ops.Messaging.AudienceListsCreate do
  @moduledoc "Op `audience_lists.create` (22 §4.2)."

  alias Ket.Messaging.AudienceLists
  alias Ket.Ops.Messaging.{AudienceListView, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.{AudienceListView, Schemas}
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "AudienceListsCreateInput",
      type: :object,
      properties:
        Map.merge(AudienceListView.fields(), %{
          env_id: Schemas.env_id(),
          source: %Schema{type: :string, enum: ~w(upload url), description: "default upload"}
        }),
      required: [:env_id, :name],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "audience_lists.create",
    summary: "Create an audience list",
    description: """
    Creates an audience list for broadcast audiences ({list: aul_} parts). source upload (default) takes files
    through audience_lists.upload; source url fetches url (https CSV, or a Google Sheets File > Share > Publish to
    web CSV link) now and every refresh_s (≥ 3600). id_column and id_kind (email default, phone, app_user_id,
    anonymous_id, user_id) say how a row names a person; columns are kept as list.<column> template variables.
    unmatched_policy create_profiles (email/phone lists) creates a profile per unmatched row and needs
    consent_basis attested: you attest the people consented to marketing, recorded on each profile.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: AudienceListView,
    http: {:post, "/api/v1/environments/:env_id/audience-lists"},
    risk: :write,
    toolset: :messaging,
    undo: {:inverse, "audience_lists.delete"},
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          name: "Webinar attendees",
          id_column: "Email",
          id_kind: "email",
          columns: ["First name"]
        },
        output: AudienceListView.example(%{size: 0, status: "empty", import: nil}),
        note: "an upload list"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, l} <- AudienceLists.create(opts[:target], AudienceListView.params(input)) do
      {:ok, AudienceListView.render(l), %{audience_list: [nil, l.id], source: [nil, l.source]}}
    end
  end
end

defmodule Ket.Ops.Messaging.AudienceListsUpdate do
  @moduledoc "Op `audience_lists.update` (22 §4.2)."

  alias Ket.Messaging.AudienceLists
  alias Ket.Ops.Messaging.{AudienceListView, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.{AudienceListView, Schemas}
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "AudienceListsUpdateInput",
      type: :object,
      properties:
        Map.merge(AudienceListView.fields(), %{
          env_id: Schemas.env_id(),
          id: %Schema{type: :string, description: "`aul_` id"}
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "audience_lists.update",
    summary: "Update an audience list",
    description:
      "Changes an audience list's name, description, URL, refresh_s, mapping (id_column, id_kind, columns, " <>
        "parse, default_region) or unmatched policy. The members change only with the next import " <>
        "(audience_lists.upload or audience_lists.refresh); the source is fixed.",
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: AudienceListView,
    http: {:patch, "/api/v1/environments/:env_id/audience-lists/:id"},
    risk: :write,
    toolset: :messaging,
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          id: "aul_01h455vb4pex5vsknk084sn02q",
          name: "Webinar attendees (Dec)"
        },
        output: AudienceListView.example(%{name: "Webinar attendees (Dec)"}),
        note: "rename"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> AudienceListView.params() |> Map.drop([:env_id, :id])

    with {:ok, before} <- AudienceLists.get(opts[:target].env_id, input.id),
         {:ok, l} <- AudienceLists.update(opts[:target], input.id, attrs) do
      changes =
        for {k, _} <- attrs,
            Map.get(before, k) != Map.get(l, k),
            into: %{},
            do: {k, [Map.get(before, k), Map.get(l, k)]}

      {:ok, AudienceListView.render(l), changes}
    end
  end
end

defmodule Ket.Ops.Messaging.AudienceListsDelete do
  @moduledoc "Op `audience_lists.delete` (22 §4.2)."

  alias Ket.Messaging.AudienceLists
  alias Ket.Ops.Messaging.{AudienceListRef, AudienceListView, Schemas}

  use Ket.Op,
    name: "audience_lists.delete",
    summary: "Delete an audience list",
    description:
      "Deletes an audience list: broadcasts whose audience names it match no one through it from now on, and its " <>
        "member snapshots are deleted within 15 minutes.",
    permission: "messaging:write",
    scope: :environment,
    input: AudienceListRef,
    output: AudienceListView,
    http: {:delete, "/api/v1/environments/:env_id/audience-lists/:id"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :messaging,
    undo: :soft_delete,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "aul_01h455vb4pex5vsknk084sn02q"},
        output: AudienceListView.example(),
        note: "delete a list"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, l} <- AudienceLists.delete(opts[:target], input.id),
         do: {:ok, AudienceListView.render(l), %{deleted_at: [nil, l.deleted_at]}}
  end
end

defmodule Ket.Ops.Messaging.AudienceListsUpload do
  @moduledoc "Op `audience_lists.upload` (22 §4.2)."

  alias Ket.Messaging.AudienceLists
  alias Ket.Ops.Messaging.{AudienceListView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.{AudienceListView, Schemas}

    OpenApiSpex.schema(%{
      title: "AudienceListsUploadInput",
      type: :object,
      properties:
        AudienceListView.fields()
        |> Map.drop([:name, :description, :url, :refresh_s])
        |> Map.merge(%{
          env_id: Schemas.env_id(),
          id: %Schema{type: :string, description: "`aul_` id of an upload list"},
          content: %Schema{
            type: :string,
            description:
              "the file: CSV text, or base64 (CSV or XLSX) with encoding base64; omit for an upload link"
          },
          encoding: %Schema{type: :string, enum: ["utf8", "base64"], description: "default utf8"},
          filename: %Schema{type: :string, maxLength: 255}
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AudienceListsUploadOutput",
      type: :object,
      properties: %{
        audience_list: Ket.Ops.Messaging.AudienceListView,
        upload: %Schema{
          type: :object,
          nullable: true,
          properties: %{
            url: %Schema{type: :string, description: "PUT the file's bytes here"},
            expires_at: %Schema{type: :string, format: :"date-time"},
            max_bytes: %Schema{type: :integer}
          },
          description: "set when no content was given: the import starts once the file is there"
        }
      }
    })
  end

  use Ket.Op,
    name: "audience_lists.upload",
    summary: "Import a file into an audience list",
    description: """
    Starts an import of a CSV (UTF-8, UTF-16 or Latin-1; delimiter sniffed) or XLSX file into an upload list:
    content inline (text, or base64 with encoding base64), or without content an upload link to PUT the file
    to (at most max_bytes: KET_UPLOAD_MAX_MB, 200 MB by default). Mapping fields given here update the list first. The import runs in the background (audience_lists.get
    shows its counts): rows are normalized, de-duplicated and matched to users; the new snapshot replaces the old
    one when it finishes. Unmatched and invalid rows go to the unmatched file (audience_lists.unmatched).
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/audience-lists/:id/upload"},
    risk: :write,
    # creating profiles records an attested marketing consent for each new person (22 §4.2)
    confirm: :always,
    toolset: :messaging,
    sensitive_inputs: [:content],
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          id: "aul_01h455vb4pex5vsknk084sn02q",
          content: "Email,First name\nada@example.com,Ada\n"
        },
        output: %{
          audience_list:
            AudienceListView.example(%{
              status: "importing",
              import: %{
                "id" => "6f1c2b8e-3f43-4e57-9f0a-1d2c3b4a5e6f",
                "status" => "queued",
                "source" => "upload"
              }
            }),
          upload: nil
        },
        note: "a small CSV inline"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    mapping =
      input
      |> AudienceListView.params()
      |> Map.drop([:env_id, :id, :content, :encoding, :filename])

    with {:ok, content} <- content(input),
         {:ok, l, upload} <-
           AudienceLists.upload(
             opts[:target],
             input.id,
             Map.merge(mapping, %{content: content, filename: input.filename})
           ) do
      {:ok, %{audience_list: AudienceListView.render(l), upload: upload},
       %{import: [nil, l.import["id"]], status: [nil, l.status]}}
    end
  end

  defp content(%{content: nil}), do: {:ok, nil}

  defp content(%{content: c, encoding: "base64"}) do
    case Base.decode64(c, ignore: :whitespace) do
      {:ok, d} ->
        {:ok, d}

      :error ->
        {:error, Ket.Error.new(:invalid_input, "content is not base64", %{field: "content"})}
    end
  end

  defp content(%{content: c}), do: {:ok, c}
end

defmodule Ket.Ops.Messaging.AudienceListsRefresh do
  @moduledoc "Op `audience_lists.refresh` (22 §4.2)."

  alias Ket.Messaging.AudienceLists
  alias Ket.Ops.Messaging.{AudienceListRef, AudienceListView, Schemas}

  use Ket.Op,
    name: "audience_lists.refresh",
    summary: "Refresh a URL audience list",
    description:
      "Fetches a URL list's URL now (whatever its refresh_s) and imports it like an upload; audience_lists.get " <>
        "shows the import's progress. Fails while an import of the list is running.",
    permission: "messaging:write",
    scope: :environment,
    input: AudienceListRef,
    output: AudienceListView,
    http: {:post, "/api/v1/environments/:env_id/audience-lists/:id/refresh"},
    risk: :egress,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "aul_01h455vb4pex5vsknk084sn02q"},
        output:
          AudienceListView.example(%{
            source: "url",
            url: "https://docs.google.com/spreadsheets/d/e/2PACX-example/pub?output=csv",
            refresh_s: 86_400,
            status: "importing"
          }),
        note: "refetch a sheet"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, l} <- AudienceLists.refresh(opts[:target], input.id),
         do: {:ok, AudienceListView.render(l), %{import: [nil, l.import["id"]]}}
  end
end

defmodule Ket.Ops.Messaging.AudienceListsPreview do
  @moduledoc "Op `audience_lists.preview` (22 §4.2 mapping step)."

  alias Ket.Messaging.AudienceLists
  alias Ket.Ops.Messaging.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Messaging.AudienceList
    alias Ket.Ops.Messaging.Schemas

    OpenApiSpex.schema(%{
      title: "AudienceListsPreviewInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: %Schema{
          type: :string,
          description: "`aul_` id of a URL list (fetches its URL) instead of content"
        },
        content: %Schema{
          type: :string,
          description: "the file: CSV text, or base64 with encoding base64"
        },
        encoding: %Schema{type: :string, enum: ["utf8", "base64"], description: "default utf8"},
        delimiter: %Schema{type: :string, maxLength: 1},
        file_encoding: %Schema{
          type: :string,
          enum: ~w(utf-8 utf-16le utf-16be latin-1),
          description: "default detected (BOM, valid UTF-8, else Latin-1)"
        },
        sheet: %Schema{type: :integer, minimum: 1, description: "XLSX sheet, 1-based"},
        header: %Schema{type: :boolean, description: "default detected"},
        id_column: %Schema{type: :string, maxLength: 200},
        id_kind: %Schema{type: :string, enum: AudienceList.id_kinds()}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AudienceListsPreviewOutput",
      type: :object,
      properties: %{
        format: %Schema{type: :string, enum: ~w(csv xlsx)},
        encoding: %Schema{type: :string},
        delimiter: %Schema{type: :string, nullable: true},
        header: %Schema{type: :boolean},
        columns: %Schema{type: :array, items: %Schema{type: :string}},
        rows: %Schema{
          type: :array,
          items: %Schema{type: :array, items: %Schema{type: :string, nullable: true}}
        },
        suggested_id_column: %Schema{type: :string, nullable: true},
        suggested_id_kind: %Schema{type: :string}
      }
    })
  end

  use Ket.Op,
    name: "audience_lists.preview",
    summary: "Preview an audience list file",
    description:
      "Parses the first 20 rows of a file (content) or of a URL list's URL (id) and returns the detected format, " <>
        "encoding, delimiter, header and columns with a suggested identifier column and kind, for the mapping " <>
        "step. Nothing is stored. The rows of a URL list (id) are masked without pii:read.",
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/audience-lists/preview"},
    risk: :read,
    toolset: :messaging,
    sensitive_inputs: [:content],
    pii_output: true,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), content: "Email;Name\nada@example.com;Ada\n"},
        output: %{
          format: "csv",
          encoding: "utf8",
          delimiter: ";",
          header: true,
          columns: ["Email", "Name"],
          rows: [["ada@example.com", "Ada"]],
          suggested_id_column: "Email",
          suggested_id_kind: "email"
        },
        note: "detect the mapping"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    content =
      if input.encoding == "base64" and is_binary(input.content),
        do: Base.decode64(input.content, ignore: :whitespace),
        else: {:ok, input.content}

    case content do
      {:ok, c} ->
        attrs =
          %{
            content: c,
            id: input.id,
            delimiter: input.delimiter,
            encoding: input.file_encoding,
            sheet: input.sheet,
            header: input.header,
            id_column: input.id_column,
            id_kind: input.id_kind
          }
          |> Map.reject(fn {_, v} -> is_nil(v) end)

        with {:ok, p} <- AudienceLists.preview(opts[:target], attrs),
             do: {:ok, mask_rows(p, input.id != nil and opts[:mask_pii] != nil)}

      :error ->
        {:error, Ket.Error.new(:invalid_input, "content is not base64", %{field: "content"})}
    end
  end

  # the rows of a stored URL list are end-user data the caller did not supply: masked without pii:read
  defp mask_rows(p, true),
    do: %{p | rows: Enum.map(p.rows, fn r -> Enum.map(r, &(&1 && "[pii]")) end)}

  defp mask_rows(p, false), do: p
end

defmodule Ket.Ops.Messaging.AudienceListsMembers do
  @moduledoc "Op `audience_lists.members` (22 §4.2)."

  alias Ket.Messaging.AudienceLists
  alias Ket.Ops.Messaging.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.Schemas

    OpenApiSpex.schema(%{
      title: "AudienceListsMembersInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: %Schema{type: :string, description: "`aul_` id"},
        limit: %Schema{type: :integer, minimum: 1, maximum: 1000, description: "default 100"},
        after: %Schema{type: :string, description: "`next` of the previous page"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "AudienceListsMembersOutput",
      type: :object,
      properties: %{
        members: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              user_id: %Schema{type: :string},
              id_hash: %Schema{
                type: :string,
                description: "SHA-256 hex of the normalized identifier"
              },
              attrs: %Schema{
                type: :object,
                additionalProperties: %Schema{type: :string},
                description: "the list.<column> values (masked without pii:read)"
              }
            }
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "audience_lists.members",
    summary: "List an audience list's members",
    description:
      "A page of the list's current members (users matched by its latest finished import) by user id, with the " <>
        "hashed identifier and the list.<column> values (masked without pii:read). limit (default 100), after.",
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/audience-lists/:id/members"},
    risk: :read,
    toolset: :messaging,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "aul_01h455vb4pex5vsknk084sn02q", limit: 1},
        output: %{
          members: [
            %{
              user_id: "usr_01h455vb4pex5vsknk084sn02q",
              id_hash: String.duplicate("ab", 32),
              attrs: %{"First name" => "Ada"}
            }
          ],
          next: "usr_01h455vb4pex5vsknk084sn02q"
        },
        note: "the first member"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, page} <-
           AudienceLists.members(opts[:target].env_id, input.id,
             limit: input.limit || 100,
             after: input.after
           ) do
      {:ok,
       if(opts[:mask_pii], do: %{page | members: Enum.map(page.members, &mask/1)}, else: page)}
    end
  end

  # list columns are free-form uploaded data: every value is masked without pii:read
  defp mask(m), do: %{m | attrs: Map.new(m.attrs, fn {k, _} -> {k, "[pii]"} end)}
end

defmodule Ket.Ops.Messaging.AudienceListsUnmatched do
  @moduledoc "Op `audience_lists.unmatched` (22 §4.2)."

  alias Ket.Messaging.AudienceLists
  alias Ket.Ops.Messaging.{AudienceListRef, Schemas}
  alias OpenApiSpex.Schema

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AudienceListsUnmatchedOutput",
      type: :object,
      properties: %{
        url: %Schema{
          type: :string,
          description: "download link (1 h): CSV line,identifier,reason"
        },
        expires_at: %Schema{type: :string, format: :"date-time"},
        rows: %Schema{type: :integer, description: "unmatched and invalid rows in the file"}
      }
    })
  end

  use Ket.Op,
    name: "audience_lists.unmatched",
    summary: "Download an audience list's unmatched rows",
    description:
      "A download link (valid 1 h) for the latest import's unmatched and invalid rows as CSV (line, identifier, " <>
        "reason), kept 7 days after the import. The rows hold raw identifiers: the caller needs pii:read.",
    permission: "messaging:read",
    scope: :environment,
    input: AudienceListRef,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/audience-lists/:id/unmatched"},
    risk: :read,
    audit_read: true,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "aul_01h455vb4pex5vsknk084sn02q"},
        output: %{
          url: "https://storage.example.com/audience-lists/unmatched.csv?sig=...",
          expires_at: "2026-03-01T11:00:00Z",
          rows: 160
        },
        note: "fix and re-upload the rows"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    # 07 §5.14 control 4: an agent never reads raw end-user identifiers
    if actor.kind != :agent and Ket.Authz.can?(actor, "pii:read", t),
      do: AudienceLists.unmatched(t, input.id),
      else:
        {:error,
         Ket.Error.new(:forbidden, "the unmatched rows need pii:read", %{permission: "pii:read"})}
  end
end

defmodule Ket.Ops.Messaging.BroadcastsEstimate do
  @moduledoc "Op `broadcasts.estimate` (22 §4.3)."

  alias Ket.Messaging.{Broadcasts, Journeys}
  alias Ket.Messaging.Broadcasts.{Block, Estimate}
  alias Ket.Ops.Messaging.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.Schemas

    OpenApiSpex.schema(%{
      title: "BroadcastsEstimateInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: %Schema{
          type: :string,
          description: "broadcast id or key (its draft's broadcast block)"
        },
        broadcast: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "a broadcast block to estimate instead of id: audience, channels, delivery, variants, ab, holdout, schedule"
        },
        sample: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 10_000,
          description: "reachability sample (default 1000)"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    @count %Schema{
      type: :object,
      properties: %{
        channel: %Schema{type: :string},
        recipients: %Schema{type: :integer},
        rate: %Schema{type: :number}
      }
    }

    OpenApiSpex.schema(%{
      title: "BroadcastsEstimateOutput",
      type: :object,
      properties: %{
        audience: %Schema{type: :integer, description: "exact audience size"},
        parts: %Schema{
          type: :object,
          properties: %{
            include: %Schema{type: :array, items: %Schema{type: :integer}},
            exclude: %Schema{type: :array, items: %Schema{type: :integer}}
          },
          description: "users each include/exclude part matches on its own"
        },
        sample: %Schema{type: :integer, description: "members sampled for reachability"},
        delivery: %Schema{type: :string, enum: ~w(first_reachable all)},
        channels: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              channel: %Schema{type: :string},
              connection: %Schema{type: :string, nullable: true},
              reachable: %Schema{type: :integer},
              interval: %Schema{
                type: :array,
                items: %Schema{type: :integer},
                description: "95 % interval"
              },
              rate: %Schema{type: :number},
              suppressed: %Schema{
                type: :array,
                items: %Schema{
                  type: :object,
                  properties: %{
                    reason: %Schema{type: :string},
                    recipients: %Schema{type: :integer},
                    rate: %Schema{type: :number}
                  }
                },
                description: "top 5 reasons"
              }
            }
          }
        },
        first_reachable: %Schema{
          type: :array,
          nullable: true,
          items: @count,
          description: "where recipients land with delivery first_reachable (none: no channel)"
        },
        split: %Schema{
          type: :object,
          additionalProperties: true,
          description: "mode, holdout, test, remainder, variants"
        },
        eta_seconds: %Schema{type: :integer}
      }
    })
  end

  use Ket.Op,
    name: "broadcasts.estimate",
    summary: "Estimate a broadcast",
    description: """
    Estimates a broadcast block (a broadcast's draft by id, or a block given as broadcast): the exact audience
    (include parts by match any/all, minus exclude parts, limit sampling) with each part's own count; per channel
    the reachable recipients from a sample (address, consent, topic, unsubscribes, suppressions and the audience
    where), with a 95 % interval and the top suppression reasons; the holdout/test/variant split and an ETA.
    Counts only; nothing is sent.
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/broadcasts/estimate"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "december-newsletter"},
        output: %{
          audience: 12_000,
          parts: %{include: [12_400], exclude: [400]},
          sample: 1000,
          delivery: "first_reachable",
          channels: [
            %{
              channel: "email",
              connection: nil,
              reachable: 10_800,
              interval: [10_570, 11_010],
              rate: 0.9,
              suppressed: [%{reason: "no_address", recipients: 960, rate: 0.08}]
            }
          ],
          first_reachable: [
            %{channel: "email", recipients: 10_800, rate: 0.9},
            %{channel: "none", recipients: 1200, rate: 0.1}
          ],
          split: %{
            mode: "off",
            holdout: 0,
            test: 0,
            remainder: 0,
            variants: [%{key: "a", recipients: 12_000}]
          },
          eta_seconds: 26
        },
        note: "a newsletter's reach"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env = opts[:target].env

    with {:ok, raw} <- block(env, input),
         {:ok, b} <- checked(env, raw),
         do: Estimate.run(env, b, sample: input.sample || 1_000)
  end

  defp block(_env, %{broadcast: %{} = b}), do: {:ok, Schemas.plain(b)}

  defp block(env, %{id: id}) when is_binary(id) do
    with {:ok, j} <- Journeys.get(env.id, id) do
      case from_draft(j.draft || %{}) do
        nil ->
          {:error,
           Ket.Error.new(:invalid_input, "the broadcast has no audience to estimate", %{
             field: "id"
           })}

        b ->
          {:ok, b}
      end
    end
  end

  defp block(_env, _),
    do: {:error, Ket.Error.new(:invalid_input, "pass id or broadcast", %{field: "id"})}

  defp from_draft(%{"broadcast" => %{} = b}), do: b

  # a cohort broadcast with a send node (#118): the same block its shortcut would build
  defp from_draft(%{"trigger" => %{"cohort" => c}, "nodes" => nodes}) when is_binary(c) do
    send = Enum.find_value(nodes, %{}, fn {_, n} -> if n["type"] == "send", do: n end)

    Broadcasts.shortcut(%{
      audience: %{"include" => [%{"cohort" => c}]},
      channel: send["channel"],
      connection: send["connection"],
      topic: send["topic"],
      template: send["template"],
      locale: send["locale"]
    })["broadcast"]
  end

  defp from_draft(_), do: nil

  defp checked(env, b) do
    case Block.check(env, b) do
      {:ok, compiled} ->
        {:ok, compiled}

      {:error, [{field, msg} | _] = errors} ->
        {:error,
         Ket.Error.new(:invalid_input, "#{field}: #{msg}", %{
           field: field,
           errors: Enum.map(errors, fn {f, m} -> %{field: f, message: m} end)
         })}
    end
  end
end
