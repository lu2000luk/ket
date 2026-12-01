Code.require_file("../../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule Ket.AI.CatalogTest do
  # The model catalog (04 §6.1): shipped rows, the OpenRouter sync against bench/mock-provider (price history,
  # removals, KET_AI_CATALOG_SYNC=false), project overrides, browsing Ops, cost and the default decider. The base
  # catalog is a node-wide :persistent_term: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.AI.{Catalog, Providers}
  alias Ket.AI.Catalog.OpenRouter
  alias Ket.AI.Jobs.CatalogSync
  alias Ket.AI.Snapshot
  alias Ket.Tenancy.{Member, Membership}

  @fixture Path.expand("../../../../bench/fixtures/ai/openrouter_models.json", __DIR__)

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    mock = start_supervised!({KetMock.Provider, notify: self()})
    up = "http://127.0.0.1:#{KetMock.Provider.port(mock)}"

    Application.put_env(:ket, Ket.AI,
      allow_hosts: ["127.0.0.1"],
      catalog_sync_url: up <> "/api/v1/models"
    )

    Catalog.invalidate()

    on_exit(fn ->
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

    target = %{org_id: org.id, project_id: prj.id}

    providers =
      for {slug, type, base} <- [
            {"or", :openrouter, up <> "/api/v1"},
            {"ant", :anthropic, up},
            {"oai", :openai, up <> "/v1"}
          ],
          into: %{} do
        {:ok, %{row: row}} =
          Providers.create(
            target,
            %{slug: slug, api_type: type, base_url: base, api_key: "k-#{slug}"},
            "t"
          )

        {slug, row}
      end

    mem = Repo.insert!(%Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})
    owner = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}

    %{org: org, prj: prj, env: env, providers: providers, up: up, owner: owner}
  end

  defp p(c, slug), do: Map.fetch!(c.providers, slug)

  test "OpenRouter's /models normalizes to integer prices, kinds and capabilities" do
    {:ok, models} = @fixture |> File.read!() |> Jason.decode!() |> OpenRouter.parse()

    assert %{
             "kind" => "chat",
             "name" => "Anthropic: Claude Sonnet 4.5",
             "context_window" => 1_000_000,
             "max_output" => 64_000,
             "price_input" => 3_000_000,
             "price_output" => 15_000_000,
             "price_cache_read" => 300_000,
             "price_cache_write_5m" => 3_750_000,
             "cache_mode" => "explicit_markers",
             "capabilities" => caps
           } = models["anthropic/claude-sonnet-4.5"]

    assert caps ==
             ~w(forced_tool_choice json_schema pdf reasoning sampling_params tools vision)

    refute Map.has_key?(models["anthropic/claude-sonnet-4.5"], "price_request")
    assert models["openai/gpt-4o-mini"]["cache_mode"] == "implicit"
    assert models["openai/gpt-4o-mini"]["price_input"] == 150_000
    # variable pricing (-1) is left out, not stored as a price
    refute Map.has_key?(models["openrouter/auto"], "price_input")
    assert %{"kind" => "image", "price_request" => 2_000} = models["mock/painter"]
    assert models["mock/free-chat:free"]["price_input"] == 0
    assert {:error, :bad_shape} = OpenRouter.parse(%{"models" => []})
  end

  test "non-finite or huge-exponent prices are dropped, not raised on" do
    list =
      for {id, v} <- [{"a", "NaN"}, {"b", "Infinity"}, {"c", "1e999999999"}, {"d", "0.000003"}],
          do: %{"id" => id, "pricing" => %{"prompt" => v, "completion" => v}}

    assert {:ok, models} = OpenRouter.parse(%{"data" => list})
    for id <- ~w(a b c), do: assert(models[id]["price_input"] == nil)
    assert models["d"]["price_input"] == 3_000_000
  end

  test "a list under half the current one tombstones nothing" do
    assert {:ok, %{removed: 0}} =
             Catalog.store("t", Map.new(1..4, &{"m#{&1}", %{"kind" => "chat"}}))

    assert {:ok, %{removed: 0}} = Catalog.store("t", %{"m1" => %{"kind" => "chat"}})

    assert {:ok, %{removed: 2}} =
             Catalog.store("t", Map.new(1..2, &{"m#{&1}", %{"kind" => "chat"}}))
  end

  test "a malformed provider id is not_found, not a crash", c do
    assert {:error, %{code: :not_found}} = Catalog.override(c.prj.id, "prv_x", "m", %{})
  end

  test "sources: presets by apiType and host, plus the single-vendor apiTypes" do
    assert Catalog.sources(%{api_type: :openai, base_url: "https://api.openai.com/v1"}) == [
             "openai"
           ]

    assert Catalog.sources(%{api_type: :openai, base_url: "https://api.groq.com/openai/v1"}) == [
             "groq"
           ]

    assert Catalog.sources(%{api_type: :openai, base_url: "http://10.0.0.5:8000/v1"}) == []

    assert Catalog.sources(%{api_type: :anthropic, base_url: "http://127.0.0.1:1"}) == [
             "anthropic"
           ]

    assert Catalog.sources(%{api_type: :openrouter, base_url: "https://openrouter.ai/api/v1"}) ==
             ["openrouter"]
  end

  test "shipped rows before any sync; an openai-type provider on another host has none", c do
    assert %{origin: "shipped", data: %{"price_input" => 3_000_000}} =
             Catalog.entry(p(c, "ant"), "claude-sonnet-4-5")

    assert Catalog.models(p(c, "oai")) == %{}
    assert Catalog.entry(p(c, "oai"), "gpt-4o") == nil
  end

  test "sync stores a version per change, marks removals and prices any past time", c do
    assert {:ok, %{source: "openrouter", models: 6, changed: 6, removed: 0}} = Catalog.sync()
    assert_receive {:mock_request, %{method: "GET", path: "/api/v1/models"}}

    assert %{origin: "sync", data: %{"price_input" => 3_000_000}} =
             Catalog.entry(p(c, "or"), "anthropic/claude-sonnet-4.5")

    # unchanged data stores nothing
    assert {:ok, %{changed: 0, removed: 0}} = Catalog.sync()
    before_v2 = DateTime.utc_now()

    assert {:ok, %{models: 6, changed: 2, removed: 1}} =
             Catalog.sync(url: c.up <> "/api/v1/models?catalog=v2")

    sonnet = "anthropic/claude-sonnet-4.5"
    assert %{data: %{"price_input" => 2_500_000}} = Catalog.entry(p(c, "or"), sonnet)

    assert %{data: %{"price_input" => 3_000_000}} =
             Catalog.entry_at(p(c, "or"), sonnet, before_v2)

    # the source stopped listing it: gone now (even the shipped row), still priced in the past
    assert Catalog.entry(p(c, "or"), "openai/gpt-4o-mini") == nil

    assert %{data: %{"price_input" => 150_000}} =
             Catalog.entry_at(p(c, "or"), "openai/gpt-4o-mini", before_v2)

    assert %{data: %{"kind" => "embedding"}} = Catalog.entry(p(c, "or"), "mock/new-embed")
    assert Repo.aggregate(Ket.AI.CatalogEntry, :count) == 9
  end

  test "KET_AI_CATALOG_SYNC=false: the job does nothing and the Op is refused", c do
    Application.put_env(
      :ket,
      Ket.AI,
      Keyword.put(Application.get_env(:ket, Ket.AI), :catalog_sync, false)
    )

    assert :ok = CatalogSync.perform(%Oban.Job{args: %{}})
    refute_received {:mock_request, _}

    assert {:error, %{code: :invalid_input, message: msg}} =
             Ops.run("ai_catalog.sync", c.owner, %{"org_id" => c.org.id})

    assert msg =~ "KET_AI_CATALOG_SYNC"
  end

  test "a bad or empty source leaves the catalog as it was", c do
    assert {:error, %{code: :upstream_error}} = Catalog.sync(url: c.up <> "/api/v1/nope")
    assert Repo.aggregate(Ket.AI.CatalogEntry, :count) == 0
    assert {:ok, %{changed: 6}} = Ops.run("ai_catalog.sync", c.owner, %{"org_id" => c.org.id})
    assert CatalogSync.cron() == {"37 3 * * *", CatalogSync}
  end

  test "overrides declare models, merge fields, clear with null and reset", c do
    oai = p(c, "oai").id

    assert {:ok, %{data: %{"kind" => "chat"}}} =
             Ops.run("ai_catalog.override", c.owner, %{
               "project_id" => c.prj.id,
               "provider_id" => oai,
               "upstream_model" => "llama-3.3-70b",
               "data" => %{"kind" => "chat", "price_input" => 0, "capabilities" => ["tools"]}
             })

    get = fn prv, m ->
      Ops.run("ai_catalog.get", c.owner, %{
        "env_id" => c.env.id,
        "provider_id" => prv,
        "upstream_model" => m
      })
    end

    assert {:ok, %{origin: "override", overridden: true, model: "oai/llama-3.3-70b"}} =
             get.(oai, "llama-3.3-70b")

    ant = p(c, "ant").id

    {:ok, _} =
      Catalog.override(c.prj.id, ant, "claude-sonnet-4-5", %{
        "price_input" => 1,
        "cache_min_tokens" => nil
      })

    assert {:ok, %{origin: "shipped", overridden: true, data: d} = sonnet} =
             get.(ant, "claude-sonnet-4-5")

    assert d["price_input"] == 1 and d["price_output"] == 15_000_000
    refute Map.has_key?(d, "cache_min_tokens")

    # effective efforts: the row's, else the param matrix's; nil for budget-only (Sonnet 4.5) or unknown models
    assert %{effort_levels: nil, default_effort: nil} = sonnet
    {:ok, _} = Catalog.override(c.prj.id, ant, "claude-opus-5-5", %{"kind" => "chat"})

    assert {:ok, %{effort_levels: ~w(low medium high xhigh max), default_effort: "medium"}} =
             get.(ant, "claude-opus-5-5")

    {:ok, _} =
      Catalog.override(c.prj.id, ant, "claude-opus-5-5", %{
        "effort_levels" => ["low", "high"],
        "default_effort" => "high"
      })

    assert {:ok, %{effort_levels: ["low", "high"], default_effort: "high"}} =
             get.(ant, "claude-opus-5-5")

    assert {:ok, %{effort_levels: nil}} = get.(oai, "llama-3.3-70b")

    assert {:error, %{code: :invalid_input, details: %{errors: errs}}} =
             Catalog.override(c.prj.id, ant, "x", %{
               "price_input" => -1,
               "bogus" => 1,
               "kind" => "llm"
             })

    assert Map.keys(errs) |> Enum.sort() == ["bogus", "kind", "price_input"]

    {:ok, other} = Tenancy.create_project(%{org_id: c.org.id, slug: "other", name: "O"})

    assert {:error, %{code: :not_found}} =
             Catalog.override(other.id, ant, "claude-sonnet-4-5", %{"price_input" => 1})

    assert {:ok, %{data: nil}} =
             Ops.run("ai_catalog.override", c.owner, %{
               "project_id" => c.prj.id,
               "provider_id" => oai,
               "upstream_model" => "llama-3.3-70b",
               "reset" => true
             })

    assert {:error, %{code: :not_found}} = get.(oai, "llama-3.3-70b")
  end

  test "ai_catalog.list browses every provider's models with filters and direct access", c do
    {:ok, _} = Providers.set_direct(c.env.id, p(c, "ant").id, "claude-haiku-4-5", true, :drain)

    list = fn extra ->
      {:ok, %{models: ms, next: next}} =
        Ops.run("ai_catalog.list", c.owner, Map.merge(%{"env_id" => c.env.id}, extra))

      {Enum.map(ms, & &1.model), next, ms}
    end

    {names, nil, ms} = list.(%{})
    assert "ant/claude-haiku-4-5" in names and "or/openai/gpt-4o-mini" in names
    assert names == Enum.sort(names)

    assert %{direct_access: true, on_client_abort: :drain} =
             Enum.find(ms, &(&1.model == "ant/claude-haiku-4-5"))

    {names, _, _} = list.(%{"capability" => "json_schema"})
    assert names == ["or/anthropic/claude-sonnet-4.5", "or/openai/gpt-4o-mini"]

    {names, _, _} = list.(%{"q" => "HAIKU"})
    assert names == ["ant/claude-haiku-4-5"]

    {names, _, _} = list.(%{"provider_id" => p(c, "ant").id, "kind" => "chat"})
    assert length(names) == 3

    {[first], next, _} = list.(%{"limit" => 1})
    {[second], _, _} = list.(%{"limit" => 1, "after" => next})
    assert first < second
  end

  test "cost: catalog prices × usage, upstream cost wins, missing prices flagged" do
    d = %{"price_input" => 3_000_000, "price_output" => 15_000_000, "price_cache_read" => 300_000}

    assert Catalog.cost(d, %{input: 1_000, output: 500, cache_read: 2_000}) == {11_100, false}
    assert Catalog.cost(d, %{input: 1, cache_write_5m: 10}) == {3, true}
    assert Catalog.cost(d, %{input: 1_000, upstream_cost_micros: 42}) == {42, false}
    assert Catalog.cost(nil, %{input: 1}) == {0, true}
    # sub-micro requests still cost something
    assert Catalog.cost(%{"price_input" => 20_000}, %{input: 10}) == {1, false}
    assert Catalog.cost(%{"price_input" => 20_000}, %{input: 0}) == {0, false}
  end

  test "cost: a row's billing prices only its own units (shipped audio rows)" do
    rows =
      Path.expand("../../../priv/ai/catalog.json", __DIR__)
      |> File.read!()
      |> JSON.decode!()
      |> get_in(["sources", "openai"])

    tts = %{input_chars: 100, audio_seconds_out: 5.0, input: 25, output: 125}
    assert Catalog.cost(rows["tts-1"], tts) == {1_500, false}
    # 25 × $0.6/M + 125 × $12/M
    assert Catalog.cost(rows["gpt-4o-mini-tts"], tts) == {1_515, false}
    stt = %{audio_seconds_in: 10.0, input: 250}
    assert Catalog.cost(rows["whisper-1"], stt) == {1_000, false}
    assert Catalog.cost(rows["gpt-4o-mini-transcribe"], stt) == {313, false}
  end

  test "the default decider: a decision model, else the cheapest priced json_schema chat model, :free skipped",
       c do
    snap = Snapshot.get(c.env.id)
    providers = Map.values(snap.providers)

    # the shipped catalog's Jev (04 §24.7) beats every chat model
    assert {%{slug: "or"}, "typesafe/jev-1.14"} = Catalog.cheapest_decider(providers, %{})

    {:ok, _} = Catalog.sync()

    # without the decision models (overridden to plain chat), the cheapest json_schema chat model
    no_jev =
      for m <- ["typesafe/jev-1.14", "~typesafe/jev-latest"],
          into: %{},
          do: {{p(c, "or").id, m}, %{data: %{"kind" => "chat"}, updated_at: nil}}

    assert {%{slug: "or"}, "typesafe/jev-1.14"} = Catalog.cheapest_decider(providers, %{})
    assert {%{slug: "or"}, "mock/tiny-decider"} = Catalog.cheapest_decider(providers, no_jev)

    ov = %{
      {p(c, "oai").id, "judge"} => %{
        data: %{"kind" => "decision", "price_input" => 9, "price_output" => 9},
        updated_at: nil
      }
    }

    assert {%{slug: "oai"}, "judge"} = Catalog.cheapest_decider(providers, ov)
  end
end
