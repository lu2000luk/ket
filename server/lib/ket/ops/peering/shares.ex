defmodule Ket.Ops.Peering.SharesList do
  @moduledoc "Op `ket_shares.list` (21 §8.1)."
  alias Ket.Ops.Page
  alias Ket.Ops.Peering.Schemas
  alias Ket.Peering.Shares
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "KetSharesListInput",
        "name or description"
        |> Page.search_input()
        |> Map.merge(Schemas.org())
        |> Map.put(:revoked, %Schema{
          type: :boolean,
          description: "also revoked shares (default false)"
        }),
        [:org_id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Peering.ShareView

    OpenApiSpex.schema(
      Schemas.output("KetSharesListOutput", %{
        shares: %Schema{type: :array, items: ShareView},
        next: Page.next()
      })
    )
  end

  use Ket.Op,
    name: "ket_shares.list",
    summary: "List the shares given to other Ket instances",
    description: """
    Lists the org's Ket shares, newest first, paged with limit/after: what each other Ket instance may read, call and
    push (projects, envs, data_kinds, row_filters, mode, ops, push, pii, sql, limits, ip_allow, expires_at), its
    status (active, expired, revoked), the pinned peer (null until its first handshake), the active key's prefix and
    the last use. q searches name and description; revoked: true adds the revoked ones. Public dashboard links are
    shares.list.
    """,
    permission: "shares:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/ket_shares"},
    risk: :read,
    toolset: :peering,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id},
        output: %{shares: [Schemas.share_example()], next: nil},
        note: "every live share"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    opts = [{:revoked, input.revoked} | Page.opts(input)]

    with {:ok, {rows, next}} <- Shares.list(input.org_id, opts),
         do: {:ok, %{shares: Schemas.shares(rows), next: next}}
  end
end

defmodule Ket.Ops.Peering.SharesGet do
  @moduledoc "Op `ket_shares.get` (21 §8.1)."
  alias Ket.Ops.PeerGate
  alias Ket.Ops.Peering.Schemas
  alias Ket.Peering.Shares

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "KetSharesGetInput",
        Map.put(Schemas.org(), :share_id, Schemas.share_ref()),
        [:org_id, :share_id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Peering.ShareView

    OpenApiSpex.schema(
      Schemas.output("KetSharesGetOutput", %{
        share: ShareView,
        allowed_ops: Schemas.strings("every Op the peer may call now, by name")
      })
    )
  end

  use Ket.Op,
    name: "ket_shares.get",
    summary: "Get a Ket share",
    description: """
    One Ket share by ksh_ id as ket_shares.list shows it, plus allowed_ops: the names of the Ops the peer may call
    under its data kinds, mode, ops patterns and filters. An Op that reads a filtered data kind is not among them:
    Ops do not apply row filters.
    """,
    permission: "shares:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/ket_shares/:share_id"},
    risk: :read,
    toolset: :peering,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, share_id: Schemas.ids().share_id},
        output: %{share: Schemas.share_example(), allowed_ops: ["flags.get", "flags.list"]},
        note: "a read share of events and flags (Ops shortened)"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    with {:ok, share} <- Shares.get(input.org_id, input.share_id),
         do:
           {:ok,
            %{
              share: Schemas.share(share),
              allowed_ops: share |> PeerGate.ops() |> Enum.map(& &1.name)
            }}
  end
end

defmodule Ket.Ops.Peering.KeyOutput do
  @moduledoc false
  # a share with its new key, shown once
  require OpenApiSpex
  alias Ket.Ops.Peering.{Schemas, ShareView}
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(
    Schemas.output("KetShareKeyOutput", %{
      share: ShareView,
      key: %Schema{
        type: :string,
        description:
          "the share key (`ket_shr_…`), shown once: paste it into the other instance's `ket` integration"
      }
    })
  )

  @doc false
  def example,
    do: %{share: Schemas.share_example(), key: "ket_shr_4fQ2xN8sV1bTq7Wc9ZpLr3Yk6HdMj0Ua2Ef5Gt8R"}
end

defmodule Ket.Ops.Peering.SharesCreate do
  @moduledoc "Op `ket_shares.create` (21 §8.1-§8.2)."
  alias Ket.Ops.Peering.{KeyOutput, Schemas}
  alias Ket.Peering.Shares

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "KetSharesCreateInput",
        Map.merge(Schemas.share_input(), Schemas.org()),
        [:org_id, :name]
      )
    )
  end

  use Ket.Op,
    name: "ket_shares.create",
    summary: "Share data with another Ket instance",
    description: """
    Creates a share for one other Ket instance and returns its key (ket_shr_) once. The key's whole authority is the
    share: projects and envs ("*" by default), data_kinds, KEX row_filters, mode (read by default), ops patterns
    (null: the read Ops of the data kinds), push targets, pii (masked by default), sql, limits, ip_allow and
    expires_at. Organization, member, key, secret and admin Ops are never shared, whatever ops says. The
    first instance that connects with the key is pinned to the share. For a connection without copying a key, let the
    other side ask with ket_peers.pair and approve it with peering_requests.approve.
    """,
    permission: "shares:admin",
    scope: :org,
    input: Input,
    output: KeyOutput,
    http: {:post, "/api/v1/orgs/:org_id/ket_shares"},
    risk: :egress,
    confirm: :always,
    toolset: :peering,
    # the key never reaches a model
    exposure: [:rest],
    sensitive: true,
    secret_output: true,
    undo: {:inverse, "ket_shares.revoke"},
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          name: "partner reporting",
          projects: [Schemas.ids().project_id],
          data_kinds: ["events", "flags"]
        },
        output: KeyOutput.example(),
        note: "read-only events and flags of one project"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = Schemas.attrs(input, opts, [])

    with {:ok, share, key} <- Shares.create(input.org_id, attrs, Schemas.by(actor)),
         :ok <- Schemas.check_patterns(share) do
      {:ok, %{share: Schemas.share(share), key: key},
       Map.new(attrs, fn {k, v} -> {k, [nil, v]} end) |> Map.put(:share_id, [nil, share.id])}
    end
  end
end

defmodule Ket.Ops.Peering.SharesUpdate do
  @moduledoc "Op `ket_shares.update` (21 §8.1)."
  alias Ket.Ops.Peering.{Schemas, ShareView}
  alias Ket.Peering.Shares

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(
      Schemas.input(
        "KetSharesUpdateInput",
        Schemas.share_input()
        |> Map.merge(Schemas.org())
        |> Map.merge(%{
          share_id: Schemas.share_ref(),
          reset_peer: %Schema{
            type: :boolean,
            description:
              "forget the pinned peer: the next instance that connects with the key is pinned (after the peer was reinstalled)"
          }
        }),
        [:org_id, :share_id]
      )
    )
  end

  use Ket.Op,
    name: "ket_shares.update",
    summary: "Change a Ket share",
    description: """
    Changes a live share: the fields given replace theirs (row_filters, push, limits and lists as a whole; null
    clears description, ops and expires_at). It applies to the peer's next call on every node within a second; the
    key stays the same. Adding data kinds, Ops, pii: raw or allow_destructive gives the other instance more access
    to this org. reset_peer pins the share again after peer_identity_changed.
    """,
    permission: "shares:admin",
    scope: :org,
    input: Input,
    output: ShareView,
    http: {:patch, "/api/v1/orgs/:org_id/ket_shares/:share_id"},
    risk: :egress,
    confirm: :always,
    toolset: :peering,
    sensitive: true,
    idempotent: true,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          share_id: Schemas.ids().share_id,
          row_filters: %{"events" => "event.name == 'purchase'"}
        },
        output: Schemas.share_example(%{row_filters: %{"events" => "event.name == 'purchase'"}}),
        note: "only purchase events from now on"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = Schemas.attrs(input, opts, [:description, :ops, :expires_at])

    with {:ok, share} <- Shares.get(input.org_id, input.share_id),
         {:ok, share, changes} <- Shares.update(share, attrs, Schemas.by(actor)),
         # only new patterns: narrowing the rest of a share must never fail on them
         :ok <- if(attrs[:ops], do: Schemas.check_patterns(share), else: :ok),
         do: {:ok, Schemas.share(share), changes}
  end
end

defmodule Ket.Ops.Peering.SharesRevoke do
  @moduledoc "Op `ket_shares.revoke` (21 §8.1)."
  alias Ket.Ops.Peering.{Schemas, ShareView}
  alias Ket.Peering.Shares

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "KetSharesRevokeInput",
        Map.put(Schemas.org(), :share_id, Schemas.share_ref()),
        [:org_id, :share_id]
      )
    )
  end

  use Ket.Op,
    name: "ket_shares.revoke",
    summary: "Revoke a Ket share",
    description: """
    Ends a share and its keys on every node within a second: the other instance gets 401 from then on. Data it
    already copied stays with it. A revoked share cannot come back; create a new one.
    """,
    permission: "shares:admin",
    scope: :org,
    input: Input,
    output: ShareView,
    http: {:post, "/api/v1/orgs/:org_id/ket_shares/:share_id/revoke"},
    risk: :irreversible,
    undo: :irreversible,
    toolset: :peering,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, share_id: Schemas.ids().share_id},
        output:
          Schemas.share_example(%{
            status: "revoked",
            key: nil,
            revoked_at: Schemas.ts_example(),
            revoked_by: Schemas.ids().member_id
          }),
        note: "the partnership ended"
      }
    ]

  @impl true
  def run(actor, input, _opts) do
    with {:ok, share} <- Shares.get(input.org_id, input.share_id),
         {:ok, share} <- Shares.revoke(share, Schemas.by(actor)),
         do: {:ok, Schemas.share(share), %{revoked_at: [nil, share.revoked_at]}}
  end
end

defmodule Ket.Ops.Peering.SharesRotateKey do
  @moduledoc "Op `ket_shares.rotate_key` (21 §8.2)."
  alias Ket.Ops.Peering.{KeyOutput, Schemas}
  alias Ket.Peering.Shares

  @default_grace_s 86_400

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(
      Schemas.input(
        "KetSharesRotateKeyInput",
        Map.merge(Schemas.org(), %{
          share_id: Schemas.share_ref(),
          grace_s: %Schema{
            type: :integer,
            minimum: 0,
            description:
              "seconds the old key still works (default 86400, at most KET_PEERING_MAX_GRACE_DAYS, 30 days; 0: ends now)"
          }
        }),
        [:org_id, :share_id]
      )
    )
  end

  use Ket.Op,
    name: "ket_shares.rotate_key",
    summary: "Give a Ket share a new key",
    description: """
    Issues a new key for the share and returns it once; the scope and the pinned peer stay. The old key works for
    grace_s more seconds (default a day), time to paste the new one into the other instance's ket integration. With a
    leaked key pass grace_s: 0. An older key still in its own grace ends now.
    """,
    permission: "shares:admin",
    scope: :org,
    input: Input,
    output: KeyOutput,
    http: {:post, "/api/v1/orgs/:org_id/ket_shares/:share_id/rotate_key"},
    risk: :egress,
    confirm: :always,
    toolset: :peering,
    exposure: [:rest],
    sensitive: true,
    secret_output: true,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, share_id: Schemas.ids().share_id, grace_s: 0},
        output: KeyOutput.example(),
        note: "the key leaked"
      }
    ]

  @impl true
  def run(actor, input, _opts) do
    grace = input.grace_s || @default_grace_s

    with {:ok, share} <- Shares.get(input.org_id, input.share_id),
         {:ok, token, key} <- Shares.rotate_key(share, grace, Schemas.by(actor)),
         do:
           {:ok, %{share: Schemas.share(share), key: token},
            %{key_id: [nil, key.id], grace_s: [nil, grace]}}
  end
end

defmodule Ket.Ops.Peering.SharesUsage do
  @moduledoc "Op `ket_shares.usage` (21 §8.1): the request counters of a share."
  alias Ket.Ops.Peering.Schemas
  alias Ket.Peering.Shares
  alias OpenApiSpex.Schema

  @max_days 90
  @default_days 7

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "KetSharesUsageInput",
        Map.merge(Schemas.org(), %{
          share_id: Schemas.share_ref(),
          since: %Schema{
            type: :string,
            format: :"date-time",
            description: "start of the window (default 7 days ago, at most 90 days ago)"
          }
        }),
        [:org_id, :share_id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    @count %{calls: %Schema{type: :integer}, errors: %Schema{type: :integer}}

    OpenApiSpex.schema(
      Schemas.output("KetSharesUsageOutput", %{
        since: Schemas.ts(),
        total: %Schema{type: :object, properties: @count},
        series: %Schema{
          type: :array,
          description: "calls per hour, oldest first (hours without calls left out)",
          items: %Schema{type: :object, properties: Map.put(@count, :hour, Schemas.ts())}
        },
        ops: %Schema{
          type: :array,
          description: "calls per Op, most first",
          items: %Schema{
            type: :object,
            properties: Map.put(@count, :op, %Schema{type: :string})
          }
        },
        truncated: %Schema{
          type: :boolean,
          description: "the window holds more hourly rows than one call reads: narrow it"
        }
      })
    )
  end

  use Ket.Op,
    name: "ket_shares.usage",
    summary: "Show how a Ket share is used",
    description: """
    How often the other instance called through the share since `since` (default 7 days ago, at most 90): the total,
    calls per hour and calls per Op, each with its errors (refused calls count as errors). Every key the share had
    counts. Counts reach the database within about a minute; each single call is in the audit log (audit.list with
    actor_kind peer and actor_id the ksh_ id).
    """,
    permission: "shares:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/ket_shares/:share_id/usage"},
    risk: :read,
    toolset: :peering,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, share_id: Schemas.ids().share_id},
        output: %{
          since: Schemas.ts_example(),
          total: %{calls: 42, errors: 1},
          series: [%{hour: Schemas.ts_example(), calls: 42, errors: 1}],
          ops: [
            %{op: "flags.list", calls: 40, errors: 1},
            %{op: "peering.hello", calls: 2, errors: 0}
          ],
          truncated: false
        },
        note: "the last week"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    with {:ok, share} <- Shares.get(input.org_id, input.share_id) do
      since = since(input.since)
      {rows, truncated} = share.id |> Ket.Keys.share_key_ids() |> Ket.Keys.usage(since: since)

      {:ok,
       %{
         since: since,
         total: sum(rows),
         series: by(rows, :hour) |> Enum.sort_by(& &1.hour, DateTime),
         ops: by(rows, :op) |> Enum.sort_by(&{-&1.calls, &1.op}),
         truncated: truncated
       }}
    end
  end

  defp since(at) do
    now = DateTime.utc_now()
    floor = DateTime.add(now, -@max_days * 86_400, :second)
    Enum.max([at || DateTime.add(now, -@default_days * 86_400, :second), floor], DateTime)
  end

  defp by(rows, field) do
    rows
    |> Enum.group_by(&Map.fetch!(&1, field))
    |> Enum.map(fn {v, rs} -> Map.put(sum(rs), field, v) end)
  end

  defp sum(rows),
    do: %{
      calls: rows |> Enum.map(& &1.calls) |> Enum.sum(),
      errors: rows |> Enum.map(& &1.errors) |> Enum.sum()
    }
end

defmodule Ket.Ops.Peering.SharesPreview do
  @moduledoc "Op `ket_shares.preview` (21 §8.1, §16): what a draft share would give."
  alias Ket.Ops.Insights.Query
  alias Ket.Ops.{Page, PeerGate}
  alias Ket.Ops.Peering.{Abilities, Schemas}
  alias Ket.Peering.{Export, Filters, FilterSQL}
  alias Ket.Repo
  alias OpenApiSpex.Schema

  @default_sample 20
  @max_sample 100

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "KetSharesPreviewInput",
        Schemas.share_input()
        |> Map.take([:data_kinds, :row_filters, :mode, :ops, :allow_destructive, :sql])
        |> Map.merge("Op name or summary" |> Page.search_input() |> Map.merge(Schemas.org()))
        |> Map.merge(%{
          env_id: %Schema{type: :string, description: "with sample: the environment to read"},
          sample: %Schema{
            type: :string,
            enum: Export.sampled(),
            description: "test the row filter of this data kind on the newest rows of env_id"
          },
          sample_rows: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 100,
            description: "rows to test (default 20)"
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
      Schemas.output("KetSharesPreviewOutput", %{
        ops: %Schema{
          type: :array,
          description: "the Ops that can be shared at all, by name",
          items: %Schema{
            type: :object,
            properties: %{
              name: %Schema{type: :string},
              summary: %Schema{type: :string},
              risk: %Schema{type: :string},
              data_kinds: Schemas.strings("what it reads or writes"),
              allowed: %Schema{type: :boolean},
              reason: Schemas.nstr("what refuses it: mode, data_kinds, ops, row_filter, ..."),
              fix: Schemas.nstr("what to change to allow it")
            }
          }
        },
        next: Page.next(),
        allowed_count: %Schema{type: :integer, description: "Ops the draft allows, on all pages"},
        variables: %Schema{
          type: :object,
          additionalProperties: %Schema{
            type: :object,
            additionalProperties: %Schema{type: :string}
          },
          description: "per data kind that takes a row filter: its variables and their types"
        },
        filter_errors: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string},
          description: "per data kind why its row filter does not compile"
        },
        sample: %Schema{
          type: :object,
          nullable: true,
          properties: %{
            data_kind: %Schema{type: :string},
            checked: %Schema{type: :integer},
            passed: %Schema{type: :integer},
            rows: %Schema{
              type: :array,
              items: %Schema{
                type: :object,
                properties: %{
                  passes: %Schema{type: :boolean},
                  row: %Schema{type: :object, additionalProperties: true}
                }
              }
            }
          }
        }
      })
    )
  end

  use Ket.Op,
    name: "ket_shares.preview",
    summary: "Check a Ket share before it is saved",
    description: """
    What a share with these data_kinds, row_filters, mode, ops, allow_destructive and sql would allow, without saving
    it: every Op that can be shared, whether the draft allows it and if not what to change (paged; q searches), the
    variables each data kind's row filter may use and the errors of the filters given. With sample and env_id it also
    tests the filter of that data kind on the newest rows there and marks the ones the other instance would get;
    personal data is masked without pii:read. Other fields are checked by ket_shares.create and ket_shares.update.
    """,
    permission: "shares:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/ket_shares/preview"},
    risk: :read,
    toolset: :peering,
    pii_output: true,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          data_kinds: ["flags"],
          q: "flags.list"
        },
        output: %{
          ops: [
            %{
              name: "flags.list",
              summary: "List flags",
              risk: "read",
              data_kinds: ["flags"],
              allowed: true,
              reason: nil,
              fix: nil
            }
          ],
          next: nil,
          allowed_count: 9,
          variables: %{},
          filter_errors: %{},
          sample: nil
        },
        note: "whether a share of flags allows flags.list"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    draft = %{
      data_kinds: input.data_kinds || [],
      row_filters: input.row_filters || %{},
      mode: input.mode || "read",
      ops: input.ops,
      allow_destructive: input.allow_destructive == true,
      sql: input.sql != false
    }

    errors = filter_errors(draft)
    ops = for op <- PeerGate.candidates(), do: {op, PeerGate.deny(draft, op)}
    shown = Enum.filter(ops, fn {op, _} -> Repo.Page.matches?(input.q, [op.name, op.summary]) end)

    with {:ok, sample} <- sample(input, draft, opts),
         {:ok, {page, next}} <-
           Repo.Page.list(shown, fn {op, _} -> op.name end, input.limit, input.after) do
      {:ok,
       %{
         ops: Enum.map(page, &op/1),
         next: next,
         allowed_count: Enum.count(ops, fn {_, denied} -> denied == nil end),
         variables:
           for(k <- draft.data_kinds, vars = Filters.variables(k), into: %{}, do: {k, vars}),
         filter_errors: errors,
         sample: sample
       }}
    end
  end

  defp op({op, denied}) do
    {reason, fix} = denied || {nil, nil}

    %{
      name: op.name,
      summary: op.summary,
      risk: to_string(op.risk),
      data_kinds: PeerGate.kinds(op),
      allowed: denied == nil,
      reason: reason,
      fix: fix
    }
  end

  defp filter_errors(draft) do
    for {kind, src} <- draft.row_filters,
        {:error, msg} <- [FilterSQL.compile(kind, src)],
        into: %{},
        do: {kind, msg}
  end

  defp sample(%{sample: nil}, _draft, _opts), do: {:ok, nil}

  defp sample(%{env_id: nil}, _draft, _opts),
    do: {:error, Ket.Error.new(:invalid_input, "sample needs env_id: the environment to read")}

  defp sample(%{sample: kind} = input, draft, opts) do
    n = min(input.sample_rows || @default_sample, @max_sample)
    creds = %{database: Query.database(), query: []}
    ctx = %{mask: Abilities.mask(opts)}

    case Export.sample(creds, input.env_id, kind, draft.row_filters[kind], n, ctx) do
      {:ok, rows} ->
        passed = Enum.count(rows, & &1.passes)
        {:ok, %{data_kind: kind, checked: length(rows), passed: passed, rows: rows}}

      # the filter does not compile: `filter_errors` says why
      {:error, msg} when is_binary(msg) ->
        {:ok, nil}

      error ->
        error
    end
  end
end
