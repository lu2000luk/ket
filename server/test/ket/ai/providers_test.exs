defmodule Ket.AI.ProvidersTest do
  # The AI provider registry (04 §4.1, §11, R-8): ai_providers.* / ai_direct_models.* Ops, keys as secrets,
  # org/project precedence, disables, `<slug>/<model>` resolution and the test call against a local fake upstream.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Secrets, Tenancy}
  alias Ket.AI.{Catalog, Media, Provider, Providers, Redacted, Snapshot}
  alias Ket.Audit.Entry
  alias Ket.Ops.AI.Schemas
  alias Ket.Scripts.Store
  alias Ket.Secrets.Value
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  defmodule Upstream do
    @moduledoc false
    import Plug.Conn

    def init(o), do: o

    def call(conn, _) do
      send(
        :persistent_term.get({__MODULE__, :pid}),
        {:upstream, conn.method, conn.request_path, conn.req_headers}
      )

      status =
        if Enum.any?(conn.req_headers, fn {_, v} -> v =~ "wrong" end), do: 401, else: 200

      send_resp(conn, status, ~s({"data":[]}))
    end
  end

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
    {:ok, other} = Tenancy.create_project(%{org_id: org.id, slug: "other", name: "Other"})

    env = fn project, slug, kind ->
      {:ok, e} =
        Tenancy.create_environment(%{project_id: project.id, slug: slug, name: slug, kind: kind})

      e
    end

    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"])

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    :persistent_term.put({Upstream, :pid}, self())
    srv = start_supervised!({Bandit, plug: Upstream, port: 0, ip: :loopback, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(srv)

    c = %{
      org: org,
      p: p,
      prod: env.(p, "prod", :production),
      stg: env.(p, "stg", :staging),
      other_prod: env.(other, "prod", :production),
      upstream: "http://127.0.0.1:#{port}"
    }

    Map.merge(c, %{
      owner: org_member(c, "admin"),
      padmin: member(c, "project_admin"),
      dev: member(c, "developer")
    })
  end

  defp org_member(c, role) do
    mem = Repo.insert!(%Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: c.org.id, member_id: mem.id, role: role})
    %Actor{kind: :member, id: mem.id, org_id: c.org.id, request_id: "req-1"}
  end

  defp member(c, role) do
    mem = Repo.insert!(%Member{email: "#{role}#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: c.org.id, member_id: mem.id, role: "member"})
    Repo.insert!(%ProjectGrant{project_id: c.p.id, member_id: mem.id, role: role})
    %Actor{kind: :member, id: mem.id, org_id: c.org.id, request_id: "req-1"}
  end

  defp run(op, actor, params), do: Ops.run(op, actor, params)

  defp org_provider(c, extra \\ %{}) do
    run(
      "ai_providers.create",
      c.owner,
      Map.merge(
        %{
          "org_id" => c.org.id,
          "slug" => "router",
          "base_url" => c.upstream <> "/v1",
          "api_type" => "openai",
          "api_key" => "sk-org-s3cret"
        },
        extra
      )
    )
  end

  defp project_provider(c, actor, extra) do
    run(
      "ai_providers.create",
      actor,
      Map.merge(
        %{
          "org_id" => c.org.id,
          "project_id" => c.p.id,
          "slug" => "router",
          "base_url" => c.upstream <> "/p",
          "api_type" => "openai"
        },
        extra
      )
    )
  end

  defp allow(c, env, provider_id, model) do
    run("ai_direct_models.set", c.owner, %{
      "env_id" => env.id,
      "provider_id" => provider_id,
      "upstream_model" => model,
      "enabled" => true
    })
  end

  test "an org provider: org-scope admin only, key as an org secret, never returned or logged",
       c do
    assert {:error, %{code: :forbidden}} = org_provider(%{c | owner: c.padmin})

    assert {:ok, prv} = org_provider(c)
    assert prv.owner == :org and prv.project_id == nil and prv.has_key
    assert [%{env_id: nil, version: 1, fingerprint: fp}] = prv.key.values
    assert prv.key.secret_name == "ai_provider_router_key"
    refute inspect(prv) =~ "s3cret"

    # ciphertext at rest, nothing in the audit row
    refute Enum.any?(Repo.all(Value), &(&1.ciphertext =~ "s3cret"))
    assert [a] = Repo.all(Entry)
    assert a.op == "ai_providers.create" and a.org_id == c.org.id and a.project_id == nil
    refute inspect(a) =~ "s3cret"

    # an org secret is not a project secret
    assert {:error, %{code: :not_found}} = Secrets.get(c.p.id, "ai_provider_router_key")
    assert {:ok, "sk-org-s3cret"} = Secrets.org_value(c.org.id, "ai_provider_router_key")

    # a project member reads it under the project scope; the compiled form holds the key redacted
    assert {:ok, %{providers: [listed]}} =
             run("ai_providers.list", c.dev, %{"org_id" => c.org.id, "project_id" => c.p.id})

    assert listed.id == prv.id and listed.owner == :org

    assert {:error, %{code: :forbidden}} =
             run("ai_providers.list", c.dev, %{"org_id" => c.org.id})

    assert [%Provider{api_key: %Redacted{}, key_fingerprint: ^fp} = p] =
             Providers.effective(c.prod.id)

    refute inspect(p) =~ "s3cret"
    assert {"authorization", "Bearer sk-org-s3cret"} in Provider.headers(p)

    # org rules: not custom, no per-env keys; project scope cannot edit or delete the org row
    assert {:error, %{code: :invalid_input}} =
             org_provider(c, %{"slug" => "x", "api_keys" => %{c.prod.id => "k"}})

    assert {:error, %{code: :invalid_input}} =
             run("ai_providers.update", c.padmin, %{
               "org_id" => c.org.id,
               "project_id" => c.p.id,
               "id" => prv.id,
               "name" => "mine"
             })

    assert {:error, %{code: :invalid_input}} =
             run("ai_providers.delete", c.padmin, %{
               "org_id" => c.org.id,
               "project_id" => c.p.id,
               "id" => prv.id
             })

    # org-scope rotation: version 2, the old value stays readable through its grace only
    assert {:ok, rotated} =
             run("ai_providers.update", c.owner, %{
               "org_id" => c.org.id,
               "id" => prv.id,
               "api_key" => "sk-org-2"
             })

    assert [%{version: 2}] = rotated.key.values
    assert {:ok, "sk-org-2"} = Secrets.org_value(c.org.id, "ai_provider_router_key")
  end

  test "ai_direct_models.set stores and shows a when abort policy; a bad expression is invalid_input",
       c do
    {:ok, prv} = org_provider(c)

    base = %{
      "env_id" => c.prod.id,
      "provider_id" => prv.id,
      "upstream_model" => "gpt",
      "enabled" => true
    }

    src = "stream.elapsed_ms > 10"

    assert {:ok, %{on_client_abort: %{when: ^src}}} =
             run(
               "ai_direct_models.set",
               c.owner,
               Map.put(base, "on_client_abort", %{"when" => src})
             )

    assert {:ok, %{models: [%{on_client_abort: %{when: ^src}}]}} =
             run("ai_direct_models.list", c.owner, %{"env_id" => c.prod.id})

    assert {:ok, %{on_client_abort: %{when: ^src}}} =
             run("ai_providers.resolve", c.owner, %{
               "env_id" => c.prod.id,
               "model" => "router/gpt"
             })

    # left out → kept; a plain value replaces it
    assert {:ok, %{on_client_abort: %{when: ^src}}} = run("ai_direct_models.set", c.owner, base)

    assert {:ok, %{on_client_abort: "drain"}} =
             run("ai_direct_models.set", c.owner, Map.put(base, "on_client_abort", "drain"))

    assert {:error, %{code: :invalid_input}} =
             run(
               "ai_direct_models.set",
               c.owner,
               Map.put(base, "on_client_abort", %{"when" => "user.id == \"x\""})
             )

    assert {:error, %{code: :invalid_input}} =
             run("ai_direct_models.set", c.owner, Map.put(base, "on_client_abort", "stop"))
  end

  test "ai_settings: drain_max_ms is read, set, reset, bounded and admin-only", c do
    id = c.prod.id
    assert {:ok, %{drain_max_ms: nil}} = run("ai_settings.get", c.dev, %{"env_id" => id})

    assert {:ok, %{drain_max_ms: 60_000}} =
             run("ai_settings.update", c.owner, %{"env_id" => id, "drain_max_ms" => 60_000})

    assert %{drain_max_ms: 60_000} = Snapshot.get(id)
    assert {:ok, %{drain_max_ms: 60_000}} = run("ai_settings.update", c.owner, %{"env_id" => id})

    assert {:error, %{code: :invalid_input}} =
             run("ai_settings.update", c.owner, %{"env_id" => id, "drain_max_ms" => 3_600_001})

    assert {:error, %{code: :forbidden}} =
             run("ai_settings.update", c.dev, %{"env_id" => id, "drain_max_ms" => 5})

    assert {:ok, %{drain_max_ms: nil}} =
             run("ai_settings.update", c.owner, %{"env_id" => id, "drain_max_ms" => 0})

    assert %{drain_max_ms: nil} = Snapshot.get(id)
  end

  test "ai_settings: media, files and video settings are read, set and reset", c do
    id = c.prod.id

    assert {:ok,
            %{
              store_media: false,
              media_retention_days: 30,
              files_retention_days: nil,
              video_job_ttl_min: 120
            }} = run("ai_settings.get", c.dev, %{"env_id" => id})

    input = %{
      "env_id" => id,
      "store_media" => true,
      "media_retention_days" => 7,
      "media_max_bytes" => 1_000_000,
      "files_retention_days" => 14,
      "video_job_ttl_min" => 60
    }

    assert {:ok,
            %{
              store_media: true,
              media_retention_days: 7,
              media_max_bytes: 1_000_000,
              files_retention_days: 14,
              video_job_ttl_min: 60,
              log_level: "metadata"
            }} = run("ai_settings.update", c.owner, input)

    env = Repo.get!(Tenancy.Environment, id)
    assert %{store: true, retention_days: 7} = Media.settings(env.settings)

    assert {:ok, %{files_retention_days: nil, store_media: true}} =
             run("ai_settings.update", c.owner, %{"env_id" => id, "files_retention_days" => 0})

    assert {:error, %{code: :invalid_input}} =
             run("ai_settings.update", c.owner, %{"env_id" => id, "video_job_ttl_min" => 20_000})
  end

  test "<slug>/<model> resolves project first, then org, behind the direct access toggle", c do
    {:ok, org_p} = org_provider(c)

    assert {:error, %{code: :unknown_model}} = Providers.resolve_model(c.prod.id, "nope/m")
    assert {:error, %{code: :unknown_model}} = Providers.resolve_model(c.prod.id, "no-slash")

    assert {:error, %{code: :model_not_allowed}} =
             Providers.resolve_model(c.prod.id, "router/gpt-x")

    assert {:ok, %{enabled: true}} = allow(c, c.prod, org_p.id, "gpt-x")

    assert {:ok, %{provider: %{id: id}, upstream_model: "gpt-x", on_client_abort: :cancel}} =
             Providers.resolve_model(c.prod.id, "router/gpt-x")

    assert id == org_p.id
    # nested model ids keep everything after the first slash
    {:ok, _} = allow(c, c.prod, org_p.id, "deepseek/deepseek-v3.2")

    assert {:ok, %{upstream_model: "deepseek/deepseek-v3.2"}} =
             Providers.resolve_model(c.prod.id, "router/deepseek/deepseek-v3.2")

    assert {:ok, %{slug: "router", owner: :org}} =
             run("ai_providers.resolve", c.dev, %{
               "env_id" => c.prod.id,
               "model" => "router/gpt-x"
             })

    # another project of the org sees the org provider too, without the toggle
    assert {:error, %{code: :model_not_allowed}} =
             Providers.resolve_model(c.other_prod.id, "router/gpt-x")

    # a project provider with the same slug overrides it (the org toggle row no longer applies)
    assert {:ok, own} =
             project_provider(c, c.padmin, %{
               "api_keys" => %{c.prod.id => "sk-prod", c.stg.id => "sk-stg"}
             })

    assert own.owner == :project

    assert {:ok, %{providers: ps}} =
             run("ai_providers.list", c.dev, %{"org_id" => c.org.id, "project_id" => c.p.id})

    assert [%{id: own_id, owner: :project}, %{owner: :org, overridden_by: own_id}] = ps

    assert {:error, %{code: :model_not_allowed}} =
             Providers.resolve_model(c.prod.id, "router/gpt-x")

    {:ok, _} = allow(c, c.prod, own.id, "gpt-x")

    assert {:ok, %{provider: %{id: ^own_id} = p}} =
             Providers.resolve_model(c.prod.id, "router/gpt-x")

    assert Redacted.value(p.api_key) == "sk-prod"

    # per-environment values behind one row; the staging toggle is separate
    assert [%{api_key: k}] = Providers.effective(c.stg.id)
    assert Redacted.value(k) == "sk-stg"

    assert {:error, %{code: :model_not_allowed}} =
             Providers.resolve_model(c.stg.id, "router/gpt-x")

    # the developer cannot create providers or flip toggles
    assert {:error, %{code: :forbidden}} = project_provider(c, c.dev, %{"slug" => "dev"})
    assert {:error, %{code: :forbidden}} = allow(%{c | owner: c.dev}, c.prod, own.id, "y")

    # turning direct access off
    assert {:ok, %{enabled: false}} =
             run("ai_direct_models.set", c.owner, %{
               "env_id" => c.prod.id,
               "provider_id" => own.id,
               "upstream_model" => "gpt-x",
               "enabled" => false
             })

    assert {:error, %{code: :model_not_allowed}} =
             Providers.resolve_model(c.prod.id, "router/gpt-x")

    assert {:ok, %{models: models}} =
             run("ai_direct_models.list", c.dev, %{"env_id" => c.prod.id})

    # an explicit off is a row of its own
    assert [%{upstream_model: "gpt-x", enabled: false, explicit: true}] =
             Enum.filter(models, &(&1.provider_id == own_id))
  end

  test "the project/env default allows catalog models without a choice; explicit on/off and reset win",
       c do
    {:ok, own} = project_provider(c, c.padmin, %{"api_key" => "sk-x"})

    for m <- ["cat-a", "cat-b"] do
      assert {:ok, _} =
               run("ai_catalog.override", c.owner, %{
                 "project_id" => c.p.id,
                 "provider_id" => own.id,
                 "upstream_model" => m,
                 "data" => %{"kind" => "chat"}
               })
    end

    set_default = fn params ->
      run("ai_direct_models.set_default", c.owner, Map.put(params, "project_id", c.p.id))
    end

    catalog = fn env ->
      {:ok, %{models: ms}} = run("ai_catalog.list", c.dev, %{"env_id" => env.id})
      Map.new(ms, &{&1.upstream_model, {&1.direct_access, &1.direct_access_source}})
    end

    # default off, as before
    assert {:ok, %{project: false, env: nil, effective: false}} =
             run("ai_direct_models.get_default", c.dev, %{
               "project_id" => c.p.id,
               "env_id" => c.prod.id
             })

    assert {:error, %{code: :model_not_allowed}} =
             Providers.resolve_model(c.prod.id, "router/cat-a")

    assert %{"cat-a" => {false, "default"}} = catalog.(c.prod)

    # on for the project: catalog models are allowed, unknown ones still are not
    assert {:error, %{code: :forbidden}} =
             run("ai_direct_models.set_default", c.dev, %{
               "project_id" => c.p.id,
               "enabled" => true
             })

    assert {:ok, %{project: true, env_id: nil, effective: true}} =
             set_default.(%{"enabled" => true})

    assert {:ok, %{upstream_model: "cat-a", on_client_abort: :cancel}} =
             Providers.resolve_model(c.prod.id, "router/cat-a")

    assert {:ok, [%{route_reason: :direct}]} =
             Snapshot.resolve(Snapshot.get(c.prod.id), "router/cat-b", :sk)

    assert {:error, %{code: :model_not_allowed}} =
             Providers.resolve_model(c.prod.id, "router/not-in-catalog")

    assert %{"cat-a" => {true, "default"}, "cat-b" => {true, "default"}} = catalog.(c.prod)

    # an explicit off still blocks, an explicit on stays on
    set = fn model, enabled ->
      run("ai_direct_models.set", c.owner, %{
        "env_id" => c.prod.id,
        "provider_id" => own.id,
        "upstream_model" => model,
        "enabled" => enabled
      })
    end

    assert {:ok, %{enabled: false, explicit: true}} = set.("cat-a", false)

    assert {:error, %{code: :model_not_allowed}} =
             Providers.resolve_model(c.prod.id, "router/cat-a")

    assert %{"cat-a" => {false, "explicit"}, "cat-b" => {true, "default"}} = catalog.(c.prod)
    assert {:ok, %{enabled: true, explicit: true}} = set.("cat-b", true)

    # /v1/models lists the effective pairs: explicit off excluded, default and explicit on included
    pairs = Catalog.direct_pairs(Snapshot.get(c.prod.id))
    assert {own.id, "cat-b"} in pairs
    refute {own.id, "cat-a"} in pairs
    refute {own.id, "not-in-catalog"} in pairs

    # the env override turns the default off here only; the explicit on survives
    assert {:ok, %{project: true, env: false, effective: false}} =
             set_default.(%{"env_id" => c.prod.id, "enabled" => false})

    assert %{"cat-a" => {false, "explicit"}, "cat-b" => {true, "explicit"}} = catalog.(c.prod)
    assert %{"cat-a" => {true, "default"}} = catalog.(c.stg)

    # reset to the default removes the choice
    assert {:ok, %{enabled: false, explicit: false, updated_at: nil}} = set.("cat-a", nil)

    assert {:ok, %{project: true, env: nil}} =
             set_default.(%{"env_id" => c.prod.id, "enabled" => nil})

    assert %{"cat-a" => {true, "default"}} = catalog.(c.prod)
    assert {:ok, %{enabled: true, explicit: false}} = set.("cat-b", nil)
    assert {:ok, %{models: []}} = run("ai_direct_models.list", c.dev, %{"env_id" => c.prod.id})

    # another project and an env of another project are out of scope
    assert {:error, %{code: :not_found}} =
             set_default.(%{"env_id" => c.other_prod.id, "enabled" => true})

    # the project provider (and its default) does not reach another project
    assert {:error, %{code: :unknown_model}} =
             Providers.resolve_model(c.other_prod.id, "router/cat-a")

    # audited at each scope
    assert Repo.exists?(
             from(e in Entry,
               where: e.op == "ai_direct_models.set_default" and e.project_id == ^c.p.id
             )
           )
  end

  test "a project disables an org provider for itself or one environment, without editing it",
       c do
    {:ok, org_p} = org_provider(c)
    {:ok, _} = allow(c, c.prod, org_p.id, "m")
    {:ok, _} = allow(c, c.stg, org_p.id, "m")

    disable = fn params ->
      run(
        "ai_providers.update",
        c.padmin,
        Map.merge(%{"org_id" => c.org.id, "id" => org_p.id}, params)
      )
    end

    assert {:ok, %{disabled_in: [env]}} = disable.(%{"env_id" => c.stg.id, "disabled" => true})
    assert env == c.stg.id
    assert {:error, %{code: :unknown_model}} = Providers.resolve_model(c.stg.id, "router/m")
    assert {:ok, _} = Providers.resolve_model(c.prod.id, "router/m")

    assert {:ok, %{disabled_in: in_}} = disable.(%{"project_id" => c.p.id, "disabled" => true})
    assert nil in in_ and c.stg.id in in_
    assert {:error, %{code: :unknown_model}} = Providers.resolve_model(c.prod.id, "router/m")
    # the other project and the org row are untouched
    assert {:ok, org_view} =
             run("ai_providers.get", c.owner, %{"org_id" => c.org.id, "id" => org_p.id})

    refute org_view.disabled
    assert [%{slug: "router"}] = Providers.effective(c.other_prod.id)

    assert {:ok, _} = disable.(%{"project_id" => c.p.id, "disabled" => false})
    assert {:ok, _} = disable.(%{"env_id" => c.stg.id, "disabled" => false})
    assert {:ok, _} = Providers.resolve_model(c.stg.id, "router/m")

    # a project id that is not the environment's project is refused
    assert {:error, %{code: :not_found}} =
             disable.(%{"project_id" => c.p.id, "env_id" => c.other_prod.id, "disabled" => true})
  end

  test "validation, presets, custom scripts, env restriction and keys missing in an environment",
       c do
    base = %{"org_id" => c.org.id, "project_id" => c.p.id}
    create = fn params -> run("ai_providers.create", c.padmin, Map.merge(base, params)) end

    for bad <- [
          %{"slug" => "a/b", "base_url" => "https://x.example/v1", "api_type" => "openai"},
          %{"slug" => "Ab", "base_url" => "https://x.example/v1", "api_type" => "openai"},
          %{"slug" => "ok", "base_url" => "ftp://x.example", "api_type" => "openai"},
          %{"slug" => "ok", "base_url" => "https://u:p@x.example", "api_type" => "openai"},
          %{"slug" => "ok", "base_url" => "https://x.example", "api_type" => "custom"},
          %{
            "slug" => "ok",
            "base_url" => "https://x.example",
            "api_type" => "openai",
            "headers" => %{"Host" => "y"}
          },
          %{
            "slug" => "ok",
            "base_url" => "https://x.example",
            "api_type" => "openai",
            "headers" => %{"a" => "b\r\nc"}
          },
          %{"slug" => "ok", "preset" => "azure-openai"},
          %{"slug" => "ok", "preset" => "nope"},
          %{"slug" => "ok", "api_type" => "vertex", "base_url" => "https://x.example"}
        ] do
      assert {:error, %{code: :invalid_input}} = create.(bad), inspect(bad)
    end

    # a preset prefills; explicit fields win
    assert {:ok, %{presets: presets}} = run("ai_providers.presets", c.dev, base)
    assert Enum.any?(presets, &(&1["id"] == "azure-openai"))

    assert {:ok, az} =
             create.(%{
               "slug" => "azure",
               "preset" => "azure-openai",
               "base_url" => "https://acme.openai.azure.com/openai/v1",
               "api_key" => "az-key"
             })

    assert az.api_type == :openai and az.auth == :none and
             az.headers == %{"api-key" => "{{apiKey}}"}

    assert az.name == "Azure OpenAI (v1 API)"
    # the key is set in every environment of the project
    assert Enum.sort(Enum.map(az.key.values, & &1.env_id)) == Enum.sort([c.prod.id, c.stg.id])
    [compiled] = Enum.filter(Providers.effective(c.prod.id), &(&1.slug == "azure"))
    assert Provider.headers(compiled) == [{"api-key", "az-key"}]

    # custom needs a js script of the project; never at org level
    {:ok, script} =
      Store.create_script(%{
        project_id: c.p.id,
        slug: "conv",
        name: "Conv",
        runtime: :js,
        origin: :dashboard,
        created_by: "t"
      })

    assert {:ok, %{api_type: :custom, script_id: sid}} =
             create.(%{
               "slug" => "mine",
               "base_url" => "https://llm.lan",
               "api_type" => "custom",
               "script_id" => "conv"
             })

    assert sid == script.id

    assert {:error, %{code: :invalid_input}} =
             org_provider(c, %{"slug" => "c", "api_type" => "custom", "script_id" => script.id})

    # an env-restricted provider: only that env sees it; a key set for staging only leaves prod without one
    assert {:ok, only} =
             create.(%{
               "slug" => "stg-only",
               "env_id" => c.stg.id,
               "base_url" => c.upstream,
               "api_type" => "openai",
               "api_key" => "k"
             })

    assert only.env_id == c.stg.id
    refute Enum.any?(Providers.effective(c.prod.id), &(&1.slug == "stg-only"))
    assert Enum.any?(Providers.effective(c.stg.id), &(&1.slug == "stg-only"))

    assert {:ok, half} =
             create.(%{
               "slug" => "half",
               "base_url" => c.upstream,
               "api_type" => "openai",
               "api_keys" => %{c.stg.id => "k"}
             })

    assert %{usable: false, unusable_reason: "no apiKey value in this environment"} =
             Enum.find(Providers.effective(c.prod.id), &(&1.slug == "half"))

    {:ok, _} = allow(c, c.prod, half.id, "m")
    assert {:error, %{code: :no_healthy_target}} = Providers.resolve_model(c.prod.id, "half/m")

    # slugs are unique per owner
    assert {:error, %{code: :conflict}} =
             create.(%{"slug" => "half", "base_url" => c.upstream, "api_type" => "openai"})

    # the agent never passes a key
    %Actor{} = padmin = c.padmin
    agent = %Actor{padmin | kind: :agent, on_behalf_of: padmin.id}

    assert {:error, %{code: :input_required}} =
             run(
               "ai_providers.create",
               agent,
               Map.merge(base, %{
                 "slug" => "z",
                 "base_url" => c.upstream,
                 "api_type" => "openai",
                 "api_key" => "k"
               })
             )
  end

  test "the test call uses the environment's key and reports status and latency only", c do
    {:ok, own} =
      project_provider(c, c.padmin, %{
        "api_keys" => %{c.prod.id => "sk-good", c.stg.id => "sk-wrong"}
      })

    test = fn params ->
      run(
        "ai_providers.test",
        c.padmin,
        Map.merge(%{"org_id" => c.org.id, "id" => own.id}, params)
      )
    end

    assert {:error, %{code: :invalid_input}} = test.(%{"project_id" => c.p.id})

    assert {:ok, %{ok: true, status: 200, error: nil, latency_ms: ms}} =
             test.(%{"env_id" => c.prod.id})

    assert is_integer(ms)
    assert_receive {:upstream, "GET", "/p/models", headers}
    assert {"authorization", "Bearer sk-good"} in headers

    assert {:ok, %{ok: false, status: 401, error: "provider_auth_failed"}} =
             test.(%{"env_id" => c.stg.id})

    # anthropic and google probe their own model lists with their own auth headers
    {:ok, an} =
      org_provider(c, %{"slug" => "an", "api_type" => "anthropic", "base_url" => c.upstream})

    assert {:ok, %{ok: true}} =
             run("ai_providers.test", c.owner, %{"org_id" => c.org.id, "id" => an.id})

    assert_receive {:upstream, "GET", "/v1/models", h}
    assert {"x-api-key", "sk-org-s3cret"} in h and {"anthropic-version", "2023-06-01"} in h

    {:ok, gm} =
      org_provider(c, %{"slug" => "gm", "api_type" => "google", "base_url" => c.upstream})

    assert {:ok, %{ok: true}} =
             run("ai_providers.test", c.owner, %{"org_id" => c.org.id, "id" => gm.id})

    assert_receive {:upstream, "GET", "/v1beta/models", h}
    assert {"x-goog-api-key", "sk-org-s3cret"} in h

    # loopback is blocked unless allowed
    Application.put_env(:ket, Ket.AI, allow_hosts: [])
    assert {:ok, %{ok: false, error: "blocked:" <> _}} = test.(%{"env_id" => c.prod.id})
  end

  test "delete drops toggles and disables and erases the key secret Ket created", c do
    {:ok, own} = project_provider(c, c.padmin, %{"api_key" => "sk-x"})
    {:ok, _} = allow(c, c.prod, own.id, "m")
    assert {:ok, _} = Secrets.get(c.p.id, "ai_provider_router_key")

    assert {:ok, _} =
             run("ai_providers.delete", c.padmin, %{
               "org_id" => c.org.id,
               "project_id" => c.p.id,
               "id" => own.id
             })

    assert {:error, %{code: :not_found}} = Secrets.get(c.p.id, "ai_provider_router_key")
    assert {:error, %{code: :unknown_model}} = Providers.resolve_model(c.prod.id, "router/m")
    assert {:ok, %{models: []}} = run("ai_direct_models.list", c.dev, %{"env_id" => c.prod.id})

    # the slug is free again; a reused existing secret survives its provider
    {:ok, _} =
      Secrets.create(
        %{org_id: c.org.id, project_id: c.p.id},
        %{name: "SHARED", values: %{c.prod.id => "sk-shared"}},
        "t"
      )

    {:ok, again} = project_provider(c, c.padmin, %{"api_key_secret" => "SHARED"})
    assert again.key.secret_name == "SHARED"

    assert {:ok, _} =
             run("ai_providers.delete", c.padmin, %{
               "org_id" => c.org.id,
               "project_id" => c.p.id,
               "id" => again.id
             })

    assert {:ok, _} = Secrets.get(c.p.id, "SHARED")
  end

  test "review fixes: secret refs, reused and orphan secrets, probe_path, keys, audit, bad ids",
       c do
    base = %{"org_id" => c.org.id, "project_id" => c.p.id}

    {:ok, _} =
      Secrets.create(
        %{org_id: c.org.id, project_id: c.p.id},
        %{name: "DB_PASSWORD", values: %{c.prod.id => "db-s3cret"}},
        "t"
      )

    # only who may reveal a secret (never an agent) points a provider at it; agents also stop at confirmation today
    %Actor{} = padmin = c.padmin
    agent = %Actor{padmin | kind: :agent, on_behalf_of: padmin.id}
    target = %{org_id: c.org.id, project_id: c.p.id, env_id: nil}
    refs = %{api_key_secret: "DB_PASSWORD"}

    assert {:error, %{code: :forbidden}} =
             Schemas.secret_ref_allowed(agent, refs, target)

    assert :ok = Schemas.secret_ref_allowed(padmin, refs, target)
    assert :ok = Schemas.secret_ref_allowed(agent, %{}, target)

    # a reused secret is never rotated through api_key
    {:ok, reuse} =
      project_provider(c, c.padmin, %{"slug" => "reuse", "api_key_secret" => "DB_PASSWORD"})

    assert {:error, %{code: :invalid_input}} =
             run(
               "ai_providers.update",
               c.padmin,
               Map.merge(base, %{"id" => reuse.id, "api_key" => "x"})
             )

    assert {:ok, "db-s3cret"} = Secrets.value(c.p.id, c.prod.id, "DB_PASSWORD")

    # remove_key erases the secret Ket created; a same-named secret is not adopted
    {:ok, own} = project_provider(c, c.padmin, %{"api_key" => "sk-old"})

    assert {:ok, _} =
             run(
               "ai_providers.update",
               c.padmin,
               Map.merge(base, %{"id" => own.id, "remove_key" => true})
             )

    assert {:error, %{code: :not_found}} = Secrets.get(c.p.id, "ai_provider_router_key")

    {:ok, _} =
      Secrets.create(
        %{org_id: c.org.id, project_id: c.p.id},
        %{name: "ai_provider_router_key", values: %{c.prod.id => "user-made"}},
        "t"
      )

    assert {:error, %{code: :conflict}} =
             run(
               "ai_providers.update",
               c.padmin,
               Map.merge(base, %{"id" => own.id, "api_key" => "sk-new"})
             )

    assert {:ok, "user-made"} = Secrets.value(c.p.id, c.prod.id, "ai_provider_router_key")

    # probe_path is a path; keys have no control characters
    for bad <- ["@10.0.0.5:8080/x", "models", "/x?y=1"] do
      assert {:error, _} =
               project_provider(c, c.padmin, %{
                 "slug" => "pp",
                 "settings" => %{"probe_path" => bad}
               })
    end

    assert {:error, %{code: :invalid_input}} =
             project_provider(c, c.padmin, %{"slug" => "nl", "api_key" => "sk-abc
"})

    {:ok, pp} =
      project_provider(c, c.padmin, %{
        "slug" => "pp",
        "settings" => %{"probe_path" => "/health"},
        "api_key" => "sk-good"
      })

    # the test call is audited
    assert {:ok, %{ok: true}} =
             run(
               "ai_providers.test",
               c.padmin,
               Map.merge(base, %{"id" => pp.id, "env_id" => c.prod.id})
             )

    assert_receive {:upstream, "GET", "/p/health", _}
    assert Repo.exists?(from(e in Entry, where: e.op == "read:ai_providers.test"))

    # a malformed provider_id is invalid input, not a 500
    assert {:error, %{code: :invalid_input}} =
             run("ai_direct_models.list", c.dev, %{"env_id" => c.prod.id, "provider_id" => "abc"})
  end
end
