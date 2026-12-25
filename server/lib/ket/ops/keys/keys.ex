defmodule Ket.Ops.Keys.Schemas do
  @moduledoc false
  alias Ket.{Actor, Error, Keys, Tenancy}
  alias Ket.Ops.Keys.Ceiling
  alias OpenApiSpex.Schema

  @ts "2026-03-01T10:00:00.000Z"
  @org "org_01h455vb4pex5vsknk084sn02q"
  @env "env_01h455vb4pex5vsknk084sn02q"
  @key "key_01h455vb4pex5vsknk084sn02q"
  @mem "mem_01h455vb4pex5vsknk084sn02q"

  def ids, do: %{org: @org, env: @env, key: @key, mem: @mem}

  def org_id, do: %Schema{type: :string, description: "Org id (`org_...`)"}
  def key_id, do: %Schema{type: :string, description: "`key_` id"}

  def grant,
    do: %Schema{
      type: :object,
      description:
        "R-19 grant (01 §4.5): exactly one of `perm` / `role`, exactly one of `envs` / `projects`, optional `match`",
      properties: %{
        perm: %Schema{
          type: :string,
          description: "`<resource>:<action>` or `<resource>:*`, e.g. `flags:write`"
        },
        role: %Schema{
          type: :string,
          description:
            "a built-in role whose matrix applies (owner, admin, member, viewer, project_admin, developer, analyst)"
        },
        envs: %Schema{description: "`[env_…]` or `\"*\"` (every environment of the org)"},
        projects: %Schema{
          description: "`[prj_…]` (every environment of those projects) or `\"*\"`"
        },
        match: %Schema{
          type: :object,
          description:
            "name patterns (glob, `*` only) per matcher: flag (key), script (slug), branch (git), insight, dashboard (name); a string or a list"
        }
      },
      additionalProperties: false
    }

  def grants, do: %Schema{type: :array, items: grant(), maxItems: 50}

  def ip_allow,
    do: %Schema{
      type: :array,
      items: %Schema{type: :string},
      maxItems: 100,
      description: "CIDRs (`10.0.0.0/8`, `2001:db8::/32`, a bare address); empty = any address"
    }

  def surfaces,
    do: %Schema{
      type: :array,
      items: %Schema{type: :string, enum: ["rest", "mcp", "git", "sdk", "obs"]},
      minItems: 1,
      description:
        "where the key works: rest (app API), mcp, git, sdk (edge endpoints; secret keys)"
    }

  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @key,
          kind: "sat",
          name: "ci deploys",
          description: "GitHub Actions",
          org_id: @org,
          env_id: nil,
          client_id: nil,
          member_id: nil,
          display_prefix: "ket_sat_4fQ2",
          grants: [%{perm: "scripts:deploy", envs: [@env], match: %{script: "checkout-*"}}],
          scopes: ["all"],
          ip_allow: ["203.0.113.0/24"],
          surfaces: ["rest", "git"],
          binding: nil,
          family_id: nil,
          rotated_from: nil,
          expires_at: nil,
          last_used_at: nil,
          last_used_ip: nil,
          last_deprecated_call_at: nil,
          last_deprecated_op: nil,
          revoked_at: nil,
          created_by: @mem,
          created_at: @ts,
          updated_at: nil,
          exceeds_creator: false
        },
        extra
      )

  @doc false
  def render(k, exceeds \\ false) do
    %{
      id: k.id,
      kind: Atom.to_string(k.kind),
      name: k.name,
      description: k.description,
      org_id: k.org_id,
      env_id: k.env_id,
      client_id: k.client_id,
      member_id: k.member_id,
      display_prefix: k.display_prefix,
      grants: k.grants,
      scopes: k.scopes,
      ip_allow: k.ip_allow,
      surfaces: k.surfaces,
      binding: k.binding,
      family_id: k.family_id,
      rotated_from: k.rotated_from,
      expires_at: k.expires_at,
      last_used_at: k.last_used_at,
      last_used_ip: k.last_used_ip,
      last_deprecated_call_at: k.last_deprecated_call_at,
      last_deprecated_op: k.last_deprecated_op,
      revoked_at: k.revoked_at,
      created_by: k.created_by,
      created_at: k.inserted_at,
      updated_at: k.updated_at,
      exceeds_creator: exceeds
    }
  end

  @doc """
  The key `key_id` of the target org (`not_found` otherwise); a call targeting an environment (`env_id` in the
  input) reaches only that environment's keys.
  """
  def fetch(target, key_id) do
    case Keys.get(target.org_id, key_id) do
      # a share's key is the share's admins' to rotate and revoke (`ket_shares.*`, 21 §8.2)
      %{kind: :shr} -> {:error, Error.new(:not_found, "key not found")}
      %{env_id: env_id} = k when is_nil(target.env_id) or env_id == target.env_id -> {:ok, k}
      _ -> {:error, Error.new(:not_found, "key not found")}
    end
  end

  @doc """
  #146 self-service: the calling member's id when it is an active member of the target org, else nil. Lets members
  without `keys:*` manage their own `pat`s. Only a key-less dashboard session (no `key_id`, org unbound or the target
  org) qualifies: a token never self-serves, so a narrow or org-bound pat cannot mint, rotate or widen pats.
  """
  def self_member(%Actor{kind: :member, id: id, key_id: nil, org_id: bound}, %{org_id: org_id})
      when is_binary(id) and bound in [nil, org_id] do
    if Tenancy.member_roles(id, org_id, nil) != [], do: id
  end

  def self_member(_actor, _target), do: nil

  @doc "Whether `key_id` is a personal access token of the calling member (self-service on one key)."
  def own_pat?(actor, %{key_id: key_id}, target) do
    case self_member(actor, target) do
      nil -> false
      mem -> match?({:ok, %{kind: :pat, member_id: ^mem}}, fetch(target, key_id))
    end
  end

  @doc "The member a key's `created_by` names: the acting member (or the member behind an MCP/agent token)."
  def creator_member(%Actor{kind: :member, id: id}), do: id
  def creator_member(%Actor{kind: kind, on_behalf_of: id}) when kind in [:mcp, :agent], do: id
  def creator_member(_actor), do: nil

  @doc """
  01 §4.5 `exceeds_creator`: a `sat` whose grants its creating member no longer holds (a demotion does not shrink
  the key, an org asset). False when the creator is unknown (a key or the system created it).
  """
  def exceeds_creator?(%{kind: :sat, created_by: mem, grants: [_ | _] = grants, org_id: org})
      when is_binary(mem),
      do: Ceiling.violations(%Actor{kind: :member, id: mem, org_id: org}, org, grants) != []

  def exceeds_creator?(_key), do: false

  @doc false
  def changeset_error(%Ecto.Changeset{} = cs), do: {:error, Error.from_changeset(cs)}
  def changeset_error(:not_live), do: {:error, Error.new(:not_found, "key not found or not live")}
  def changeset_error(other), do: {:error, other}
end

defmodule Ket.Ops.Keys.Key do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Keys.Schemas
  alias OpenApiSpex.Schema

  @nstr %Schema{type: :string, nullable: true}
  @nts %Schema{type: :string, format: :"date-time", nullable: true}

  OpenApiSpex.schema(%{
    title: "ApiKey",
    type: :object,
    description: "an API key's metadata (01 §4.3); the token is never part of it",
    properties: %{
      id: %Schema{type: :string, description: "`key_` id"},
      kind: %Schema{
        type: :string,
        enum: ["pk", "sk", "vk", "pat", "sat", "mcp", "agt", "krm"],
        description:
          "krm: a KRM monitor token or enrollment key, managed with krm_monitors.* (26 §9.2)"
      },
      name: %Schema{type: :string},
      description: @nstr,
      org_id: %Schema{type: :string},
      env_id: @nstr,
      client_id: @nstr,
      member_id: %Schema{
        type: :string,
        nullable: true,
        description: "the member a pat/mcp/agt token acts for"
      },
      display_prefix: %Schema{type: :string, description: "the token's first 12 characters"},
      grants: %Schema{
        type: :array,
        items: Schemas.grant(),
        nullable: true,
        description: "R-19 grants; null = legacy `scopes` (a sat always has grants)"
      },
      scopes: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "legacy scopes; [\"all\"] = unrestricted"
      },
      ip_allow: %Schema{type: :array, items: %Schema{type: :string}},
      surfaces: %Schema{type: :array, items: %Schema{type: :string}},
      binding: %Schema{
        type: :object,
        nullable: true,
        description:
          "a secret key that works only on the ingest path of one resource; null = a general key",
        properties: %{
          kind: %Schema{
            type: :string,
            enum: ["cloudflare_destination", "cloudflare_logpush"],
            description: "the kind of resource"
          },
          id: %Schema{type: :string, description: "the resource's id, a `cfd_` or `cfj_` id"}
        }
      },
      family_id: %Schema{
        type: :string,
        nullable: true,
        description: "first key of the rotation chain"
      },
      rotated_from: @nstr,
      expires_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "null = never"
      },
      last_used_at: @nts,
      last_used_ip: @nstr,
      last_deprecated_call_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description:
          "the newest call of a deprecated Op with this key (08 §3.2; up to a minute late)"
      },
      last_deprecated_op: %Schema{
        type: :string,
        nullable: true,
        description: "the deprecated Op of that call"
      },
      revoked_at: @nts,
      created_by: %Schema{
        type: :string,
        nullable: true,
        description: "`mem_` id of the creating member"
      },
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: @nts,
      exceeds_creator: %Schema{
        type: :boolean,
        description: "a sat whose grants its creating member no longer holds (01 §4.5)"
      },
      token: %Schema{
        type: :string,
        description:
          "the plaintext token: only in the keys.create / keys.rotate result, shown once"
      }
    }
  })
end

defmodule Ket.Ops.Keys.List do
  @moduledoc "Op `keys.list` (07 §3.10, R-19)."
  alias Ket.Keys
  alias Ket.Ops.Keys.{Key, Schemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KeysListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          org_id: Schemas.org_id(),
          env_id: %Schema{type: :string, description: "only this environment's keys (pk, sk, vk)"},
          kind: %Schema{type: :string, enum: ["pk", "sk", "vk", "pat", "sat", "mcp", "agt"]},
          member_id: %Schema{
            type: :string,
            description: "only the tokens acting for this member (`mem_`: pat, mcp, agt)"
          },
          include_revoked: %Schema{type: :boolean, description: "default false"}
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KeysListOutput",
      type: :object,
      properties: %{keys: %Schema{type: :array, items: Key}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "keys.list",
    summary: "List API keys",
    description: """
    The org's API keys and tokens (metadata only, never a token), newest first, `limit` per page (default 50); pass
    `next` as `after`. Filter by `kind`, `member_id` (a member's personal tokens) or `env_id` (that environment's
    keys). Each key shows its R-19 grants, IP allowlist, surfaces, expiry, last use, and `exceeds_creator`: a
    service account token whose grants its creating member no longer holds (01 §4.5). Revoked keys only with
    `include_revoked`.
    Without `keys:read` a member lists only its own personal tokens (`kind: "pat"`, `member_id` = itself).
    """,
    permission: "keys:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/keys"},
    risk: :read,
    toolset: :keys,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org, kind: "sat"},
        output: %{keys: [Schemas.example()], next: nil},
        note: "service account tokens"
      }
    ]

  # a member lists its own personal tokens without keys:read (`kind: "pat"`, `member_id` its own id)
  @impl true
  def self_service?(actor, input, target),
    do:
      input.kind == "pat" and input.member_id != nil and
        Schemas.self_member(actor, target) == input.member_id

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    o = [
      kind: input.kind && String.to_existing_atom(input.kind),
      env_id: t.env_id,
      member_id: input.member_id,
      revoked: input.include_revoked == true,
      limit: input.limit,
      after: input.after
    ]

    with {:ok, {keys, next}} <- Keys.list(t.org_id, o) do
      {:ok,
       %{keys: Enum.map(keys, &Schemas.render(&1, Schemas.exceeds_creator?(&1))), next: next}}
    end
  end
end

defmodule Ket.Ops.Keys.Get do
  @moduledoc "Op `keys.get` (07 §3.10, R-19)."
  alias Ket.Ops.Keys.{Key, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KeysGetInput",
      type: :object,
      properties: %{org_id: Schemas.org_id(), key_id: Schemas.key_id()},
      required: [:org_id, :key_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "keys.get",
    summary: "Get an API key",
    description: """
    One API key's metadata (never its token): kind, grants, IP allowlist, surfaces, expiry, rotation chain, last
    use and `exceeds_creator`.
    """,
    permission: "keys:read",
    scope: :org,
    input: Input,
    output: Key,
    http: {:get, "/api/v1/orgs/:org_id/keys/:key_id"},
    risk: :read,
    toolset: :keys,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org, key_id: Schemas.ids().key},
        output: Schemas.example(),
        note: "a service account token"
      }
    ]

  @impl true
  def self_service?(actor, input, target), do: Schemas.own_pat?(actor, input, target)

  @impl true
  def run(_actor, input, opts) do
    with {:ok, k} <- Schemas.fetch(opts[:target], input.key_id),
         do: {:ok, Schemas.render(k, Schemas.exceeds_creator?(k))}
  end
end

defmodule Ket.Ops.Keys.Create do
  @moduledoc "Op `keys.create` (07 §3.10, R-19): issues a key, capped by the caller's permissions."
  alias Ket.{Error, Keys}
  alias Ket.Keys.Grants
  alias Ket.Ops.Keys.{Ceiling, Key, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KeysCreateInput",
      type: :object,
      properties: %{
        org_id: Schemas.org_id(),
        kind: %Schema{type: :string, enum: ["pk", "sk", "sat", "pat"]},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 2000},
        env_id: %Schema{type: :string, description: "pk / sk only: the key's environment"},
        client_id: %Schema{
          type: :string,
          description: "pk / sk only: bind the key to a client (`cli_`)"
        },
        grants: Schemas.grants(),
        ip_allow: Schemas.ip_allow(),
        surfaces: Schemas.surfaces(),
        expires_at: %Schema{
          type: :string,
          format: :"date-time",
          description:
            "omit for a non-expiring key (not pat: at most 1 year); 90 days is the suggested default"
        }
      },
      required: [:org_id, :kind, :name],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "keys.create",
    summary: "Create an API key",
    description: """
    Issues an API key and returns its token once (`token`). Kinds: `sat` (service account token: an org-owned bot
    whose authority is its `grants` only), `pat` (personal token of the calling member: its roles ∩ grants, expiry
    required, ≤ 1 year), `sk` / `pk` (secret / public key of `env_id`; sk ∩ grants if set). A grant is a
    permission or role × envs or projects × an optional name pattern (`match.flag`, `script`, `branch`,
    `insight`, `dashboard`). The caller must hold every permission it grants on every scope it names (members,
    instance and audit grants need the org owner); a caller restricted by its own key grants must pass grants.
    `ip_allow` (CIDRs) and `surfaces` (rest, mcp, git, sdk, obs) restrict where the key works; omit `expires_at` for a
    non-expiring key. Any org member may create its own `pat` without `keys:write` (and get, update, rotate,
    revoke and read the usage of its own `pat`s).
    """,
    permission: "keys:write",
    scope: :org,
    input: Input,
    output: Key,
    http: {:post, "/api/v1/orgs/:org_id/keys"},
    risk: :write,
    toolset: :keys,
    sensitive: true,
    # the token must never reach a model's context (07 §3.10)
    exposure: [:rest],
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org,
          kind: "sat",
          name: "ci deploys",
          grants: [
            %{perm: "scripts:deploy", envs: [Schemas.ids().env], match: %{script: "checkout-*"}}
          ],
          ip_allow: ["203.0.113.0/24"],
          surfaces: ["rest", "git"]
        },
        output: Schemas.example(%{token: "ket_sat_4fQ2xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"}),
        note: "a non-expiring CI token for staging deploys of checkout scripts"
      }
    ]

  # a member issues its own personal tokens without keys:write; the creator ceiling still caps the grants
  @impl true
  def self_service?(actor, input, target),
    do: input.kind == "pat" and Schemas.self_member(actor, target) != nil

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    kind = String.to_existing_atom(input.kind)

    with :ok <- env_for(kind, t),
         {:ok, member_id} <- member_for(kind, actor),
         {:ok, grants} <- grants(input.grants),
         :ok <- ceiling(actor, t.org_id, kind, grants),
         attrs = attrs(input, t, kind, member_id, grants, actor),
         {:ok, token, key} <- issue(attrs) do
      {:ok, Map.put(Schemas.render(key), :token, token)}
    end
  end

  defp issue(attrs) do
    case Keys.issue(attrs) do
      {:ok, _token, _key} = ok -> ok
      {:error, e} -> Schemas.changeset_error(e)
    end
  end

  defp env_for(kind, %{env_id: nil}) when kind in [:pk, :sk],
    do: {:error, Error.new(:invalid_input, "#{kind} keys need env_id")}

  defp env_for(kind, %{env_id: env}) when kind in [:sat, :pat] and is_binary(env),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "#{kind} tokens are org-wide: scope them with grants, not env_id"
       )}

  defp env_for(_kind, _target), do: :ok

  # a personal token belongs to the member who creates it
  defp member_for(:pat, actor) do
    case Schemas.creator_member(actor) do
      nil -> {:error, Error.new(:forbidden, "only a member can create a personal access token")}
      id -> {:ok, id}
    end
  end

  defp member_for(_kind, _actor), do: {:ok, nil}

  defp grants(nil), do: {:ok, nil}

  defp grants(list) do
    with {:ok, g} <- Grants.validate(list),
         [] <- for({x, i} <- Enum.with_index(g), Ceiling.perms(x) == [], do: i) do
      {:ok, g}
    else
      {:error, m} ->
        {:error, Error.new(:invalid_input, m)}

      bad ->
        {:error,
         Error.new(
           :invalid_input,
           "grants#{inspect(bad)}: no registered permission or built-in role"
         )}
    end
  end

  # a caller limited by its own key grants never mints an unrestricted key
  defp ceiling(%{grants: g}, _org, kind, nil) when is_map(g) and kind in [:sat, :pat, :sk],
    do: {:error, Error.new(:forbidden, "a key with grants can only issue keys with grants")}

  defp ceiling(_actor, _org, _kind, nil), do: :ok

  defp ceiling(actor, org, _kind, grants) do
    case Ceiling.violations(actor, org, grants) do
      [] ->
        :ok

      v ->
        {:error,
         Error.new(:forbidden, "grants exceed the caller's permissions", %{violations: v})}
    end
  end

  defp attrs(input, t, kind, member_id, grants, actor) do
    %{
      kind: kind,
      org_id: t.org_id,
      env_id: t.env_id,
      client_id: input.client_id,
      member_id: member_id,
      name: input.name,
      description: input.description,
      grants: grants,
      ip_allow: input.ip_allow || [],
      surfaces: input.surfaces || ["rest", "mcp", "git", "sdk", "obs"],
      expires_at: input.expires_at,
      created_by: Schemas.creator_member(actor)
    }
  end
end

defmodule Ket.Ops.Keys.Update do
  @moduledoc "Op `keys.update` (07 §3.10, R-19): labels and restrictions; grants only shrink."
  alias Ket.{Error, Keys}
  alias Ket.Keys.Grants
  alias Ket.Ops.Keys.{Ceiling, Key, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KeysUpdateInput",
      type: :object,
      properties: %{
        org_id: Schemas.org_id(),
        key_id: Schemas.key_id(),
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 2000},
        grants: Schemas.grants(),
        ip_allow: Schemas.ip_allow(),
        surfaces: Schemas.surfaces()
      },
      required: [:org_id, :key_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "keys.update",
    summary: "Update an API key",
    description: """
    Changes a live key's name, description, IP allowlist (CIDRs, empty = any), surfaces (rest, mcp, git, sdk, obs) or
    grants. Grants can only shrink: every new grant must lie within one existing grant (its permissions, scope and
    name patterns); to widen a key, issue a new one. Applies on every node within about a second.
    """,
    permission: "keys:write",
    scope: :org,
    input: Input,
    output: Key,
    http: {:patch, "/api/v1/orgs/:org_id/keys/:key_id"},
    risk: :write,
    toolset: :keys,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org, key_id: Schemas.ids().key, ip_allow: ["203.0.113.7"]},
        output:
          Schemas.example(%{ip_allow: ["203.0.113.7"], updated_at: "2026-03-02T10:00:00.000Z"}),
        note: "pin the key to one address"
      }
    ]

  @fields [:name, :description, :grants, :ip_allow, :surfaces]

  @impl true
  def self_service?(actor, input, target), do: Schemas.own_pat?(actor, input, target)

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.take(@fields)

    with {:ok, k} <- Schemas.fetch(opts[:target], input.key_id),
         :ok <- shrinks(attrs[:grants], k),
         {:ok, u} <- update(k, attrs) do
      changes =
        for {f, _} <- attrs,
            Map.get(k, f) != Map.get(u, f),
            into: %{},
            do: {f, [Map.get(k, f), Map.get(u, f)]}

      {:ok, Schemas.render(u, Schemas.exceeds_creator?(u)), changes}
    end
  end

  defp shrinks(nil, _key), do: :ok

  # a legacy sat without grants has no authority: giving it grants would widen it
  defp shrinks(_new, %{kind: :sat, grants: nil}),
    do: {:error, Error.new(:forbidden, "grants can only shrink: issue a new key to widen one")}

  defp shrinks(new, key) do
    with {:ok, n} <- Grants.validate(new),
         true <- Ceiling.subset?(n, key.grants || legacy(key.scopes)) do
      :ok
    else
      {:error, m} ->
        {:error, Error.new(:invalid_input, m)}

      false ->
        {:error, Error.new(:forbidden, "grants can only shrink: issue a new key to widen one")}
    end
  end

  # legacy scopes are grants on every env (01 §4.5); ["all"] (or none) is unrestricted
  defp legacy(scopes) when is_list(scopes) and scopes != ["all"],
    do: for(s <- scopes, is_binary(s), do: %{"perm" => s, "envs" => "*"})

  defp legacy(_scopes), do: nil

  defp update(k, attrs) do
    case Keys.update(k, attrs) do
      {:ok, u} -> {:ok, u}
      {:error, e} -> Schemas.changeset_error(e)
    end
  end
end

defmodule Ket.Ops.Keys.Revoke do
  @moduledoc "Op `keys.revoke` (07 §3.10)."
  alias Ket.{Error, Keys}
  alias Ket.Ops.Keys.{Key, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KeysRevokeInput",
      type: :object,
      properties: %{org_id: Schemas.org_id(), key_id: Schemas.key_id()},
      required: [:org_id, :key_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "keys.revoke",
    summary: "Revoke an API key",
    description: """
    Revokes a key on every node (within about a second); its token never authenticates again. Revoking cannot be
    undone: issue a new key instead.
    """,
    permission: "keys:write",
    scope: :org,
    input: Input,
    output: Key,
    http: {:delete, "/api/v1/orgs/:org_id/keys/:key_id"},
    risk: :irreversible,
    undo: :irreversible,
    toolset: :keys,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org, key_id: Schemas.ids().key},
        output: Schemas.example(%{revoked_at: "2026-03-02T10:00:00.000Z"}),
        note: "the revoked key"
      }
    ]

  @impl true
  def self_service?(actor, input, target), do: Schemas.own_pat?(actor, input, target)

  @impl true
  def run(_actor, input, opts) do
    with {:ok, k} <- Schemas.fetch(opts[:target], input.key_id),
         :ok <- revoke(k) do
      {:ok, k} = Schemas.fetch(opts[:target], k.id)
      {:ok, Schemas.render(k), %{revoked_at: [nil, k.revoked_at]}}
    end
  end

  defp revoke(k) do
    case Keys.revoke(k.id) do
      :ok -> :ok
      {:error, :not_found} -> {:error, Error.new(:conflict, "the key is already revoked")}
    end
  end
end

defmodule Ket.Ops.Keys.Rotate do
  @moduledoc "Op `keys.rotate` (01 §4.3, R-19)."
  alias Ket.{Error, Keys}
  alias Ket.Ops.Keys.{Ceiling, Key, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KeysRotateInput",
      type: :object,
      properties: %{
        org_id: Schemas.org_id(),
        key_id: Schemas.key_id(),
        grace_s: %Schema{
          type: :integer,
          minimum: 0,
          maximum: 2_592_000,
          description:
            "how long the old token keeps working (default 86400 = 1 day, at most 30 days)"
        }
      },
      required: [:org_id, :key_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "keys.rotate",
    summary: "Rotate an API key",
    description: """
    Issues a new token for a pk, sk, sat or pat key with the same grants, restrictions, expiry and rotation family
    (audit identity), and returns it once (`token`). The old token keeps working for `grace_s` seconds (default one
    day), then expires. The caller must be able to issue the key's grants (as for keys.create); a pat is rotated
    only by its member or the org owner.
    """,
    permission: "keys:write",
    scope: :org,
    input: Input,
    output: Key,
    http: {:post, "/api/v1/orgs/:org_id/keys/:key_id/rotate"},
    risk: :write,
    toolset: :keys,
    sensitive: true,
    exposure: [:rest],
    examples: [
      %{
        input: %{org_id: Schemas.ids().org, key_id: Schemas.ids().key, grace_s: 3600},
        output:
          Schemas.example(%{
            id: "key_01h455vb4pex5vsknk084sn02r",
            family_id: Schemas.ids().key,
            rotated_from: Schemas.ids().key,
            token: "ket_sat_9kLmxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
          }),
        note: "the new key; the old one works one more hour"
      }
    ]

  @impl true
  def self_service?(actor, input, target), do: Schemas.own_pat?(actor, input, target)

  @impl true
  def run(actor, input, opts) do
    with {:ok, k} <- Schemas.fetch(opts[:target], input.key_id),
         :ok <- rotatable(k),
         :ok <- may_rotate(actor, k),
         {:ok, token, new} <- rotate(k, input.grace_s || 86_400, actor) do
      {:ok, Map.put(Schemas.render(new), :token, token),
       %{rotated_from: [nil, k.id], id: [nil, new.id]}}
    end
  end

  defp rotatable(%{binding: %{"kind" => kind, "id" => id}}) do
    ops = if kind == "cloudflare_logpush", do: kind, else: "cloudflare_destinations"

    {:error,
     Error.new(
       :invalid_input,
       "this key belongs to #{kind} #{id}: rotate it there (#{ops}.rotate_key), so its destination follows the new key",
       %{binding: %{kind: kind, id: id}}
     )}
  end

  defp rotatable(%{kind: kind}) when kind in [:pk, :sk, :sat, :pat], do: :ok

  defp rotatable(%{kind: kind}),
    do: {:error, Error.new(:invalid_input, "#{kind} tokens are not rotated")}

  # the new token carries the key's authority: only a caller who could issue that key gets it (keys.create's ceiling)
  defp may_rotate(actor, %{kind: :pat} = k) do
    if Schemas.creator_member(actor) == k.member_id or Ceiling.owner?(actor, k.org_id),
      do: :ok,
      else: forbidden("only its member or the org owner rotates a personal access token")
  end

  defp may_rotate(%{grants: g}, %{grants: nil, kind: kind})
       when is_map(g) and kind in [:sat, :sk],
       do: forbidden("a key with grants can only rotate keys with grants")

  defp may_rotate(_actor, %{grants: nil}), do: :ok

  defp may_rotate(actor, k) do
    case Ceiling.violations(actor, k.org_id, k.grants) do
      [] ->
        :ok

      v ->
        {:error,
         Error.new(:forbidden, "the key's grants exceed the caller's permissions", %{
           violations: v
         })}
    end
  end

  defp forbidden(m), do: {:error, Error.new(:forbidden, m)}

  defp rotate(k, grace, actor) do
    case Keys.rotate(k, grace, Schemas.creator_member(actor) || k.created_by) do
      {:ok, _token, _new} = ok -> ok
      {:error, e} -> Schemas.changeset_error(e)
    end
  end
end

defmodule Ket.Ops.Keys.Check do
  @moduledoc "Op `keys.check` (07 §3.10): would this key be allowed an Op on a scope."
  alias Ket.{Authz, Error, Keys, Ops}
  alias Ket.Keys.Grants
  alias Ket.Ops.Keys.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KeysCheckInput",
      type: :object,
      properties: %{
        org_id: Schemas.org_id(),
        key_id: Schemas.key_id(),
        op: %Schema{type: :string, description: "an Op name, e.g. `flags.update`"},
        project_id: %Schema{type: :string, description: "the project the call would target"},
        target_env_id: %Schema{
          type: :string,
          description: "the environment the call would target"
        },
        name: %Schema{
          type: :string,
          description: "the name a grant `match` checks (flag key, script slug, branch, ...)"
        },
        surface: %Schema{type: :string, enum: ["rest", "mcp", "git", "sdk", "obs"]},
        ip: %Schema{
          type: :string,
          description: "the caller address to check against the IP allowlist"
        }
      },
      required: [:org_id, :key_id, :op],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KeysCheckOutput",
      type: :object,
      properties: %{
        allowed: %Schema{type: :boolean},
        permission: %Schema{type: :string, description: "the Op's permission"},
        reason: %Schema{type: :string, nullable: true, description: "why not, when denied"}
      },
      required: [:allowed, :permission]
    })
  end

  use Ket.Op,
    name: "keys.check",
    summary: "Check what an API key may do",
    description: """
    Answers whether key `key_id` would be allowed Op `op` on `target_env_id` (or `project_id`, or the org), for
    `name` when the Op matches names (flag key, script slug, branch, insight name), from `surface` and `ip` when
    given. Evaluates the key's grants, kind and, for a pat, its member's current roles, like a real call; nothing
    runs.
    """,
    permission: "keys:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/keys/:key_id/check"},
    risk: :read,
    toolset: :keys,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org,
          key_id: Schemas.ids().key,
          op: "flags.update",
          target_env_id: Schemas.ids().env,
          name: "checkout-v2"
        },
        output: %{
          allowed: false,
          permission: "flags:write",
          reason: "the key's grants or kind do not cover flags:write here"
        },
        note: "a deploy-only key cannot change flags"
      }
    ]

  @impl true
  def self_service?(actor, input, target), do: Schemas.own_pat?(actor, input, target)

  @impl true
  def run(_actor, input, opts) do
    with {:ok, k} <- Schemas.fetch(opts[:target], input.key_id),
         {:ok, op} <- op(input.op) do
      {:ok, answer(k, op, input, opts[:target].org_id)}
    end
  end

  defp op(name) do
    case Ops.fetch(name) do
      {:ok, op} -> {:ok, op}
      :error -> {:error, Error.new(:invalid_input, "unknown op #{inspect(name)}")}
    end
  end

  defp answer(k, op, input, org_id) do
    res =
      %{org_id: org_id, project_id: input.project_id, env_id: input.target_env_id}
      |> Map.reject(fn {_, v} -> is_nil(v) end)
      |> keyed(op.resource_key, input.name)

    reason =
      case Keys.actor(k) do
        :error -> "the key is revoked or its scope is gone"
        {:ok, actor, expires, limits} -> deny_reason(actor, expires, limits, op, res, input)
      end

    %{allowed: is_nil(reason), permission: op.permission, reason: reason}
  end

  defp deny_reason(actor, expires, limits, op, res, input) do
    cond do
      expires && expires <= System.os_time(:microsecond) ->
        "the key has expired"

      match?({{:bound, _}, _}, limits) ->
        "the key is bound to one ingest path and calls no Op"

      not surface_ok?(limits, input.surface) ->
        "the key's surfaces do not include #{input.surface}"

      not ip_ok?(limits, input.ip) ->
        "#{input.ip} is outside the key's IP allowlist"

      not Authz.can?(actor, op.permission, res) ->
        "the key's grants or kind do not cover #{op.permission} here"

      true ->
        nil
    end
  end

  defp surface_ok?({surfaces, _}, s) when is_binary(s), do: s in surfaces
  defp surface_ok?(_limits, _s), do: true

  defp ip_ok?({_, cidrs}, ip) when is_binary(ip), do: Grants.ip_allowed?(cidrs, ip)
  defp ip_ok?(_limits, _ip), do: true

  defp keyed(res, nil, _name), do: res
  defp keyed(res, {m, :list}, name), do: Map.put(res, :key, {"#{m}", name || :any})
  defp keyed(res, {m, _}, name), do: Map.put(res, :key, {"#{m}", name})
end

defmodule Ket.Ops.Keys.Usage do
  @moduledoc "Op `keys.usage` (07 §3.10, #146): a key's calls by Op, surface and IP."
  alias Ket.{Error, Keys}
  alias Ket.Ops.Keys.Schemas
  alias Ket.Ops.Page
  alias Ket.Repo.Page, as: Pages
  alias OpenApiSpex.Schema

  @max_days 90
  @default_days 7

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KeysUsageInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          org_id: Schemas.org_id(),
          key_id: Schemas.key_id(),
          since: %Schema{
            type: :string,
            format: :"date-time",
            description: "start of the window (default 7 days ago, at most 90 days ago)"
          },
          op: %Schema{type: :string, description: "only this Op (or `git` / `sdk`)"},
          surface: %Schema{type: :string, enum: ["rest", "mcp", "git", "sdk", "obs"]},
          ip: %Schema{type: :string, description: "only calls from this peer address"},
          family: %Schema{
            type: :boolean,
            description: "include the other keys of its rotation family (default true)"
          }
        }),
      required: [:org_id, :key_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    @count %{calls: %Schema{type: :integer}, errors: %Schema{type: :integer}}
    @nstr %Schema{type: :string, nullable: true}

    OpenApiSpex.schema(%{
      title: "KeysUsageOutput",
      type: :object,
      properties: %{
        since: %Schema{type: :string, format: :"date-time"},
        summary: %Schema{
          type: :object,
          description: "the whole window (every page)",
          properties: %{
            total: %Schema{type: :object, properties: @count},
            series: %Schema{
              type: :array,
              description: "calls per hour, oldest first (hours without calls left out)",
              items: %Schema{
                type: :object,
                properties: Map.put(@count, :hour, %Schema{type: :string, format: :"date-time"})
              }
            },
            ops: %Schema{
              type: :array,
              description: "calls per Op, most first",
              items: %Schema{
                type: :object,
                properties: Map.put(@count, :op, %Schema{type: :string})
              }
            }
          }
        },
        rows: %Schema{
          type: :array,
          description: "calls per Op x surface x IP, most first (the paged list)",
          items: %Schema{
            type: :object,
            properties:
              Map.merge(@count, %{
                op: %Schema{type: :string, description: "an Op name, or `git` / `sdk`"},
                surface: @nstr,
                ip: %Schema{
                  type: :string,
                  nullable: true,
                  description: "null when unknown (public keys keep no IPs)"
                },
                last_at: %Schema{type: :string, format: :"date-time"}
              })
          }
        },
        truncated: %Schema{
          type: :boolean,
          description: "the window holds more hourly rows than one call reads: narrow it"
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "keys.usage",
    summary: "Show an API key's usage",
    description: """
    How key `key_id` (with its rotation family unless `family` is false) was used since `since` (default 7 days,
    at most 90): `summary` (totals, calls per hour, calls per Op) and `rows` per Op, surface (rest, mcp,
    git, sdk) and peer IP with errors and last use, most calls first, `limit` per page; pass `next` as `after`.
    Every Op call over the key counts, allowed or not; git and edge (sdk) requests count as `git` / `sdk`. Public
    keys keep no IPs. Counts reach the database within about a minute.
    """,
    permission: "keys:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/keys/:key_id/usage"},
    risk: :read,
    toolset: :keys,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org, key_id: Schemas.ids().key, limit: 1},
        output: %{
          since: "2026-02-22T10:00:00.000Z",
          summary: %{
            total: %{calls: 42, errors: 1},
            series: [%{hour: "2026-03-01T09:00:00.000Z", calls: 42, errors: 1}],
            ops: [
              %{op: "scripts.deploy", calls: 40, errors: 1},
              %{op: "git", calls: 2, errors: 0}
            ]
          },
          rows: [
            %{
              op: "scripts.deploy",
              surface: "rest",
              ip: "203.0.113.7",
              calls: 40,
              errors: 1,
              last_at: "2026-03-01T09:59:00.000Z"
            }
          ],
          truncated: false,
          next: "WzQwLCJnaXQiXQ"
        },
        note: "a CI token deploying scripts and pushing over git"
      }
    ]

  @impl true
  def self_service?(actor, input, target), do: Schemas.own_pat?(actor, input, target)

  @impl true
  def run(_actor, input, opts) do
    with {:ok, k} <- Schemas.fetch(opts[:target], input.key_id),
         {:ok, since} <- since(input.since) do
      ids = if input.family == false, do: [k.id], else: Keys.family_ids(k)

      {rows, truncated} =
        Keys.usage(ids, since: since, op: input.op, surface: input.surface, ip: input.ip)

      with {:ok, {page, next}} <- Pages.list(group(rows), &sort_key/1, input.limit, input.after) do
        {:ok,
         %{
           since: since,
           summary: %{
             total: sum(rows),
             series: by(rows, :hour) |> Enum.sort_by(& &1.hour, DateTime),
             ops: by(rows, :op) |> Enum.sort_by(&{-&1.calls, &1.op})
           },
           rows: page,
           truncated: truncated,
           next: next
         }}
      end
    end
  end

  defp sort_key(r), do: [-r.calls, r.op, r.surface || "", r.ip || ""]

  defp since(nil), do: {:ok, DateTime.add(DateTime.utc_now(), -@default_days * 86_400, :second)}

  defp since(%DateTime{} = d) do
    floor = DateTime.add(DateTime.utc_now(), -@max_days * 86_400, :second)
    {:ok, Enum.max([d, floor], DateTime)}
  end

  defp since(_), do: {:error, Error.new(:invalid_input, "since must be a date-time")}

  defp by(rows, field) do
    rows
    |> Enum.group_by(&Map.fetch!(&1, field))
    |> Enum.map(fn {v, rs} -> Map.put(sum(rs), field, v) end)
  end

  defp group(rows) do
    rows
    |> Enum.group_by(&{&1.op, &1.surface, &1.ip})
    |> Enum.map(fn {{op, surface, ip}, rs} ->
      rs
      |> sum()
      |> Map.merge(%{
        op: op,
        surface: blank(surface),
        ip: blank(ip),
        last_at: rs |> Enum.map(& &1.last_at) |> Enum.max(DateTime)
      })
    end)
  end

  defp sum(rows) do
    %{
      calls: rows |> Enum.map(& &1.calls) |> Enum.sum(),
      errors: rows |> Enum.map(& &1.errors) |> Enum.sum()
    }
  end

  defp blank(""), do: nil
  defp blank(v), do: v
end

defmodule Ket.Ops.Keys.Audit do
  @moduledoc "Op `keys.audit` (#146): the audit trail of an API key."
  alias Ket.Ops.Keys.Schemas
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KeysAuditInput",
      type: :object,
      properties: Map.merge(Page.input(), %{org_id: Schemas.org_id(), key_id: Schemas.key_id()}),
      required: [:org_id, :key_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    @nstr %Schema{type: :string, nullable: true}

    OpenApiSpex.schema(%{
      title: "KeysAuditOutput",
      type: :object,
      properties: %{
        entries: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string},
              op: %Schema{
                type: :string,
                description: "Op name (`read:<name>` for an audited read)"
              },
              actor_kind: %Schema{type: :string},
              actor_id: %Schema{type: :string},
              on_behalf_of: @nstr,
              key_id: %Schema{
                type: :string,
                nullable: true,
                description: "the key that authenticated"
              },
              via: %Schema{
                type: :string,
                nullable: true,
                description: "surface: rest, mcp, git, sdk, obs"
              },
              resource_type: %Schema{type: :string},
              resource_id: @nstr,
              project_id: @nstr,
              env_id: @nstr,
              changes: %Schema{type: :object, description: "field: [old, new], secrets redacted"},
              request_id: @nstr,
              ip: @nstr,
              user_agent: @nstr,
              at: %Schema{type: :string, format: :"date-time"}
            }
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "keys.audit",
    summary: "Show an API key's audit trail",
    description: """
    The audit entries of key `key_id` and its rotation family, newest first, `limit` per page (pass `next` as
    `after`): every audited Op the key called (with surface, IP and request id) and every change made to the key
    itself (create, update, rotate, revoke).
    """,
    permission: "keys:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/keys/:key_id/audit"},
    risk: :read,
    toolset: :keys,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org, key_id: Schemas.ids().key},
        output: %{
          entries: [
            %{
              id: "aud_01h455vb4pex5vsknk084sn02q",
              op: "scripts.deploy",
              actor_kind: "service_account",
              actor_id: Schemas.ids().key,
              on_behalf_of: nil,
              key_id: Schemas.ids().key,
              via: "rest",
              resource_type: "scripts",
              resource_id: "scr_01h455vb4pex5vsknk084sn02q",
              project_id: "prj_01h455vb4pex5vsknk084sn02q",
              env_id: Schemas.ids().env,
              changes: %{},
              request_id: "req_1",
              ip: "203.0.113.7",
              user_agent: "curl/8.9",
              at: "2026-03-01T10:00:00.000Z"
            }
          ],
          next: nil
        },
        note: "a deploy made with the key"
      }
    ]

  @fields [:id, :op, :actor_kind, :actor_id, :on_behalf_of, :key_id, :via, :resource_type] ++
            [:resource_id, :project_id, :env_id, :changes, :request_id, :ip, :user_agent]

  @impl true
  def self_service?(actor, input, target), do: Schemas.own_pat?(actor, input, target)

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, k} <- Schemas.fetch(t, input.key_id),
         {:ok, {entries, next}} <-
           Ket.Audit.by_keys(t.org_id, Ket.Keys.family_ids(k), input.limit, input.after) do
      {:ok, %{entries: Enum.map(entries, &entry/1), next: next}}
    end
  end

  defp entry(e), do: e |> Map.take(@fields) |> Map.put(:at, e.inserted_at)
end
