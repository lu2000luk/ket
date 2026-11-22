defmodule Ket.AI.SatisfactionTest do
  # The pure parts of satisfaction estimation (04 §13): follow-up detection on the request path, SDK signals and
  # labels, heuristic-1 scoring, option mapping, the estimate stages, and the estimator evaluated against the
  # labelled fixture bench/fixtures/ai/satisfaction_labelled.json (generator next to it): heuristic-1 ranks it, the
  # learned model trained on the older 76 days passes the promotion gate on the last 14.
  use ExUnit.Case, async: true

  alias Ket.AI.Satisfaction, as: S
  alias Ket.AI.Satisfaction.{Estimator, Learn}

  @fixture Path.expand("../../../../bench/fixtures/ai/satisfaction_labelled.json", __DIR__)

  @fresh %{state: "new", entry: %{turns: 0, messages: 0, last_seen_ms: 0}}

  # the conversation after a previous request `prev_msgs` (nil: no hashes kept)
  defp conv(prev_msgs, now \\ 1_000_000) do
    changes = if prev_msgs, do: S.followup(req(prev_msgs), @fresh).changes, else: %{}

    %{
      state: "ok",
      entry:
        Map.merge(
          %{turns: 1, messages: 0, last_message_id: "msg_prev", last_seen_ms: now - 5_000},
          changes
        )
    }
  end

  defp req(msgs), do: %{body: %{"messages" => msgs}}
  defp u(t), do: %{"role" => "user", "content" => t}
  defp a(t), do: %{"role" => "assistant", "content" => t}

  describe "follow-up (the next request of the conversation)" do
    test "a new conversation has nothing to say about a previous message, but keeps the hash" do
      assert %{features: nil, changes: %{last_user_hash: <<_::64>>}, texts: nil} =
               S.followup(req([u("hi")]), @fresh)

      assert S.followup(req([]), conv(nil)) == nil
      assert S.followup(%{body: nil}, conv(nil)) == nil
      assert S.followup(req([u("hi")]), nil) == nil
    end

    test "the same messages again are a regenerate, the same prefix with another last message an edit" do
      msgs = [u("how do I sort a list"), a("use sort"), u("in python")]

      assert %{features: %{"srv_regenerate" => 1, "followed" => 1, "gap_ms" => 5_000}} =
               S.followup(req(msgs), conv(msgs), 1_000_000)

      edited = List.replace_at(msgs, 2, u("in elixir"))

      assert %{features: %{"srv_edit" => 1} = f} =
               S.followup(req(edited), conv(msgs))

      refute Map.has_key?(f, "srv_regenerate")
    end

    test "a plain follow-up: rephrase similarity, negativity and gratitude lexicons, the judge's texts" do
      msgs = [
        u("how do I sort a list in python"),
        a("use sorted()"),
        u("how do I sort a list in python?")
      ]

      assert %{features: f, texts: {"how do I sort a list in python", "use sorted()", _}} =
               S.followup(req(msgs), conv([u("how do I sort a list in python")]))

      assert f["similarity"] >= 0.6 and f["negativity"] == 0 and f["gratitude"] == 0
      assert S.inputs(Map.merge(f, %{"out_tokens" => 10}))["rephrase"] == 1

      neg = [u("sort"), a("x"), u("No, that's not what I asked. Still wrong.")]

      assert %{features: %{"negativity" => 1, "gratitude" => 0}} =
               S.followup(req(neg), conv([u("sort")]))

      thanks = [u("sort"), a("x"), u("Perfect, thank you!")]

      assert %{features: %{"negativity" => 0, "gratitude" => 1}} =
               S.followup(req(thanks), conv([u("sort")]))

      # words inside words do not count
      plain = [u("sort"), a("x"), u("now sort the notes")]
      assert %{features: %{"negativity" => 0}} = S.followup(req(plain), conv([u("sort")]))
    end

    test "Anthropic content parts, Responses input and Gemini contents" do
      parts = [
        %{"role" => "user", "content" => [%{"type" => "text", "text" => "q"}]},
        a("x"),
        u("thanks")
      ]

      assert %{features: %{"gratitude" => 1}} = S.followup(req(parts), conv([u("q")]))

      resp = %{body: %{"input" => [u("q"), a("x"), u("great")]}}
      assert %{features: %{"gratitude" => 1}} = S.followup(resp, conv([u("q")]))

      gem = %{
        body: %{
          "contents" => [
            %{"role" => "user", "parts" => [%{"text" => "q"}]},
            %{"role" => "model", "parts" => [%{"text" => "x"}]},
            %{"parts" => [%{"text" => "wrong"}]}
          ]
        }
      }

      assert %{features: %{"negativity" => 1}, texts: {"q", "x", "wrong"}} =
               S.followup(gem, conv([u("q")]))
    end

    test "stateless and windowed requests are plain follow-ups; a tool loop step is a continuation" do
      # Responses with only the new message (previous_response_id / server-side memory)
      one = %{body: %{"input" => "how do I sort"}}
      two = %{body: %{"input" => "and in reverse?"}}
      c0 = conv(nil)
      c1 = %{c0 | entry: Map.merge(c0.entry, S.followup(one, @fresh).changes)}
      assert %{features: f} = S.followup(two, c1)
      refute Map.has_key?(f, "srv_edit") or Map.has_key?(f, "srv_regenerate")
      assert %{features: %{"srv_regenerate" => 1}} = S.followup(one, c1)

      # a sliding window of two messages
      w1 = [u("a question"), a("an answer")] ++ [u("q2")]
      w2 = [a("an answer"), u("q2"), a("x")] ++ [u("q3")]
      assert %{features: f} = S.followup(req(w2), conv(w1))
      refute Map.has_key?(f, "srv_edit") or Map.has_key?(f, "srv_regenerate")

      # OpenAI tool loop: the same last user message, a tool result after it
      p = [u("fix this error, still broken")]

      tool =
        p ++
          [%{"role" => "assistant", "tool_calls" => []}, %{"role" => "tool", "content" => "ok"}]

      assert %{features: nil, texts: nil, changes: %{}} = S.followup(req(tool), conv(p))

      # Anthropic: the tool result is a user turn without text
      res = %{"role" => "user", "content" => [%{"type" => "tool_result", "content" => "ok"}]}
      atool = p ++ [a("calling"), res]
      assert %{features: nil} = S.followup(req(atool), conv(p))

      # the same text as a new turn is a follow-up, not a continuation
      again = p ++ [a("done"), u("fix this error, still broken")]
      assert %{features: %{"negativity" => 1}} = S.followup(req(again), conv(p))
    end

    test "a long multibyte message cut at any offset never raises" do
      for pad <- 0..12, ch <- ["日", "ไ", "😀", "é"] do
        long = String.duplicate("a", pad) <> String.duplicate(ch, 600)
        msgs = [u("q"), a("x"), u(long)]

        assert %{features: %{"followed" => 1}, changes: %{}} =
                 S.followup(req(msgs), conv([u("q")]))
      end
    end

    test "trigram Jaccard" do
      assert S.jaccard("abc", "abc") == 1.0
      assert S.jaccard("abcdef", "uvwxyz") == 0.0
      assert S.jaccard("Hello  World", "hello world") == 1.0
    end
  end

  describe "signals, labels and scoring" do
    test "server features normalize every format's finish reasons" do
      assert %{"finish_length" => 1, "finish_filter" => 0} =
               S.server_features(%{finish_reason: "max_tokens"})

      assert %{"finish_filter" => 1} = S.server_features(%{finish_reason: "SAFETY"})
      assert %{"aborted" => 1} = S.server_features(%{status: :client_aborted})
      assert %{"slow" => 1} = S.server_features(%{ttft_ms: 9_000, ewma_ms: 1_000})
      assert %{"slow" => 0} = S.server_features(%{ttft_ms: 1_500, ewma_ms: 500})
    end

    test "SDK signals count and the newest explicit label wins" do
      sig = [
        %{"signal" => "copy", "ts" => 1},
        %{"signal" => "dwell", "ms" => 2_000, "ts" => 2},
        %{"signal" => "dwell", "ms" => 3_000, "ts" => 3},
        %{"signal" => "thumbs", "value" => "down", "ts" => 4},
        %{"signal" => "rating", "value" => 4.0, "ts" => 5}
      ]

      assert {%{"copy" => 1, "dwell_ms" => 5_000}, 0.75} = S.sdk(sig)
      assert S.label(%{"signal" => "sentiment", "value" => "neutral"}, S.default_options()) == 0.5
      assert S.label(%{"signal" => "sentiment", "value" => "gone"}, S.default_options()) == nil
      assert S.label(%{"signal" => "rating", "value" => 9}, []) == 0.9
      # not a number is no label (not the worst one)
      assert S.label(%{"signal" => "rating", "value" => "great"}, []) == nil
      assert S.label(%{"signal" => "rating", "value" => ""}, []) == nil
      assert S.label(%{"signal" => "rating", "value" => "4"}, []) == 0.75
    end

    test "hostile dwell values are bounded per signal" do
      huge = for _ <- 1..3, do: %{"signal" => "dwell", "ms" => 1.7e308}
      assert {%{"dwell_ms" => 10_800_000}, nil} = S.sdk(huge)
      assert {%{"dwell_ms" => 0}, nil} = S.sdk([%{"signal" => "dwell", "ms" => -5.0e9}])
    end

    test "heuristic-1: direction, confidence grows with agreeing signals, top factors" do
      h = S.heuristic()
      none = S.score(h, %{})
      happy = S.score(h, %{"copy" => 1, "gratitude" => 1, "followed" => 1, "dwell_ms" => 10_000})

      sad =
        S.score(h, %{"regenerate" => 1, "negativity" => 1, "followed" => 1, "gap_ms" => 1_000})

      mixed = S.score(h, %{"copy" => 1, "regenerate" => 1})

      assert happy.score > none.score and sad.score < 0.5
      assert none.confidence == 0.0
      assert happy.confidence > 0.7 and happy.confidence > mixed.confidence
      assert Map.keys(sad.top_factors) |> Enum.sort() == ~w(negativity quick_negative regenerate)
      assert sad.top_factors["regenerate"] == -2.0
    end

    test "the score maps to the nearest configured option and the 1..5 view" do
      o = S.default_options()
      assert S.predicted_value(o, 0.9) == "positive"
      assert S.predicted_value(o, 0.25) == "negative"
      assert S.predicted_value(o, 0.6) == "neutral"

      custom = [%{"value" => "meh", "score" => 0.4}, %{"value" => "wow", "score" => 0.9}]
      assert S.predicted_value(custom, 0.64) == "meh"
      assert S.predicted_value(custom, 0.7) == "wow"
      assert {S.rating(0.0), S.rating(0.5), S.rating(1.0)} == {1, 3, 5}
    end
  end

  describe "estimate stages" do
    defp prev(extra \\ %{}),
      do:
        Map.merge(
          %{
            env_id: "env_x",
            project_id: nil,
            message_id: "msg_1",
            conversation_id: "cnv_1",
            user_id: nil,
            alias_id: nil,
            upstream_model: "m",
            ts: 1_000,
            msg_ts: 1_000,
            stage: "provisional",
            model_version: "heuristic-1",
            features: %{"finish_length" => 0, "out_tokens" => 100},
            judge: 0,
            updates: 0
          },
          extra
        )

    @o [model: S.heuristic()]

    test "provisional → final with the follow-up and signals; nothing new → skipped" do
      item = %{
        "id" => "msg_1",
        "followup" => %{"followed" => 1, "negativity" => 1, "gap_ms" => 3_000}
      }

      sig = [
        %{"signal" => "regenerate", "received" => 1_500},
        %{"signal" => "thumbs", "value" => "down"}
      ]

      row = Estimator.next(prev(), item, sig, S.default_options(), 2_000, @o)

      assert %{stage: "final", label: +0.0, label_weight: 1.0, explicit_rating: 1, updates: 0} =
               row

      assert row.features["regenerate"] == 1 and row.features["negativity"] == 1
      assert row.predicted_value == "negative" and row.ts == 2_000

      assert Estimator.next(row, %{"id" => "msg_1"}, sig, S.default_options(), 3_000, @o) == nil
    end

    test "late signals update at most 3 times; a time close marks the message ended" do
      final = prev(%{stage: "final", ts: 5_000})
      late = [%{"signal" => "copy", "received" => 6_000}]

      assert %{stage: "updated", updates: 1} =
               Estimator.next(final, %{"id" => "msg_1"}, late, S.default_options(), 7_000, @o)

      assert Estimator.next(
               %{final | updates: 3},
               %{"id" => "msg_1"},
               late,
               S.default_options(),
               7_000,
               @o
             ) ==
               nil

      ended =
        Estimator.next(
          prev(),
          %{"id" => "msg_1", "ended" => true},
          [],
          S.default_options(),
          2_000,
          @o
        )

      assert ended.features["ended"] == 1 and ended.label == nil
    end

    test "the judge's answer is a feature and a weak label" do
      row =
        Estimator.next(
          prev(),
          %{"id" => "msg_1", "judge" => 5},
          [],
          S.default_options(),
          2_000,
          @o
        )

      assert %{judge: 5, label: 1.0, label_weight: 0.3, explicit_rating: nil} = row
      assert row.top_factors["judge"] == 2.0
    end

    test "only an unmapped ket.judge falls back to the cheapest model" do
      # a provider value the catalog fallback cannot read: reaching the fallback raises
      bogus = %{"x" => %{id: "prv_other"}}
      down = %{slug: "ket.judge", mapping: %{targets: [%{"provider_id" => "prv_gone"}]}}

      assert Ket.AI.Satisfaction.Judge.targets(%{
               aliases: %{"ket.judge" => down},
               providers: bogus,
               overrides: %{}
             }) == []

      assert Ket.AI.Satisfaction.Judge.targets(%{aliases: %{}, providers: %{}, overrides: %{}}) ==
               []

      assert_raise KeyError, fn ->
        Ket.AI.Satisfaction.Judge.targets(%{aliases: %{}, providers: bogus, overrides: %{}})
      end
    end
  end

  describe "learned model and evaluation" do
    test "solve, AUC with ties, ECE" do
      [x, y] = Learn.solve([[2.0, 1.0], [1.0, 3.0]], [3.0, 5.0])
      assert_in_delta x, 0.8, 1.0e-9
      assert_in_delta y, 1.4, 1.0e-9
      assert Learn.auc([0.1, 0.4, 0.4, 0.9], [0, 0, 1, 1]) == 0.875
      assert Learn.auc([0.5], [1]) == nil

      assert %{"ece" => +0.0, "brier" => +0.0, "coverage" => 1.0, "negative_precision" => 1.0} =
               Learn.metrics([
                 %{score: 0.0, label: 0.0, confidence: 1.0},
                 %{score: 1.0, label: 1.0, confidence: 1.0}
               ])
    end

    test "a judge-labelled row does not teach or score the judge input (no label leakage)" do
      rows =
        for i <- 1..200 do
          j = if rem(i, 2) == 0, do: 5, else: 1
          %{features: %{"judge" => j}, label: (j - 1) / 4, weight: 0.3}
        end

      preds = Learn.predict(%{"bias" => 0.0, "weights" => %{"judge" => 10.0}}, rows)
      assert Enum.all?(preds, &(&1.score == 0.5))
    end

    test "fit recovers the direction of separable signals" do
      rows =
        for i <- 1..400 do
          copy = rem(i, 2)
          %{inputs: %{"copy" => copy}, label: if(rem(i, 10) < 8, do: copy, else: 1 - copy) / 1}
        end

      m = Learn.fit(rows)
      assert m["weights"]["copy"] > 2.0 and m["bias"] < -1.0
      assert m["weights"]["regenerate"] == 0.0
    end

    test "the labelled fixture: heuristic-1 ranks it, the learned model passes the gate" do
      now = ~U[2026-03-01 00:00:00Z]

      rows =
        for m <- @fixture |> File.read!() |> JSON.decode!() |> Map.fetch!("messages") do
          s = m["server"]

          server =
            S.server_features(%{
              status: if(s["status"] == "client_aborted", do: :client_aborted, else: :ok),
              finish_reason: s["finish_reason"],
              out_tokens: s["out_tokens"]
            })

          {sdk, label} = S.sdk(m["signals"])

          features =
            server
            |> Map.put("slow", s["slow"])
            |> Map.merge(m["followup"] || %{"ended" => 1})
            |> Map.merge(sdk)

          %{
            features: features,
            label: label,
            weight: 1.0,
            msg_ts: DateTime.add(now, -m["days_ago"] * 86_400 + 3_600, :second)
          }
        end

      assert length(rows) == 2_400 and Enum.all?(rows, &is_float(&1.label))

      {train, holdout} = Learn.split(rows, DateTime.add(now, -14, :day))
      assert length(holdout) == 412

      heur = Learn.metrics(Learn.predict(S.heuristic(), holdout))
      assert heur["auc"] >= 0.8 and heur["spearman"] > 0.3 and heur["n"] == 412

      learned =
        Learn.fit(
          Enum.map(train, &%{inputs: S.inputs(&1.features), label: &1.label, weight: 1.0})
        )

      lm = Learn.metrics(Learn.predict(learned, holdout))

      assert lm["auc"] >= heur["auc"] - 0.01
      assert lm["ece"] <= 0.05
      assert Learn.gate(lm, heur) == {:ok, "promoted"}
      assert learned["weights"]["regenerate"] < -1.0 and learned["weights"]["copy"] > 0.5

      # the gate's refusals
      assert Learn.gate(%{lm | "ece" => 0.2}, heur) == {:error, "ece_above_0.05"}

      assert Learn.gate(%{lm | "auc" => heur["auc"] - 0.05}, heur) ==
               {:error, "auc_below_current"}

      assert Learn.gate(%{lm | "n" => 3}, heur) == {:error, "holdout_too_small"}
    end
  end
end
