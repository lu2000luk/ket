defmodule Ket.Ops.Peering.RequestView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Peering.Schemas
  alias Ket.Peering.{Request, Requests}
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "KetPeeringRequest",
    type: :object,
    properties: %{
      id: Schemas.request_ref(),
      status: %Schema{
        type: :string,
        enum: Enum.map(Request.statuses(), &to_string/1),
        description: "approved: the key waits for the requester; claimed: it connected"
      },
      code: %Schema{
        type: :string,
        description: "must equal the code the requesting admin sees; reject the request otherwise"
      },
      requester: %Schema{
        type: :object,
        description:
          "what the requester says about itself, unverified, and the address it called from",
        properties: %{
          instance_id: %Schema{type: :string},
          name: %Schema{type: :string},
          url: %Schema{type: :string},
          ket_version: Schemas.nstr(),
          ip: Schemas.nstr()
        }
      },
      requested: %Schema{type: :object, properties: Schemas.scope_props()},
      reason: Schemas.nstr("why it was rejected"),
      share_id: Schemas.nstr("the share an approval created"),
      expires_at: Schemas.ts(),
      decided_at: Schemas.ts(),
      decided_by: Schemas.nstr(),
      created_at: Schemas.ts()
    }
  })

  @doc false
  def render(r),
    do: %{
      id: r.id,
      status: to_string(r.status),
      code: Requests.code(r),
      requester: %{
        instance_id: r.requester_instance_id,
        name: r.requester_name,
        url: r.requester_url,
        ket_version: r.requester_version,
        ip: r.requester_ip
      },
      requested: Schemas.requested(r.requested),
      reason: r.reason,
      share_id: r.share_id,
      expires_at: r.expires_at,
      decided_at: r.decided_at,
      decided_by: r.decided_by,
      created_at: r.inserted_at
    }

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: Schemas.ids().request_id,
          status: "pending",
          code: "KET-7F3K-9QXT-2M8D",
          requester: %{
            instance_id: Schemas.ids().local_instance,
            name: "ket.partner.example",
            url: "https://ket.partner.example",
            ket_version: "1.0.0",
            ip: "203.0.113.7"
          },
          requested: Schemas.scope_example(),
          reason: nil,
          share_id: nil,
          expires_at: "2026-12-02T10:00:00.000000Z",
          decided_at: nil,
          decided_by: nil,
          created_at: Schemas.ts_example()
        },
        over
      )
end

defmodule Ket.Ops.Peering.RequestsList do
  @moduledoc "Op `peering_requests.list` (21 §8.3)."
  alias Ket.Ops.Page
  alias Ket.Ops.Peering.{RequestView, Schemas}
  alias Ket.Peering.{Request, Requests}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "PeeringRequestsListInput",
        Page.input()
        |> Map.merge(Schemas.org())
        |> Map.merge(%{
          status: %Schema{type: :string, enum: Enum.map(Request.statuses(), &to_string/1)},
          code: %Schema{
            type: :string,
            maxLength: 40,
            description: "only the request with this pairing code (`KET-XXXX-XXXX-XXXX`)"
          }
        }),
        [:org_id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.output("PeeringRequestsListOutput", %{
        requests: %Schema{type: :array, items: RequestView},
        next: Page.next()
      })
    )
  end

  use Ket.Op,
    name: "peering_requests.list",
    summary: "List pairing requests of other Ket instances",
    description: """
    The Peering inbox: requests of other Ket instances to share data with them, newest first, paged with limit/after.
    Pending ones belong to the whole instance until an org's admin decides; decided ones show in that org. Filters:
    status, code (what the other admin reads out). Compare the code before approving with peering_requests.approve.
    New requests arrive only while peering_settings.get says window or on.
    """,
    permission: "shares:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/peering/requests"},
    risk: :read,
    toolset: :peering,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, status: "pending"},
        output: %{requests: [RequestView.example()], next: nil},
        note: "what waits for an answer"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    opts = [status: input.status, code: input.code] ++ Page.opts(input)

    with {:ok, {rows, next}} <- Requests.list(input.org_id, opts),
         do: {:ok, %{requests: Enum.map(rows, &RequestView.render/1), next: next}}
  end
end

defmodule Ket.Ops.Peering.RequestsGet do
  @moduledoc "Op `peering_requests.get` (21 §8.3)."
  alias Ket.Ops.Peering.{RequestView, Schemas}
  alias Ket.Peering.{Requests, Scope}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "PeeringRequestsGetInput",
        Map.put(Schemas.org(), :request_id, Schemas.request_ref()),
        [:org_id, :request_id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.output("PeeringRequestsGetOutput", %{
        request: RequestView,
        in_org: %Schema{
          type: :object,
          description: "what approving it unchanged gives in this org",
          properties: %{
            projects: Schemas.all_or("project ids"),
            envs: Schemas.all_or("environment ids"),
            unknown:
              Schemas.strings("requested projects and environments that do not exist in this org")
          }
        }
      })
    )
  end

  use Ket.Op,
    name: "peering_requests.get",
    summary: "Get a pairing request",
    description: """
    One pairing request by kpr_ id as peering_requests.list shows it, plus in_org: the projects and environments of
    this org its names resolve to, and the names that exist nowhere here.
    """,
    permission: "shares:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/peering/requests/:request_id"},
    risk: :read,
    toolset: :peering,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, request_id: Schemas.ids().request_id},
        output: %{
          request: RequestView.example(),
          in_org: %{
            projects: [Schemas.ids().project_id],
            envs: [Schemas.ids().env_id],
            unknown: []
          }
        },
        note: "before approving it"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    with {:ok, r} <- Requests.get(input.org_id, input.request_id) do
      scope = Scope.resolve(r.requested, input.org_id)

      {:ok,
       %{
         request: RequestView.render(r),
         in_org: %{
           projects: scope.projects || "*",
           envs: scope.envs || "*",
           unknown: scope.unknown
         }
       }}
    end
  end
end

defmodule Ket.Ops.Peering.RequestsApprove do
  @moduledoc "Op `peering_requests.approve` (21 §8.3)."
  alias Ket.Error
  alias Ket.Ops.PeerGate
  alias Ket.Ops.Peering.{RequestView, Schemas, ShareView}
  alias Ket.Peering.{Requests, Scope, Seal}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "PeeringRequestsApproveInput",
        Schemas.share_input()
        # these two widen what was asked: `ket_shares.update` after the approval
        |> Map.drop([:allow_destructive, :pii])
        |> Map.merge(Schemas.org())
        |> Map.merge(%{
          request_id: Schemas.request_ref(),
          code: %Schema{
            type: :string,
            minLength: 4,
            maxLength: 40,
            description:
              "the code the other admin reads out, whole or its last 4 characters; another code refuses the approval"
          }
        }),
        [:org_id, :request_id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.output("PeeringRequestsApproveOutput", %{request: RequestView, share: ShareView})
    )
  end

  use Ket.Op,
    name: "peering_requests.approve",
    summary: "Approve a pairing request",
    description: """
    Gives the other Ket instance a share with what it asked for, or less: projects, envs, data_kinds, mode, ops, push
    and expires_at replace the requested ones and must stay inside them; row_filters, limits, ip_allow and sql narrow
    further. Pass the code the other admin reads out as code: a request with another code is refused. The share's key is sealed to the
    requester and never shown; its instance picks it up within seconds and has a day to do so. push needs the target
    environment here, {events: {env_id}}: requested kinds left out are not allowed. PII comes masked and destructive
    Ops are off; ket_shares.update can change both later.
    """,
    permission: "shares:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/peering/requests/:request_id/approve"},
    risk: :egress,
    confirm: :always,
    toolset: :peering,
    sensitive: true,
    undo: {:inverse, "ket_shares.revoke"},
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          request_id: Schemas.ids().request_id,
          data_kinds: ["events"]
        },
        output: %{
          request:
            RequestView.example(%{
              status: "approved",
              share_id: Schemas.ids().share_id,
              decided_at: Schemas.ts_example(),
              decided_by: Schemas.ids().member_id
            }),
          share: Schemas.share_example(%{name: "ket.partner.example", data_kinds: ["events"]})
        },
        note: "events only, of the events and flags asked for"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    changes = Schemas.attrs(input, opts, [:ops])

    with {:ok, r} <- Requests.get(input.org_id, input.request_id),
         :ok <- code(input.code, Requests.code(r)),
         asked = Scope.resolve(r.requested, input.org_id),
         {:ok, attrs} <- Scope.narrow(asked, changes, DateTime.utc_now()),
         :ok <- ops_inside(attrs, asked),
         :ok <- if(changes[:ops], do: Schemas.check_patterns(attrs), else: :ok),
         attrs = Map.merge(attrs, %{allow_destructive: false, pii: :masked}),
         {:ok, r, share} <- Requests.approve(r, input.org_id, attrs, Schemas.by(actor)) do
      {:ok, %{request: RequestView.render(r), share: Schemas.share(share)},
       attrs
       |> Map.new(fn {k, v} -> {k, [nil, v]} end)
       |> Map.merge(%{share_id: [nil, share.id], request_id: [nil, r.id]})}
    end
  end

  defp code(nil, _shown), do: :ok

  defp code(typed, shown) do
    typed = Seal.normalize_code(typed)

    if typed == shown or
         (byte_size(typed) == 8 and String.ends_with?(shown, String.slice(typed, 3, 5))),
       do: :ok,
       else:
         {:error,
          Error.new(
            :invalid_input,
            "that is not the code of this request: it may come from someone else. Find the right one with peering_requests.list and its code, or reject this one",
            %{reason: "wrong_code", field: "code"}
          )}
  end

  # patterns are compared by the Ops they allow, not by their text
  defp ops_inside(%{ops: same}, %{ops: same}), do: :ok

  defp ops_inside(attrs, asked) do
    names = fn scope -> scope |> PeerGate.ops() |> Enum.map(& &1.name) end

    case names.(attrs) -- names.(asked) do
      [] ->
        :ok

      wider ->
        {:error,
         Error.new(
           :invalid_input,
           "an approval can only narrow the request: ops would also allow #{wider |> Enum.take(5) |> Enum.join(", ")}. Approve it narrower, then widen the share with ket_shares.update",
           %{reason: "wider_than_requested", fields: [:ops]}
         )}
    end
  end
end

defmodule Ket.Ops.Peering.RequestsReject do
  @moduledoc "Op `peering_requests.reject` (21 §8.3)."
  alias Ket.Ops.Peering.{RequestView, Schemas}
  alias Ket.Peering.Requests

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(
      Schemas.input(
        "PeeringRequestsRejectInput",
        Map.merge(Schemas.org(), %{
          request_id: Schemas.request_ref(),
          reason: %Schema{
            type: :string,
            maxLength: 200,
            description: "shown to the requesting admin"
          }
        }),
        [:org_id, :request_id]
      )
    )
  end

  use Ket.Op,
    name: "peering_requests.reject",
    summary: "Reject a pairing request",
    description: """
    Refuses a pending pairing request; the requesting instance sees it, with the reason, within seconds. Nothing was
    shared. The other side can ask again while requests are open.
    """,
    permission: "shares:admin",
    scope: :org,
    input: Input,
    output: RequestView,
    http: {:post, "/api/v1/orgs/:org_id/peering/requests/:request_id/reject"},
    risk: :write,
    toolset: :peering,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          request_id: Schemas.ids().request_id,
          reason: "ask for events only"
        },
        output:
          RequestView.example(%{
            status: "rejected",
            reason: "ask for events only",
            decided_at: Schemas.ts_example(),
            decided_by: Schemas.ids().member_id
          }),
        note: "it asked for too much"
      }
    ]

  @impl true
  def run(actor, input, _opts) do
    with {:ok, r} <- Requests.get(input.org_id, input.request_id),
         {:ok, r} <- Requests.reject(r, input.org_id, input.reason, Schemas.by(actor)),
         do:
           {:ok, RequestView.render(r),
            %{status: ["pending", "rejected"], reason: [nil, r.reason]}}
  end
end

defmodule Ket.Ops.Peering.SettingsView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Peering.Schemas
  alias Ket.Peering.Instance
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "PeeringSettings",
    type: :object,
    properties: %{
      requests: %Schema{
        type: :string,
        enum: ~w(off window on),
        description: "whether other instances may ask for a pairing now"
      },
      window_until: Schemas.ts("when an open window closes"),
      window_s: %Schema{
        type: :integer,
        description: "how long a window lasts (KET_PEERING_WINDOW_S)"
      },
      instance_id: %Schema{type: :string, description: "this instance's id, which peers pin"},
      instance_name: %Schema{
        type: :string,
        description: "the name peers see (KET_INSTANCE_NAME, else the host of the public URL)"
      },
      public_url: Schemas.nstr("needed to ask another instance for a pairing (KET_PUBLIC_URL)")
    }
  })

  @doc false
  def render do
    {mode, until} = Instance.requests()

    %{
      requests: to_string(mode),
      window_until: until,
      window_s: Instance.setting(:peering_window_s),
      instance_id: Instance.id(),
      instance_name: Instance.name(),
      public_url: Instance.public_url()
    }
  end

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          requests: "off",
          window_until: nil,
          window_s: 1800,
          instance_id: Schemas.ids().remote_instance,
          instance_name: "ket.example.com",
          public_url: "https://ket.example.com"
        },
        over
      )
end

defmodule Ket.Ops.Peering.SettingsGet do
  @moduledoc "Op `peering_settings.get` (21 §8.3)."
  alias Ket.Ops.Peering.{Schemas, SettingsView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.input("PeeringSettingsGetInput", Schemas.org(), [:org_id]))
  end

  use Ket.Op,
    name: "peering_settings.get",
    summary: "Whether this instance takes pairing requests",
    description: """
    Whether other Ket instances may ask this one for a pairing: off (default), window (open until window_until) or on;
    and who this instance is to its peers: its id, name and public URL. Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: SettingsView,
    http: {:get, "/api/v1/orgs/:org_id/admin/peering"},
    risk: :read,
    toolset: :peering,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id},
        output: SettingsView.example(),
        note: "the default: closed"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, SettingsView.render()}
end

defmodule Ket.Ops.Peering.SettingsUpdate do
  @moduledoc "Op `peering_settings.update` (21 §8.3)."
  alias Ket.Ops.Peering.{Schemas, SettingsView}
  alias Ket.Peering.Instance

  @modes %{"off" => :off, "window" => :window, "on" => :on}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(
      Schemas.input(
        "PeeringSettingsUpdateInput",
        Map.put(Schemas.org(), :requests, %Schema{type: :string, enum: ~w(off window on)}),
        [:org_id, :requests]
      )
    )
  end

  use Ket.Op,
    name: "peering_settings.update",
    summary: "Open or close pairing requests",
    description: """
    Sets whether other Ket instances may ask this one for a pairing: window opens it for 30 minutes
    (KET_PEERING_WINDOW_S) from now, on keeps it open, off closes it. Open means anyone who reaches this instance can
    file a request (10 an hour per address, 50 pending); nothing is shared before an admin approves. Refused when
    KET_PEERING_REQUESTS is set in the environment. Needs instance admin; audited.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: SettingsView,
    http: {:patch, "/api/v1/orgs/:org_id/admin/peering"},
    risk: :write,
    toolset: :peering,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, requests: "window"},
        output:
          SettingsView.example(%{
            requests: "window",
            window_until: "2026-12-01T10:30:00.000000Z"
          }),
        note: "the other admin is about to ask"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    {before, _} = Instance.requests()

    case Instance.set_requests(@modes[input.requests]) do
      {:ok, _} ->
        {:ok, SettingsView.render(), %{requests: [to_string(before), input.requests]}}

      {:error, msg} ->
        {:error, Ket.Error.new(:invalid_input, msg)}
    end
  end
end
