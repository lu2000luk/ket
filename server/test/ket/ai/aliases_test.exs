defmodule Ket.AI.AliasesTest do
  # Model aliases (04 §6.2): reserved aliases, definition validation, env mappings checked against providers and
  # the catalog (kind, adapter formats, requires), resolution order and the ai_aliases.* Ops. Shares the AI
  # snapshot and the catalog cache: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.AI.{Aliases, Catalog, Providers, Snapshot}
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  setup do
    Catalog.invalidate()
    on_exit(&Catalog.invalidate/0)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    env = fn slug, kind ->
      {:ok, e} =
        Tenancy.create_environment(%{project_id: prj.id, slug: slug, name: slug, kind: kind})

      e
    end

    prod = env.("prod", :production)
    stg = env.("stg", :staging)
    target = %{org_id: org.id, project_id: prj.id}

    providers =
      for {slug, type, base, opts} <- [
            {"or", :openrouter, "https://openrouter.example/api/v1", %{}},
            {"ant", :anthropic, "https://anthropic.example", %{}},
            {"oai", :openai, "https://llm.example/v1", %{}},
            {"stgonly", :openai, "https://stg.example/v1", %{env_id: stg.id}}
          ],
          into: %{} do
        {:ok, %{row: row}} =
          Providers.create(
            Map.merge(target, opts),
            %{slug: slug, api_type: type, base_url: base, api_key: "k-#{slug}"},
            "t"
          )

        {slug, row.id}
      end

    mem = Repo.insert!(%Member{email: "d#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "member"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: mem.id, role: "developer"})
    dev = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}

    %{org: org, prj: prj, prod: prod, stg: stg, providers: providers, dev: dev}
  end

  defp t(c, slug, model, extra \\ %{}),
    do: Map.merge(%{"provider_id" => c.providers[slug], "upstream_model" => model}, extra)

  defp resolve(c, model, env \\ nil),
    do: Snapshot.resolve(Snapshot.get((env || c.prod).id), model, :sk)

  test "reserved aliases are listed before they exist and cannot be taken, renamed or deleted",
       c do
    {:ok, {page, nil, _}} = Aliases.list(c.prj.id, limit: 50)

    assert [
             %{alias: %{slug: "default", id: nil, kind: :chat}},
             %{alias: %{slug: "ket.agent.fast", kind: :chat}},
             %{alias: %{slug: "ket.agent.small", kind: :chat}},
             %{alias: %{slug: "ket.agent.smart", kind: :chat}},
             %{alias: %{slug: "ket.decider", kind: :decision}},
             %{alias: %{slug: "ket.judge", kind: :chat}}
           ] = page

    for slug <- ["ket.judge", "ket.auto", "ket.decider"] do
      assert {:error, %{code: :invalid_input, details: %{reason: "reserved_alias"}}} =
               Aliases.create(c.prj.id, %{slug: slug})
    end

    assert {:error, %{details: %{reason: "reserved_alias"}}} = Aliases.delete(c.prj.id, "default")

    assert {:error, %{details: %{reason: "reserved_alias"}}} =
             Aliases.update(c.prj.id, "ket.decider", %{slug: "decider"})

    assert {:error, %{details: %{reason: "reserved_alias"}}} =
             Aliases.update(c.prj.id, "default", %{kind: "embedding"})

    assert {:error, %{details: %{reason: "reserved_alias"}}} =
             Aliases.update(c.prj.id, "ket.decider", %{kind: "chat"})

    assert {:error, %{code: :not_found}} = Aliases.update(c.prj.id, "mdl_x", %{description: "d"})

    # describing a reserved alias stores it
    assert {:ok, %{alias: %{id: "mdl_" <> _, slug: "default"}}, _} =
             Aliases.update(c.prj.id, "default", %{usage_description: "general purpose"})

    assert {:error, %{code: :invalid_input}} = Aliases.create(c.prj.id, %{slug: "has/slash"})

    assert {:error, %{code: :invalid_input}} =
             Aliases.create(c.prj.id, %{slug: "x", usage_description: String.duplicate("a", 501)})

    assert {:error, %{code: :invalid_input}} =
             Aliases.create(c.prj.id, %{slug: "x", requires: ["telepathy"]})

    assert {:error, %{code: :invalid_input}} =
             Aliases.create(c.prj.id, %{slug: "x", default_params: %{model: "y"}})

    assert {:ok, _} = Aliases.create(c.prj.id, %{slug: "Smart"})
    assert {:ok, _} = Aliases.create(c.prj.id, %{slug: "smart"})
    assert {:error, %Ecto.Changeset{}} = Aliases.create(c.prj.id, %{slug: "smart"})
  end

  test "targets are checked against the env's providers and the catalog", c do
    {:ok, _} = Aliases.create(c.prj.id, %{slug: "smart", requires: ["tools", "json_schema"]})

    assert {:ok, {%{targets: [stored]}, nil, []}} =
             Aliases.set_targets(c.prod.id, "smart", %{
               targets: [t(c, "or", "anthropic/claude-sonnet-4.5")]
             })

    assert stored == %{
             "provider_id" => c.providers["or"],
             "upstream_model" => "anthropic/claude-sonnet-4.5",
             "weight" => 100,
             "priority" => 0,
             "params_override" => %{},
             "max_rpm" => nil,
             "forward_provider_prefs" => false
           }

    # a model the catalog does not know passes with a warning
    assert {:ok, {_, %{}, [warning]}} =
             Aliases.set_targets(c.prod.id, "smart", %{targets: [t(c, "oai", "llama-70b")]})

    assert warning =~ "not in the catalog"

    bad = fn targets -> Aliases.set_targets(c.prod.id, "smart", %{targets: targets}) end

    # stg-only provider, missing capability, wrong kind, bad fields
    assert {:error, %{message: "targets[0]: no provider" <> _}} = bad.([t(c, "stgonly", "m")])
    assert {:error, %{message: m}} = bad.([t(c, "ant", "claude-sonnet-4-5")])
    assert m =~ "tools" or m =~ "capabilit"

    assert {:error, %{message: m}} =
             bad.([t(c, "or", "anthropic/claude-sonnet-4.5", %{"weight" => 1001})])

    assert m =~ "weight"

    assert {:error, %{message: m}} =
             bad.([t(c, "or", "anthropic/claude-sonnet-4.5", %{"x" => 1})])

    assert m =~ "unknown fields"

    {:ok, _} = Aliases.create(c.prj.id, %{slug: "emb", kind: "embedding"})

    assert {:error, %{message: m}} =
             Aliases.set_targets(c.prod.id, "emb", %{targets: [t(c, "or", "openai/gpt-4o-mini")]})

    assert m =~ "chat"

    # a decision alias takes a chat model with json_schema, not one without
    {:ok, _} = Aliases.create(c.prj.id, %{slug: "pick", kind: "decision"})

    assert {:ok, _} =
             Aliases.set_targets(c.prod.id, "pick", %{targets: [t(c, "or", "openai/gpt-4o-mini")]})

    assert {:error, %{message: m}} =
             Aliases.set_targets(c.prod.id, "pick", %{targets: [t(c, "ant", "claude-haiku-4-5")]})

    assert m =~ "json_schema"

    # a disabled provider cannot be picked
    {:ok, _, _} =
      Providers.update(
        %{org_id: c.org.id, project_id: c.prj.id},
        c.providers["oai"],
        %{disabled: true},
        "t"
      )

    assert {:error, %{message: m}} = bad.([t(c, "oai", "llama-70b")])
    assert m =~ "disabled"

    # mapping settings
    assert {:error, %{code: :invalid_input}} =
             Aliases.set_targets(c.prod.id, "smart", %{
               targets: [t(c, "or", "anthropic/claude-sonnet-4.5")],
               strategy: "random"
             })

    assert {:error, %{code: :invalid_input}} =
             Aliases.set_targets(c.prod.id, "smart", %{
               targets: [t(c, "or", "anthropic/claude-sonnet-4.5")],
               retry: %{max_attempts: 0}
             })

    assert {:ok, {m, _, _}} =
             Aliases.set_targets(c.prod.id, "smart", %{
               targets: [t(c, "or", "anthropic/claude-sonnet-4.5")],
               strategy: "lowest_cost",
               retry: %{max_attempts: 2, ttfb_timeout_ms: 30_000},
               on_client_abort: "drain",
               sticky: false
             })

    assert {m.strategy, m.retry, m.on_client_abort, m.sticky} ==
             {:lowest_cost, %{"max_attempts" => 2, "ttfb_timeout_ms" => 30_000}, :drain, false}

    # omitted settings are kept
    assert {:ok, {%{strategy: :lowest_cost, sticky: false}, _, _}} =
             Aliases.set_targets(c.prod.id, "smart", %{
               targets: [t(c, "or", "anthropic/claude-sonnet-4.5")]
             })

    # a kind change must keep every mapping valid
    assert {:error, %{message: m}} = Aliases.update(c.prj.id, "smart", %{kind: "embedding"})
    assert m =~ c.prod.id
  end

  test "resolution: aliases in priority then weight order, unusable targets skipped, default and decider",
       c do
    assert {:error, %{code: :unknown_model, message: "no model given" <> _}} = resolve(c, nil)
    assert {:error, %{code: :unknown_model}} = resolve(c, "smart")
    assert {:error, %{code: :unsupported_feature}} = resolve(c, "ket.auto")

    {:ok, _} = Aliases.create(c.prj.id, %{slug: "smart", default_params: %{"max_tokens" => 10}})

    assert {:error, %{code: :unknown_model, message: m}} = resolve(c, "smart")
    assert m =~ "ai_aliases.set_targets"

    {:ok, _} =
      Aliases.set_targets(c.prod.id, "smart", %{
        targets: [
          t(c, "oai", "fallback", %{"priority" => 1}),
          t(c, "or", "light", %{"weight" => 10}),
          t(c, "or", "openai/gpt-4o-mini", %{
            "weight" => 500,
            "params_override" => %{"temperature" => 0}
          }),
          t(c, "ant", "claude-haiku-4-5")
        ],
        on_client_abort: "drain"
      })

    assert {:ok, ts} = resolve(c, "smart")

    assert Enum.map(ts, & &1.upstream_model) == [
             "openai/gpt-4o-mini",
             "claude-haiku-4-5",
             "light",
             "fallback"
           ]

    assert %{
             alias: "smart",
             route_reason: :alias,
             kind: :chat,
             on_client_abort: :drain,
             default_params: %{"max_tokens" => 10},
             params_override: %{"temperature" => 0},
             mapping: %{strategy: :priority_weighted}
           } = hd(ts)

    # aliases are case-sensitive and per environment
    assert {:error, _} = resolve(c, "Smart")
    assert {:error, %{code: :unknown_model}} = resolve(c, "smart", c.stg)

    # disabled providers' targets are skipped; none left → no_healthy_target
    for slug <- ["or", "ant"],
        do:
          {:ok, _, _} =
            Providers.update(
              %{org_id: c.org.id, project_id: c.prj.id},
              c.providers[slug],
              %{disabled: true},
              "t"
            )

    assert {:ok, [%{upstream_model: "fallback"}]} = resolve(c, "smart")

    {:ok, _, _} =
      Providers.update(
        %{org_id: c.org.id, project_id: c.prj.id},
        c.providers["oai"],
        %{disabled: true},
        "t"
      )

    assert {:error, %{code: :no_healthy_target}} = resolve(c, "smart")

    for slug <- ["or", "ant", "oai"],
        do:
          {:ok, _, _} =
            Providers.update(
              %{org_id: c.org.id, project_id: c.prj.id},
              c.providers[slug],
              %{disabled: false},
              "t"
            )

    # the empty model is alias default
    {:ok, _} =
      Aliases.set_targets(c.prod.id, "default", %{targets: [t(c, "ant", "claude-sonnet-4-5")]})

    assert {:ok, [%{alias: "default", upstream_model: "claude-sonnet-4-5"}]} = resolve(c, "")

    # unmapped ket.decider: a decision-kind model of the catalog first (OpenRouter's Jev, 04 §7.5 step 6)
    assert {:ok, [%{alias: "ket.decider", kind: :decision, upstream_model: "typesafe/jev-1.14"}]} =
             resolve(c, "ket.decider")

    # deleting drops the mapping; the name is free again and falls through to direct names
    {:ok, _} = Aliases.delete(c.prj.id, "smart")
    assert {:error, %{code: :unknown_model}} = resolve(c, "smart")
    assert {:ok, _} = Aliases.create(c.prj.id, %{slug: "smart"})
    assert {:error, %{code: :unknown_model}} = resolve(c, "smart")
  end

  test "ai_aliases.* Ops", c do
    run = fn op, params -> Ops.run(op, c.dev, params) end

    assert {:ok, %{slug: "smart", kind: :chat, reserved: false, mappings: []}} =
             run.("ai_aliases.create", %{
               "project_id" => c.prj.id,
               "slug" => "smart",
               "usage_description" => "Strong reasoning",
               "requires" => ["tools"],
               "tags" => ["smart"]
             })

    assert {:ok, %{mapping: %{env_id: env_id, targets: [_]}, warnings: []}} =
             run.("ai_aliases.set_targets", %{
               "env_id" => c.prod.id,
               "alias" => "smart",
               "targets" => [t(c, "or", "anthropic/claude-sonnet-4.5", %{"priority" => 0})],
               "on_client_abort_when" => "ctx.client == \"server\""
             })

    assert env_id == c.prod.id

    assert {:ok,
            %{
              aliases: [
                %{slug: "default"},
                %{slug: "ket.agent.fast"},
                %{slug: "ket.agent.small"},
                %{slug: "ket.agent.smart"},
                %{slug: "ket.decider"},
                %{slug: "ket.judge"},
                %{slug: "smart", mappings: [m]}
              ],
              next: nil
            }} =
             run.("ai_aliases.list", %{"project_id" => c.prj.id})

    assert m.on_client_abort == :cancel and m.on_client_abort_when == "ctx.client == \"server\""

    assert {:ok, %{model: "smart", targets: [%{provider_slug: "or", route_reason: :alias}]}} =
             run.("ai_aliases.resolve", %{"env_id" => c.prod.id, "model" => "smart"})

    assert {:ok, %{tags: ["cheap"]}} =
             run.("ai_aliases.update", %{
               "project_id" => c.prj.id,
               "alias" => "smart",
               "tags" => ["cheap"]
             })

    {:ok, %{id: id}} = run.("ai_aliases.get", %{"project_id" => c.prj.id, "alias" => "smart"})

    assert {:ok, %{slug: "smart"}} =
             run.("ai_aliases.get", %{"project_id" => c.prj.id, "alias" => id})

    assert {:ok, %{mapping: nil}} =
             run.("ai_aliases.set_targets", %{
               "env_id" => c.prod.id,
               "alias" => "smart",
               "targets" => []
             })

    assert {:ok, %{slug: "smart"}} =
             run.("ai_aliases.delete", %{"project_id" => c.prj.id, "alias" => id})

    assert {:error, %{code: :not_found}} =
             run.("ai_aliases.get", %{"project_id" => c.prj.id, "alias" => "smart"})
  end
end
