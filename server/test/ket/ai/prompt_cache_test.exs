Code.require_file("../../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule Ket.AI.PromptCacheTest do
  # Prompt caching (04 §8, #77): marker translation, sticky keys and placement, cost, OpenRouter-shaped usage (whole
  # bodies and streams split anywhere), and the Gemini explicit cache manager against bench/mock-provider.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Ket.AI.Adapter.Google
  alias Ket.AI.Adapter.Google.CacheManager
  alias Ket.AI.{CacheReport, Cost, PromptCache, Provider, Redacted, Usage}
  alias Ket.AI.Router.Sticky

  @dir Path.expand("../../../../bench/fixtures/ai/stream", __DIR__)

  defp env, do: "env_" <> Integer.to_string(System.unique_integer([:positive]))

  defp provider(type, id, settings \\ %{}, base \\ "http://x") do
    %Provider{
      id: id,
      org_id: "org_1",
      owner: :org,
      slug: id,
      name: id,
      api_type: type,
      base_url: base,
      api_key: Redacted.wrap("k"),
      settings: settings
    }
  end

  defp target(id, weight \\ 1, settings \\ %{}),
    do: %{provider: provider(:openai, id, settings), upstream_model: "m", weight: weight}

  # --- markers ----------------------------------------------------------------------------------------------------

  @oa %{
    "model" => "x",
    "messages" => [
      %{
        "role" => "system",
        "content" => [
          %{"type" => "text", "text" => "sys", "cache_control" => %{"type" => "ephemeral"}}
        ]
      },
      %{
        "role" => "user",
        "content" => [
          %{
            "type" => "text",
            "text" => "doc",
            "cache_control" => %{"type" => "ephemeral", "ttl" => "1h"}
          }
        ]
      },
      %{"role" => "user", "content" => "plain"}
    ]
  }

  test "openai targets: content-part cache_control removed, or a breakpoint for explicit models" do
    assert PromptCache.markers?(JSON.encode!(@oa))
    refute PromptCache.markers?(~s({"messages":[]}))

    stripped = PromptCache.for_openai(Map.put(@oa, "cache_control", %{}), false)
    refute JSON.encode!(stripped) =~ "cache_control"
    assert PromptCache.count(stripped) == 0

    explicit = PromptCache.for_openai(@oa, true)
    [sys, doc, _] = explicit["messages"]
    assert [%{"prompt_cache_breakpoint" => %{"ttl" => "30m"}}] = sys["content"]
    assert [%{"prompt_cache_breakpoint" => %{"ttl" => "12h"}}] = doc["content"]
    refute JSON.encode!(explicit) =~ "cache_control"
  end

  test "to_anthropic maps breakpoints and TTLs, drops OA-only fields and keeps the last 4" do
    body =
      @oa
      |> Map.put("prompt_cache_key", "k")
      |> Map.put("prompt_cache_options", %{"ttl" => "12h"})
      |> update_in(["messages"], fn msgs ->
        msgs ++
          for i <- 1..4 do
            %{
              "role" => "user",
              "content" => [
                %{"type" => "text", "text" => "t#{i}", "prompt_cache_breakpoint" => %{}}
              ]
            }
          end
      end)

    assert PromptCache.count(body) == 6
    {an, [warning]} = PromptCache.to_anthropic(body)
    assert warning =~ "kept the last 4"
    refute Map.has_key?(an, "prompt_cache_key") or Map.has_key?(an, "prompt_cache_options")
    assert PromptCache.count(an) == 4
    [sys, doc, _ | rest] = an["messages"]
    refute Map.has_key?(hd(sys["content"]), "cache_control")
    refute Map.has_key?(hd(doc["content"]), "cache_control")
    # the default TTL of prompt_cache_options (12h → 1h) applies to breakpoints without one
    assert Enum.all?(
             rest,
             &(hd(&1["content"])["cache_control"] == %{"type" => "ephemeral", "ttl" => "1h"})
           )

    {an, []} = PromptCache.to_anthropic(@oa)
    [sys, doc, _] = an["messages"]
    assert hd(sys["content"])["cache_control"] == %{"type" => "ephemeral"}
    assert hd(doc["content"])["cache_control"] == %{"type" => "ephemeral", "ttl" => "1h"}
  end

  test "strip, last_marker and Gemini cachedContent refs" do
    assert PromptCache.count(PromptCache.strip(@oa)) == 0
    assert PromptCache.last_marker(@oa) == 1
    assert PromptCache.last_marker(%{"messages" => []}) == nil

    assert PromptCache.last_marker(%{"input" => [%{"content" => [%{"cache_control" => %{}}]}]}) ==
             0

    assert {:error, %{code: :unsupported_feature}} =
             PromptCache.reject_cached_content(~s({"cachedContent":"c/1"}), :an_msg)

    assert :ok = PromptCache.reject_cached_content(%{"cachedContent" => "c/1"}, :gm_gen)
    assert :ok = PromptCache.reject_cached_content(%{"contents" => []}, :oa_chat)

    assert {"30m", "12h", nil, "1h"} ==
             {PromptCache.oa_ttl(nil), PromptCache.oa_ttl("1h"), PromptCache.an_ttl("30m"),
              PromptCache.an_ttl("12h")}
  end

  # --- sticky -----------------------------------------------------------------------------------------------------

  test "sticky key: session_id > x-session-id > ket-conversation-id, then the first-messages hash" do
    body = %{"messages" => [%{"role" => "user", "content" => "hi"}]}

    assert {:explicit, "s1"} =
             Sticky.key(:oa_chat, Map.put(body, "session_id", "s1"), [{"x-session-id", "h"}])

    assert {:explicit, "h"} =
             Sticky.key(:oa_chat, body, [{"x-session-id", "h"}, {"ket-conversation-id", "c"}])

    assert {:explicit, "c"} = Sticky.key(:oa_chat, body, [{"ket-conversation-id", "c"}])
    long = String.duplicate("x", 257)
    assert {:hash, _} = Sticky.key(:oa_chat, Map.put(body, "session_id", long), [])

    # key order in a message does not matter; later messages do not change the key
    a = %{
      "messages" => [
        %{"role" => "system", "content" => "s"},
        %{"role" => "user", "content" => "u"}
      ]
    }

    b = %{
      "messages" => [
        %{"content" => "s", "role" => "system"},
        %{"content" => "u", "role" => "user"},
        %{"role" => "assistant", "content" => "later"}
      ]
    }

    assert Sticky.key(:oa_chat, a, []) == Sticky.key(:oa_chat, b, [])
    refute Sticky.key(:oa_chat, a, []) == Sticky.key(:oa_chat, body, [])

    an = %{"system" => "s", "messages" => [%{"role" => "user", "content" => "u"}]}
    assert {:hash, _} = Sticky.key(:an_msg, an, [])
    assert {:hash, _} = Sticky.key(:oa_resp, %{"instructions" => "s", "input" => "u"}, [])
    assert {:cache_key, "pk"} = Sticky.key(:oa_chat, %{"prompt_cache_key" => "pk"}, [])
    assert Sticky.key(:gm_gen, nil, []) == nil
    assert {:explicit, "g"} = Sticky.key(:gm_gen, nil, [{"x-session-id", "g"}])
  end

  test "rendezvous placement is deterministic, follows weights and moves only a removed target's keys" do
    ts = [target("prv_a"), target("prv_b"), target("prv_c")]
    keys = for i <- 1..600, do: "k#{i}"
    picks = Map.new(keys, &{&1, Sticky.pick(ts, &1).provider.id})

    assert picks == Map.new(keys, &{&1, Sticky.pick(Enum.reverse(ts), &1).provider.id})
    counts = picks |> Map.values() |> Enum.frequencies()
    assert Enum.all?(counts, fn {_, n} -> n in 120..280 end)

    without_c = Enum.take(ts, 2)

    for {k, id} <- picks, id != "prv_c", do: assert(Sticky.pick(without_c, k).provider.id == id)

    heavy = [target("prv_a", 9), target("prv_b", 1)]
    heavy_a = Enum.count(keys, &(Sticky.pick(heavy, &1).provider.id == "prv_a"))
    assert heavy_a > 480
    assert Sticky.pick([], "k") == nil
  end

  test "activation, eligibility and the unhealthy fall-through" do
    e = env()
    ts = [target("prv_a"), target("prv_b")]
    hash = {:hash, "h-#{e}"}

    # a derived key is sticky only after a cache hit
    assert {^ts, %{sticky: false}} = Sticky.order(ts, e, hash)
    Sticky.warm(e, hash)
    assert {[first | _], %{sticky: true}} = Sticky.order(ts, e, hash)
    assert first == Sticky.pick(ts, "h-#{e}")

    # explicit keys from the first request; an explicit route disables stickiness
    assert {_, %{sticky: true}} = Sticky.order(ts, e, {:explicit, "s"})
    assert {^ts, %{sticky: false}} = Sticky.order(ts, e, {:explicit, "s"}, route_pinned: true)
    assert {^ts, %{sticky: false}} = Sticky.order(ts, e, {:explicit, "s"}, alias_sticky: false)
    assert {^ts, %{sticky: false}} = Sticky.order(ts, e, nil)

    assert {^ts, %{sticky: false, cache_reset_reason: "sticky_unhealthy"}} =
             Sticky.order(ts, e, {:explicit, "s"}, healthy?: fn _ -> false end)

    # cache reads must be cheaper than input
    dear = %{"prices" => %{"m" => %{"price_input" => 10, "price_cache_read" => 10}}}
    cheap = %{"prices" => %{"*" => %{"price_input" => 10, "price_cache_read" => 1}}}
    refute Sticky.eligible?(target("prv_d", 1, dear))
    assert Sticky.eligible?(target("prv_c", 1, cheap))
    refute Sticky.eligible?(%{provider: provider(:custom, "prv_x"), upstream_model: "m"})
  end

  test "cache keys (owner item 3i): ket-cache-key, prompt_cache_key and the first Anthropic breakpoint outrank the history hash" do
    chat = %{"messages" => [%{"role" => "user", "content" => "u"}], "prompt_cache_key" => "pk"}
    assert {:cache_key, "ck"} = Sticky.key(:oa_chat, chat, [{"ket-cache-key", "ck"}])
    assert {:cache_key, "pk"} = Sticky.key(:oa_chat, chat, [])

    assert {:explicit, "s"} =
             Sticky.key(:oa_chat, chat, [{"x-session-id", "s"}, {"ket-cache-key", "ck"}])

    sys = [
      %{"type" => "text", "text" => "long rules", "cache_control" => %{"type" => "ephemeral"}}
    ]

    a = %{"system" => sys, "messages" => [%{"role" => "user", "content" => "one"}]}
    b = %{"system" => sys, "messages" => [%{"role" => "user", "content" => "two"}]}
    # two conversations sharing the cached system prompt get one key, so they land on one target
    assert {:cache_key, k} = Sticky.key(:an_msg, a, [])
    assert Sticky.key(:an_msg, b, []) == {:cache_key, k}
    # without a marker the history hash decides as before
    assert {:hash, h} = Sticky.key(:an_msg, %{a | "system" => "long rules"}, [])

    # a marker only on the latest turn moves every turn: the history hash stays the key
    marked = fn text ->
      %{"type" => "text", "text" => text, "cache_control" => %{"type" => "ephemeral"}}
    end

    t1 = %{
      "system" => "long rules",
      "messages" => [%{"role" => "user", "content" => [marked.("one")]}]
    }

    assert {:hash, _} = Sticky.key(:an_msg, t1, [])

    t2 = %{
      "system" => "long rules",
      "messages" => [
        %{"role" => "user", "content" => "one"},
        %{"role" => "assistant", "content" => "yo"},
        %{"role" => "user", "content" => [marked.("more")]}
      ]
    }

    assert {:hash, ^h} = Sticky.key(:an_msg, t2, [])
  end

  test "a continuing conversation goes to its previous target, cold, unless it is unhealthy or not a candidate" do
    e = env()
    ts = [target("prv_a"), target("prv_b")]
    b = Enum.at(ts, 1)

    # no warm-up needed and no session key: the previous target comes first
    assert {[^b, _], %{sticky: true}} = Sticky.order(ts, e, {:hash, "cold"}, last: {"prv_b", "m"})
    assert {[^b, _], %{sticky: true}} = Sticky.order(ts, e, nil, last: {"prv_b", "m"})

    assert {^ts, %{sticky: false, cache_reset_reason: "sticky_unhealthy"}} =
             Sticky.order(ts, e, nil, last: {"prv_b", "m"}, healthy?: &(&1 != b))

    # gone from the candidates (an override moved the conversation) or pinned by the request: normal order
    assert {^ts, %{sticky: false}} = Sticky.order(ts, e, nil, last: {"prv_z", "m"})

    assert {^ts, %{sticky: false}} =
             Sticky.order(ts, e, nil, last: {"prv_b", "m"}, route_pinned: true)

    # an alias with sticky routing off
    off = Enum.map(ts, &Map.put(&1, :mapping, %{sticky: false}))
    assert {^off, %{sticky: false}} = Sticky.order(off, e, nil, last: {"prv_b", "m"})
  end

  test "auto prompt_cache_key: stable 32 chars per env and key, shards from the previous minute's rate" do
    e = env()
    k = Sticky.prompt_cache_key(e, {:hash, "x"}, "c1")
    assert byte_size(k) == 32 and k =~ ~r/\A[a-z2-7]+\z/
    refute Sticky.prompt_cache_key(env(), {:hash, "x"}, "c1") == k
    assert Sticky.prompt_cache_key(e, nil, "c1") == nil

    # a busy current minute does not flap the key: the shard count is the previous minute's (a minute rollover
    # mid-test may add one change)
    keys = for _ <- 1..40, do: Sticky.prompt_cache_key(e, {:hash, "x"}, "c1")
    assert hd(keys) == k and length(Enum.uniq(keys)) <= 2

    # 40 requests in the previous minute: 3 shards; seeding two minutes survives one rollover
    e2 = env()
    m = div(System.system_time(:second), 60)
    for min <- [m - 1, m], do: Cachex.put(PromptCache.rpm_cache(), {:rpm, e2, "y", min}, 40)

    same = for _ <- 1..20, uniq: true, do: Sticky.prompt_cache_key(e2, {:hash, "y"}, "c1")
    assert length(same) <= 2 and Enum.all?(same, &(&1 =~ ~r/\A[a-z2-7]{32}-\d+\z/))

    spread = for _ <- 1..60, uniq: true, do: Sticky.prompt_cache_key(e2, {:hash, "y"}, nil)
    assert length(spread) > 1 and Enum.all?(spread, &(&1 =~ ~r/\A[a-z2-7]{32}-\d+\z/))

    # an explicit key is one session: never sharded
    assert [x] = Enum.uniq(for _ <- 1..5, do: Sticky.prompt_cache_key(e2, {:explicit, "y"}, nil))
    assert byte_size(x) == 32
  end

  test "auto prompt_cache_key goes to OpenRouter and api.openai.com unless the provider says otherwise" do
    assert Sticky.auto_key?(provider(:openrouter, "p"))
    assert Sticky.auto_key?(provider(:openai, "p", %{}, "https://api.openai.com/v1"))
    refute Sticky.auto_key?(provider(:openai, "p", %{}, "https://api.mistral.ai/v1"))
    assert Sticky.auto_key?(provider(:openai, "p", %{"prompt_cache_key" => true}, "https://x"))
    refute Sticky.auto_key?(provider(:openrouter, "p", %{"prompt_cache_key" => false}))
  end

  # --- cost and reporting -----------------------------------------------------------------------------------------

  @prices %{
    "price_input" => 1_000_000,
    "price_cache_read" => 100_000,
    "price_output" => 4_000_000
  }

  test "cost: cache reads and writes against the uncached price, upstream cost wins" do
    u = %{
      Usage.normalize(:an_msg, %{})
      | input: 100,
        cache_read: 1000,
        cache_write_5m: 200,
        output: 10
    }

    # 100 + 1000×0.1 + 200×1 (write falls back to input) + 10×4 = 440; uncached 1300 + 40
    assert %{cost_micros: 440, uncached_cost_micros: 1340, cache_savings_micros: 900} =
             Cost.compute(u, @prices, :an_msg)

    gm = %{u | cache_read: 0, cache_write_5m: 0, reasoning: 5}
    assert %{cost_micros: 160} = Cost.compute(gm, @prices, :gm_gen)
    assert %{cost_micros: 140} = Cost.compute(gm, @prices, :oa_chat)

    up = %{u | upstream_cost_micros: 7}
    assert %{cost_micros: 7, cache_savings_micros: 1333} = Cost.compute(up, @prices, :oa_chat)
    assert %{cost_micros: 7, uncached_cost_micros: nil} = Cost.compute(up, nil, :oa_chat)
    assert %{cost_micros: nil} = Cost.compute(u, nil, :oa_chat)

    # OpenRouter BYOK: the fee plus the provider's inference cost; Ket's own report (equal fields) is not summed
    byok = %{
      "is_byok" => true,
      "cost" => 0.01,
      "cost_details" => %{"upstream_inference_cost" => 0.2}
    }

    assert %{upstream_cost_micros: 210_000} = Usage.normalize(:oa_chat, byok)
    own = %{byok | "cost" => 0.2}
    assert %{upstream_cost_micros: 200_000} = Usage.normalize(:oa_chat, own)

    assert %{upstream_cost_micros: 10_000} =
             Usage.normalize(:oa_resp, %{byok | "is_byok" => false})

    # a partial price entry gives no cost; a tiny nonzero cost is at least 1 micro
    assert %{cost_micros: nil} = Cost.compute(u, %{"price_output" => 4_000_000}, :oa_chat)
    tiny = %{Usage.normalize(:oa_chat, %{}) | input: 1}
    assert %{cost_micros: 1} = Cost.compute(tiny, %{@prices | "price_input" => 100}, :oa_chat)
    assert %{cost_micros: 0} = Cost.compute(Usage.normalize(:oa_chat, %{}), @prices, :oa_chat)

    assert Cost.prices(provider(:openai, "p", %{"prices" => %{"*" => @prices}}), "any") == @prices
    assert Cost.price_errors(:settings, %{"m" => %{"price_input" => 1}}) == []
    assert [_] = Cost.price_errors(:settings, %{"m" => %{"price_bogus" => 1}})
    assert [_] = Cost.price_errors(:settings, %{"m" => %{"price_input" => -1}})
  end

  test "OA bodies get OpenRouter-shaped usage in place; other bytes unchanged" do
    body =
      ~s({"id":"c","choices":[{"message":{"content":"\\"usage\\":{x"}}],"usage":{"prompt_tokens":1100,) <>
        ~s("completion_tokens":10,"prompt_tokens_details":{"cached_tokens":1000}},"tail":1})

    out = CacheReport.body(:oa_chat, body, @prices)

    assert String.starts_with?(
             out,
             ~s({"id":"c","choices":[{"message":{"content":"\\"usage\\":{x"}}],"usage":{)
           )

    assert String.ends_with?(out, ~s(,"tail":1}))

    assert %{
             "usage" => %{
               "prompt_tokens" => 1100,
               "prompt_tokens_details" => %{
                 "cached_tokens" => 1000,
                 "cache_write_tokens" => 0,
                 "audio_tokens" => 0
               },
               "completion_tokens_details" => %{"reasoning_tokens" => 0},
               "is_byok" => true,
               "cost" => cost,
               "cost_details" => %{"upstream_inference_cost" => cost},
               "cache_discount" => discount
             }
           } = JSON.decode!(out)

    assert_in_delta cost, 0.00024, 1.0e-12
    assert_in_delta discount, 0.0009, 1.0e-12

    # no prices: token fields only; OpenRouter's own cost is kept
    assert %{"usage" => u} = JSON.decode!(CacheReport.body(:oa_chat, body, nil))
    refute Map.has_key?(u, "cost")

    or_body =
      ~s({"usage":{"prompt_tokens":5,"completion_tokens":1,"cost":0.5,"cache_discount":0.1}})

    assert %{"usage" => %{"cost" => 0.5, "cache_discount" => 0.1}} =
             JSON.decode!(CacheReport.body(:oa_chat, or_body, nil))

    resp =
      ~s({"object":"response","usage":{"input_tokens":50,"output_tokens":2,"input_tokens_details":{"cached_tokens":40}}})

    assert %{
             "usage" => %{
               "input_tokens_details" => %{"cached_tokens" => 40, "cache_write_tokens" => 0}
             }
           } =
             JSON.decode!(CacheReport.body(:oa_resp, resp, @prices))

    an = ~s({"usage":{"input_tokens":1}})
    assert CacheReport.body(:an_msg, an, @prices) == an
    assert CacheReport.body(:oa_chat, ~s({"x":1}), @prices) == ~s({"x":1})

    u =
      Usage.normalize(:an_msg, %{
        "input_tokens" => 1,
        "cache_read_input_tokens" => 9,
        "cache_creation_input_tokens" => 3
      })

    assert [
             {"ket-cost-micros", _},
             {"ket-cache-read-tokens", "9"},
             {"ket-cache-write-tokens", "3"}
           ] =
             CacheReport.headers(u, Cost.compute(u, @prices, :an_msg))

    assert CacheReport.headers(nil, Cost.compute(nil, nil, :an_msg)) == []
  end

  defp report(format, chunks) do
    {out, s} =
      Enum.reduce(chunks, {[], CacheReport.Stream.new(format, @prices)}, fn c, {acc, s} ->
        {o, s} = CacheReport.Stream.feed(s, c)
        {[acc | o], s}
      end)

    IO.iodata_to_binary([out | CacheReport.Stream.flush(s)])
  end

  defp splits(bin, cuts) do
    cuts = cuts |> Enum.map(&min(&1, byte_size(bin))) |> Enum.uniq() |> Enum.sort()

    {parts, last} =
      Enum.reduce(cuts, {[], 0}, fn c, {acc, from} ->
        {[binary_part(bin, from, c - from) | acc], c}
      end)

    Enum.reverse([binary_part(bin, last, byte_size(bin) - last) | parts])
  end

  for format <- [:oa_chat, :oa_resp] do
    @format format

    property "#{format}: the stream's usage chunk is rewritten the same for any split, other lines unchanged" do
      bin = File.read!(Path.join(@dir, "#{@format}.sse"))
      whole = report(@format, [bin])
      assert whole =~ ~s("is_byok":true)
      assert whole =~ ~s("cache_write_tokens":0)

      changed = String.split(bin, "\n") -- String.split(whole, "\n")
      assert [line] = changed
      assert line =~ ~s("usage":{)

      check all(cuts <- list_of(integer(0..byte_size(bin)), max_length: 12)) do
        assert report(@format, splits(bin, cuts)) == whole
      end
    end
  end

  test "streams of other formats are not rewritten" do
    assert CacheReport.Stream.new(:an_msg, @prices) == nil
    assert {"x", nil} = CacheReport.Stream.feed(nil, "x")
  end

  # --- Gemini explicit cache --------------------------------------------------------------------------------------

  describe "Gemini CacheManager" do
    setup do
      previous = Application.get_env(:ket, Ket.AI)
      Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"])

      on_exit(fn ->
        if previous,
          do: Application.put_env(:ket, Ket.AI, previous),
          else: Application.delete_env(:ket, Ket.AI)
      end)

      mock = start_supervised!({KetMock.Provider, notify: self()})
      base = "http://127.0.0.1:#{KetMock.Provider.port(mock)}"
      id = "prv_g#{System.unique_integer([:positive])}"

      p =
        provider(
          :google,
          id,
          %{"explicit_cache_models" => ["gemini-2.5"], "cache_min_tokens" => 5},
          base
        )

      %{p: p}
    end

    test "creates the cache once, then references it; small or non-explicit prefixes are left alone",
         %{p: p} do
      body = %{
        "systemInstruction" => %{"parts" => [%{"text" => String.duplicate("long system ", 20)}]},
        "tools" => [%{"functionDeclarations" => []}],
        "contents" => [
          %{"role" => "user", "parts" => [%{"text" => "doc"}]},
          %{"role" => "user", "parts" => [%{"text" => "question"}]}
        ]
      }

      {out, :created} = CacheManager.apply(p, "gemini-2.5-flash", body, 1)
      assert_receive {:mock_request, %{path: "/v1beta/cachedContents", body: sent}}

      assert %{"model" => "models/gemini-2.5-flash", "ttl" => "300s", "contents" => [_]} =
               JSON.decode!(sent)

      assert %{"cachedContent" => "cachedContents/mock-" <> _ = name, "contents" => [q]} = out
      assert q["parts"] == [%{"text" => "question"}]
      refute Map.has_key?(out, "systemInstruction") or Map.has_key?(out, "tools")

      assert {%{"cachedContent" => ^name}, :hit} =
               CacheManager.apply(p, "gemini-2.5-flash", body, 1)

      refute_received {:mock_request, _}

      assert {^body, :off} = CacheManager.apply(p, "gemini-1.5", body, 1)
      assert {^body, :off} = CacheManager.apply(p, "gemini-2.5-flash", body, 0)
      big = %{p | settings: Map.put(p.settings, "cache_min_tokens", 100_000)}
      assert {^body, :too_small} = CacheManager.apply(big, "gemini-2.5-pro", body, 1)

      down = %{p | id: p.id <> "x", base_url: "http://127.0.0.1:1"}
      assert {^body, :failed} = CacheManager.apply(down, "gemini-2.5-flash", body, 1)

      assert %{mode: :explicit, cache_min_tokens: 5} =
               Google.cache_profile(p, "gemini-2.5-flash")
    end
  end
end
