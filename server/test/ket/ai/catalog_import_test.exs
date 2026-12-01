Code.require_file("../../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule Ket.AI.CatalogImportTest do
  # The models.dev import (04 §6.1): the saved api.json fixture served by bench/mock-provider (no network), its
  # normalization, ai_catalog.import_sources, and ai_catalog.import with the prefix choice, conflicts, duplicates,
  # dry run, audit and failure states. The models.dev copy and the base catalog are node-wide :persistent_terms:
  # not async.
  use Ket.RepoCase, async: false

  import Ecto.Query

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.AI.{Catalog, Providers}
  alias Ket.AI.Catalog.ModelsDev
  alias Ket.Audit.Entry
  alias Ket.Tenancy.{Member, Membership}

  @fixture Path.expand("../../../../bench/fixtures/ai/models_dev.json", __DIR__)

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    mock = start_supervised!({KetMock.Provider, notify: self()})
    up = "http://127.0.0.1:#{KetMock.Provider.port(mock)}"

    Application.put_env(:ket, Ket.AI,
      allow_hosts: ["127.0.0.1"],
      models_dev_url: up <> "/api.json"
    )

    ModelsDev.invalidate()
    Catalog.invalidate()

    on_exit(fn ->
      ModelsDev.invalidate()
      Catalog.invalidate()

      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    providers =
      for {slug, type, base} <- [{"ant", :anthropic, up}, {"cm", :openai, up <> "/v1"}],
          into: %{} do
        {:ok, %{row: row}} =
          Providers.create(
            %{org_id: org.id, project_id: prj.id},
            %{slug: slug, api_type: type, base_url: base, api_key: "k-#{slug}"},
            "t"
          )

        {slug, row.id}
      end

    mem = Repo.insert!(%Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})
    owner = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}

    %{org: org, prj: prj, env: env, prv: providers, up: up, owner: owner}
  end

  defp run_import(c, prv, extra) do
    Ops.run(
      "ai_catalog.import",
      c.owner,
      Map.merge(
        %{"project_id" => c.prj.id, "provider_id" => c.prv[prv], "source" => "crossmodel"},
        extra
      )
    )
  end

  defp audits,
    do: Repo.all(from(a in "audit_entries", where: a.op == "ai_catalog.import", select: a.id))

  test "api.json normalizes prices, limits, kinds, capabilities and release dates" do
    {:ok, doc} = @fixture |> File.read!() |> Jason.decode!() |> ModelsDev.parse()

    assert %{name: "CrossModel", api: "https://api.crossmodel.ai/v1", models: cm} =
             doc["crossmodel"]

    assert cm["tencent/hy4-flash"] == %{
             "kind" => "chat",
             "name" => "Hy4 flash",
             "context_window" => 1_048_576,
             "max_output" => 65_536,
             "price_input" => 80_000,
             "price_output" => 320_000,
             "price_cache_read" => 3200,
             "price_cache_write_5m" => 80_000,
             "cache_mode" => "explicit_markers",
             "capabilities" => ["json_schema", "reasoning", "sampling_params", "tools", "vision"],
             "effort_levels" => ["none", "high"],
             "release_date" => "2026-11-16"
           }

    # reasoning_options: effort values become effort_levels (lowest first); toggle and budget options do not
    assert cm["tencent/hy3"]["effort_levels"] == ["none", "low", "high"]

    assert doc["anthropic"].models["claude-haiku-5-5"]["effort_levels"] ==
             ~w(low medium high xhigh max)

    refute Map.has_key?(doc["anthropic"].models["claude-sonnet-4-5-20250929"], "effort_levels")

    ss = doc["stepping-stone"].models

    assert %{"kind" => "embedding", "price_output" => 0, "cache_mode" => "none"} =
             ss["BAAI/bge-m3"]

    refute Map.has_key?(ss["BAAI/bge-m3"], "max_output")
    assert ss["BAAI/bge-reranker-v2-m3"]["kind"] == "rerank"
    assert "pdf" in doc["anthropic"].models["claude-sonnet-4-5-20250929"]["capabilities"]
    # every normalized row passes the override validation
    for {_, p} <- doc, {_, d} <- p.models, do: assert({:ok, _} = Catalog.validate(d))
    assert {:error, :bad_shape} = ModelsDev.parse([])
  end

  test "import_sources lists and filters the providers, paged by id", c do
    list = &Ops.run("ai_catalog.import_sources", c.owner, Map.put(&1, "org_id", c.org.id))

    assert {:ok, %{providers: ps, next: nil}} = list.(%{})
    assert Enum.map(ps, & &1.id) == ["anthropic", "crossmodel", "stepping-stone"]
    assert %{name: "CrossModel", models: 5} = Enum.find(ps, &(&1.id == "crossmodel"))

    assert {:ok, %{providers: [%{id: "crossmodel"}]}} = list.(%{"q" => "CROSS"})
    assert {:ok, %{providers: [%{id: "anthropic"}], next: next}} = list.(%{"limit" => 1})
    assert {:ok, %{providers: [%{id: "crossmodel"}]}} = list.(%{"limit" => 1, "after" => next})
  end

  test "a dry run plans without writing; the prefix choice changes the ids and finds duplicates",
       c do
    assert {:ok, r} = run_import(c, "cm", %{"keep_prefix" => false, "dry_run" => true})
    assert %{dry_run: true, added: 4, overwritten: 0, skipped: 1} = r

    assert Enum.map(r.models, &{&1.upstream_model, &1.source_model, &1.status}) == [
             {"claude-haiku-4-5", "anthropic/claude-haiku-4-5", "add"},
             {"gpt-4o-mini", "azure/gpt-4o-mini", "add"},
             {"gpt-4o-mini", "openai/gpt-4o-mini", "duplicate"},
             {"hy3", "tencent/hy3", "add"},
             {"hy4-flash", "tencent/hy4-flash", "add"}
           ]

    assert Catalog.overrides(c.prj.id) == %{}
    assert audits() == []

    assert {:ok, %{added: 5, skipped: 0, models: ms}} = run_import(c, "cm", %{"dry_run" => true})
    assert "tencent/hy4-flash" in Enum.map(ms, & &1.upstream_model)
  end

  test "the import declares every model, skips or overwrites conflicts and is audited", c do
    assert {:ok, %{dry_run: false, added: 5}} = run_import(c, "cm", %{})
    assert [_] = audits()

    assert {:ok,
            %{
              origin: "override",
              data: %{"price_input" => 80_000, "release_date" => "2026-11-16"}
            }} =
             Ops.run("ai_catalog.get", c.owner, %{
               "env_id" => c.env.id,
               "provider_id" => c.prv["cm"],
               "upstream_model" => "tencent/hy4-flash"
             })

    # again: every id now exists (as an override) and is skipped, no audit row
    assert {:ok, %{added: 0, skipped: 5, models: [%{status: "skip", existing: "override"} | _]}} =
             run_import(c, "cm", %{})

    assert [_] = audits()

    # an override replaces the previous one
    {:ok, _} = Catalog.override(c.prj.id, c.prv["cm"], "tencent/hy3", %{"price_input" => 1})

    assert {:ok, %{overwritten: 5, added: 0}} =
             run_import(c, "cm", %{"on_conflict" => "overwrite"})

    assert Catalog.overrides(c.prj.id)[{c.prv["cm"], "tencent/hy3"}].data["price_input"] ==
             160_000

    assert length(audits()) == 2

    # the audit row keeps the written ids and the replaced overrides' previous data
    [%Entry{changes: ch}] =
      Repo.all(
        from(a in Entry, where: a.op == "ai_catalog.import", order_by: [desc: a.id], limit: 1)
      )

    assert ch["overwritten"] == [nil, 5]
    assert "tencent/hy3" in Enum.at(ch["models"], 1)
    assert %{"tencent/hy3" => %{"price_input" => 1}} = hd(ch["replaced"])

    # a shipped model of the anthropic provider is a conflict too
    assert {:ok, %{models: ms}} =
             run_import(c, "ant", %{"keep_prefix" => false, "dry_run" => true})

    assert %{status: "skip", existing: "shipped"} =
             Enum.find(ms, &(&1.upstream_model == "claude-haiku-4-5"))
  end

  test "the import needs ai:admin on the project, the sources a member of the org", c do
    mem = Repo.insert!(%Member{email: "m#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: c.org.id, member_id: mem.id, role: "member"})
    member = %{c.owner | id: mem.id}

    assert {:error, %{code: code}} = run_import(%{c | owner: member}, "cm", %{"dry_run" => true})
    assert code in [:forbidden, :not_found]

    {:ok, other} = Tenancy.create_org(%{slug: "other", name: "Other"})
    stranger = %{c.owner | org_id: other.id, id: "mem_nobody"}

    assert {:error, %{code: code}} =
             Ops.run("ai_catalog.import_sources", stranger, %{"org_id" => c.org.id})

    assert code in [:forbidden, :not_found, :unauthorized]
  end

  test "merge: true keeps the override's other fields; long names are cut on a character boundary",
       c do
    {:ok, _} =
      Catalog.override(c.prj.id, c.prv["cm"], "m1", %{"price_input" => 1, "kind" => "chat"})

    assert {:ok, %{data: %{"price_input" => 1, "price_output" => 2, "kind" => "chat"}}} =
             Ops.run("ai_catalog.override", c.owner, %{
               "project_id" => c.prj.id,
               "provider_id" => c.prv["cm"],
               "upstream_model" => "m1",
               "data" => %{"price_output" => 2},
               "merge" => true
             })

    long = String.duplicate("é", 150)

    d = ModelsDev.model(%{"name" => long})

    assert byte_size(d["name"]) == 200 and String.valid?(d["name"])
    assert {:ok, _} = Catalog.validate(d)
  end

  test "unknown sources, foreign providers and failures", c do
    assert {:error, %{code: :not_found}} = run_import(c, "cm", %{"source" => "nope"})

    {:ok, other} = Tenancy.create_project(%{org_id: c.org.id, slug: "other", name: "O"})

    assert {:error, %{code: :not_found}} =
             Catalog.import_models(other.id, c.prv["cm"], %{"m" => %{"kind" => "chat"}})

    assert {:ok, %{models: [%{status: "invalid"}]}} =
             Catalog.import_models(c.prj.id, c.prv["cm"], %{"m" => %{"kind" => "llm"}},
               dry_run: true
             )

    # an expired copy outlives an outage
    assert {:ok, _} = ModelsDev.providers()
    key = {ModelsDev, :doc}
    {_at, doc} = :persistent_term.get(key)
    :persistent_term.put(key, {System.monotonic_time(:millisecond) - 4_000_000, doc})
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], models_dev_url: c.up <> "/nope")
    assert {:ok, [_, _, _]} = ModelsDev.providers()

    ModelsDev.invalidate()
    assert {:error, %{code: :upstream_error, message: msg}} = ModelsDev.providers()
    assert msg =~ "404"

    Application.put_env(:ket, Ket.AI, catalog_sync: false)

    assert {:error, %{code: :invalid_input}} =
             Ops.run("ai_catalog.import_sources", c.owner, %{"org_id" => c.org.id})
  end
end
