defmodule Ket.Otel.Forward.PipelineTest do
  # #402 (21 §5.2): what a rule does to an item, over entries the receiver's own normalizer made: filters over every
  # variable, sampling by trace, the PII modes, attribute operations and the re-aggregation of metric points.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Ket.Compliance.PII
  alias Ket.Compliance.PII.Policy
  alias Ket.Otel.{Decode, Normalize, Settings}
  alias Ket.Otel.Forward.{Item, Pipeline, Rule}

  @policy %{Policy.default() | pepper: "test-pepper"}
  @t0 1_790_000_000_000_000_000

  defp entries(signal, req) do
    {:ok, msg} = Decode.decode(signal, :json, Jason.encode!(req))

    ctx = %{
      env_id: "env_01h455vb4pex5vsknk084sn02q",
      format: :json,
      verified: 1,
      policy: @policy,
      settings: Settings.defaults(),
      retention: %{otel: 14, otel_metrics: 90},
      now_ms: div(@t0, 1_000_000),
      forward: %{raw: true, via: []}
    }

    %{entries: entries, rejected: 0} = Normalize.run(signal, msg, ctx)
    entries
  end

  defp scoped(kind, list, items, resource) do
    %{
      "resource#{kind}" => [
        %{
          "resource" => %{"attributes" => Item.kv(resource)},
          "scope#{kind}" => [%{"scope" => %{"name" => "lib", "version" => "1"}, list => items}]
        }
      ]
    }
  end

  @resource %{"service.name" => "checkout", "host.name" => "web-1"}

  defp span(over \\ %{}) do
    Map.merge(
      %{
        "traceId" => "5b8efff798038103d269b633813fc60c",
        "spanId" => "eee19b7ec3c1b174",
        "name" => "GET /cart",
        "kind" => 2,
        "flags" => 1,
        "startTimeUnixNano" => Integer.to_string(@t0),
        "endTimeUnixNano" => Integer.to_string(@t0 + 250_000_000),
        "attributes" =>
          Item.kv(%{"http.route" => "/cart", "retries" => 2, "user" => %{"plan" => "pro"}}),
        "status" => %{"code" => 2, "message" => "declined"}
      },
      over
    )
  end

  defp log(over \\ %{}) do
    Map.merge(
      %{
        "timeUnixNano" => Integer.to_string(@t0),
        "severityNumber" => 13,
        "severityText" => "WARN",
        "body" => %{"stringValue" => "slow cart"},
        "eventName" => "cart.slow",
        "attributes" => Item.kv(%{"http.route" => "/cart"}),
        "traceId" => "5b8efff798038103d269b633813fc60c",
        "spanId" => "eee19b7ec3c1b174"
      },
      over
    )
  end

  defp spans(list, resource \\ @resource),
    do: entries(:traces, scoped("Spans", "spans", list, resource))

  defp logs(list), do: entries(:logs, scoped("Logs", "logRecords", list, @resource))

  defp metric(data, resource \\ @resource),
    do: entries(:metrics, scoped("Metrics", "metrics", List.wrap(data), resource))

  defp sum(points, over \\ %{}) do
    data =
      for {attrs, t, v} <- points,
          do: %{
            "attributes" => Item.kv(attrs),
            "startTimeUnixNano" => Integer.to_string(@t0),
            "timeUnixNano" => Integer.to_string(@t0 + t),
            "asDouble" => v
          }

    %{
      "name" => "cart.items",
      "unit" => "1",
      "sum" =>
        Map.merge(
          %{"aggregationTemporality" => 1, "isMonotonic" => true, "dataPoints" => data},
          over
        )
    }
  end

  defp rule(d \\ %{}) do
    {:ok, fields} = Rule.parse(Map.put_new(d, "name", "r"))
    Rule.compile(fields)
  end

  defp route(entry, rules, opts \\ %{}),
    do: Pipeline.route(entry, List.wrap(rules), Map.merge(%{policy: @policy}, opts))

  defp sent(entry, d) do
    {:send, _, item} = route(entry, rule(d))
    item
  end

  describe "filters" do
    test "every variable matches its value and nothing else" do
      [span] = spans([span()])
      [log] = logs([log()])
      [point] = metric(sum([{%{"tier" => "gold"}, 5, 3.0}]))
      event = Item.event(%{"event" => "buy", "ts" => 1, "app_user_id" => "u1"}, nil)

      cases = [
        {"signal", span, ~s("traces")},
        {"signal", log, ~s("logs")},
        {"signal", point, ~s("metrics")},
        {"service", span, ~s("checkout")},
        {"name", span, ~s("GET /cart")},
        {"name", log, ~s("cart.slow")},
        {"name", point, ~s("cart.items")},
        {"kind", span, ~s("server")},
        {"status", span, ~s("error")},
        {"duration_ms", span, "250"},
        {"severity", log, "13"},
        {"severity_text", log, ~s("WARN")},
        {"body", log, ~s("slow cart")},
        {"trace_id", span, ~s("5b8efff798038103d269b633813fc60c")},
        {"trace_id", log, ~s("5b8efff798038103d269b633813fc60c")},
        {"sampled", span, "true"},
        {"source", span, ~s("otlp")},
        {"resource", span, {"host.name", ~s("web-1")}},
        {"attrs", span, {"http.route", ~s("/cart")}},
        {"attrs", span, {"retries", "2"}},
        {"attrs", span, {"user.plan", ~s("pro")}},
        {"attrs", log, {"http.route", ~s("/cart")}},
        {"attrs", point, {"tier", ~s("gold")}},
        {"metric.kind", point, ~s("sum")},
        {"metric.unit", point, ~s("1")},
        {"name", event, ~s("buy")},
        {"user", event, ~s("u1")}
      ]

      for {var, entry, expect} <- cases do
        {path, value} =
          case expect do
            {key, value} -> {"#{var}.#{key}", value}
            value -> {var, value}
          end

        rule = &rule(%{"signals" => Rule.signals(), "filter" => &1})

        assert {:send, _, _} = route(entry, rule.("#{path} == #{value}")),
               "#{path} == #{value}"

        assert {:unmatched, :filter} = route(entry, rule.("#{path} != #{value}")),
               "#{path} != #{value}"
      end

      covered = cases |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()
      declared = Rule.vars() |> Map.keys() |> Enum.map(&String.replace_suffix(&1, ".*", ""))
      assert covered == declared |> Enum.uniq() |> Enum.sort()
    end

    test "a missing attribute does not match, and the first matching rule wins" do
      [span] = spans([span()])
      assert {:unmatched, :filter} = route(span, rule(%{"filter" => "attrs.nope > 3"}))
      assert {:unmatched, :signal} = route(span, rule(%{"signals" => ["logs"]}))

      exclude =
        rule(%{
          "name" => "exclude",
          "signals" => ["traces"],
          "filter" => ~s(attrs.http.route == "/cart"),
          "sample_pct" => 0,
          "keep_errors" => false
        })

      assert {:sampled_out, %{name: "exclude"}, _} = route(span, [exclude, rule()])

      [other] = spans([span(%{"attributes" => []})])
      assert {:send, %{name: "r"}, _} = route(other, [exclude, rule()])
    end

    test "pulled items need include_pulled and never go back where they came from" do
      [{kind, c}] = spans([span()])
      dest = <<1::128>>
      pulled = {kind, Map.merge(c, %{source: "import:tempo", integration_id: dest})}

      assert {:unmatched, :signal} = route(pulled, rule())
      all = rule(%{"include_pulled" => true})
      assert {:send, _, _} = route(pulled, all, %{destination: <<2::128>>})
      assert {:unmatched, :signal} = route(pulled, all, %{destination: dest})
    end
  end

  test "definitions are validated with the field named" do
    for {d, field} <- [
          {%{"name" => ""}, "name"},
          {%{"signals" => ["profiles"]}, "signals"},
          {%{"sample_pct" => 50, "signals" => ["alerts"]}, "sample_pct"},
          {%{"pii" => %{"mode" => "raw"}, "signals" => ["events"]}, "pii.mode"},
          {%{"filter" => "nope == 1"}, "filter"},
          {%{"filter" => "service =="}, "filter"},
          {%{"filter" => ~s|inCohort("x")|}, "filter"},
          {%{"sample_pct" => 101}, "sample_pct"},
          {%{"sample_pct" => 50, "signals" => ["metrics"]}, "sample_pct"},
          {%{"pii" => %{"mode" => "none"}}, "pii.mode"},
          {%{"pii" => %{"mode" => "env_policy_plus"}}, "pii.keys"},
          {%{"pii" => %{"mode" => "raw", "keys" => [%{"key" => "a", "action" => "drop"}]}},
           "pii.keys"},
          {%{"attributes" => [%{"op" => "drop"}]}, "attributes[0]"},
          {%{"attributes" => [%{"op" => "set", "key" => "a", "value" => [1]}]}, "attributes[0]"},
          {%{"batch" => %{"max_items" => 10_001}}, "batch.max_items"},
          {%{"batch" => %{"max_bytes" => 9_000_000}}, "batch.max_bytes"},
          {%{"batch" => %{"max_delay_ms" => 30_001}}, "batch.max_delay_ms"},
          {%{"batch" => %{"compression" => "zstd"}}, "batch.compression"}
        ] do
      assert {:error, %Ket.Error{code: :invalid_input, details: %{field: ^field}}} =
               Rule.parse(Map.put_new(d, "name", "r")),
             inspect(d)
    end
  end

  property "globs match like the regex they stand for" do
    piece = StreamData.member_of(["a", "b", ".", "*", "ab"])

    check all(
            glob <- piece |> list_of(min_length: 1, max_length: 6) |> map(&Enum.join/1),
            key <-
              ["a", "b", ".", "ab"] |> member_of() |> list_of(max_length: 6) |> map(&Enum.join/1)
          ) do
      re = glob |> String.split("*") |> Enum.map_join(".*", &Regex.escape/1)
      compiled = String.split(glob, "*")
      assert Rule.matches?(compiled, key) == Regex.match?(~r/\A#{re}\z/s, key)
    end
  end

  describe "sampling" do
    test "the hash is pinned: every node and version decides alike" do
      # the first 32 bits of SHA-256 of the hex id, as a percentage of 2^32
      for {id, pct} <- [
            {"5b8efff798038103d269b633813fc60c", 40.7463},
            {"0af7651916cd43dd8448eb211c80319c", 8.5807}
          ] do
        refute Pipeline.sampled?(id, pct - 0.001)
        assert Pipeline.sampled?(id, pct + 0.001)
      end

      refute Pipeline.sampled?("any", 0)
      assert Pipeline.sampled?("any", 100)
    end

    property "a trace is kept or dropped whole on two nodes, and its logs follow it" do
      check all(
              seeds <- uniq_list_of(integer(1..1_000_000), min_length: 5, max_length: 30),
              pct <- integer(1..99),
              max_runs: 40
            ) do
        d = %{
          "signals" => ["traces", "logs"],
          "sample_pct" => pct,
          "keep_errors" => false
        }

        traces =
          for s <- seeds, do: Base.encode16(:crypto.hash(:md5, "#{s}"), case: :lower)

        items =
          for t <- traces, n <- 1..4 do
            id = String.pad_leading(Integer.to_string(n), 16, "0")

            if n == 4,
              do: {t, hd(logs([log(%{"traceId" => t})]))},
              else: {t, hd(spans([span(%{"traceId" => t, "spanId" => id})]))}
          end

        # each node compiles the stored rule itself and sees an arbitrary half of the items
        kept =
          items
          |> Enum.with_index()
          |> Enum.group_by(fn {_, i} -> rem(i, 2) end, &elem(&1, 0))
          |> Enum.flat_map(fn {_node, half} ->
            Task.await(
              Task.async(fn ->
                r = rule(d)
                for {t, e} <- half, match?({:send, _, _}, route(e, r)), do: t
              end)
            )
          end)
          |> Enum.frequencies()

        assert Enum.all?(kept, fn {_, n} -> n == 4 end)

        assert Map.keys(kept) |> Enum.sort() ==
                 traces |> Enum.filter(&Pipeline.sampled?(&1, pct)) |> Enum.sort()

        # a larger share keeps what a smaller one kept
        more = Enum.filter(traces, &Pipeline.sampled?(&1, min(pct + 20, 100)))
        assert Map.keys(kept) -- more == []
      end
    end

    test "errors are kept by default, spans and logs from ERROR on" do
      d = %{"signals" => ["traces", "logs"], "sample_pct" => 0}
      [error] = spans([span()])
      [ok] = spans([span(%{"status" => %{"code" => 1}})])
      [warn] = logs([log()])
      [fatal] = logs([log(%{"severityNumber" => 21})])

      assert {:send, _, _} = route(error, rule(d))
      assert {:sampled_out, _, _} = route(ok, rule(d))
      assert {:sampled_out, _, _} = route(warn, rule(d))
      assert {:send, _, _} = route(fatal, rule(d))
      assert {:sampled_out, _, _} = route(error, rule(Map.put(d, "keep_errors", false)))
    end

    test "a log without a trace is sampled on its own, always the same way" do
      many =
        for i <- 1..400,
            do: log(%{"traceId" => "", "spanId" => "", "body" => %{"stringValue" => "line #{i}"}})

      r = rule(%{"signals" => ["logs"], "sample_pct" => 50})
      run = fn -> many |> logs() |> Enum.map(&match?({:send, _, _}, route(&1, r))) end
      first = run.()
      assert Enum.count(first, & &1) in 140..260
      assert run.() == first
    end
  end

  describe "PII modes" do
    setup do
      [entry] =
        spans([
          span(%{
            "attributes" => Item.kv(%{"contact" => "ada@example.com", "user.id" => "u-1"}),
            "events" => [
              %{
                "timeUnixNano" => Integer.to_string(@t0),
                "name" => "mail",
                "attributes" => Item.kv(%{"user.id" => "u-1", "to" => "ada@example.com"})
              }
            ],
            "status" => %{"code" => 2, "message" => "no mail to ada@example.com"}
          })
        ])

      %{entry: entry}
    end

    test "env_policy sends what is stored, raw what came in", %{entry: {_, c} = entry} do
      policy = sent(entry, %{})
      assert policy.attrs == Jason.decode!(c.attrs)
      refute policy.attrs["contact"] =~ "ada@example.com"
      refute policy.status_message =~ "ada@example.com"

      raw = sent(entry, %{"pii" => %{"mode" => "raw"}})
      assert raw.attrs["contact"] == "ada@example.com"
      assert raw.status_message == "no mail to ada@example.com"
      assert hd(raw.events)["attributes"]["to"] == "ada@example.com"
    end

    test "env_policy_plus masks, hashes and drops keys everywhere", %{entry: entry} do
      keys = [
        %{"key" => "user.*", "action" => "hash"},
        %{"key" => "contact", "action" => "drop"},
        %{"key" => "host.name", "action" => "mask"}
      ]

      item = sent(entry, %{"pii" => %{"mode" => "env_policy_plus", "keys" => keys}})
      hashed = PII.pseudonym(@policy, "u-1")
      assert item.attrs == %{"user.id" => hashed}
      assert hd(item.events)["attributes"]["user.id"] == hashed
      assert item.resource["host.name"] == "[masked]"
      assert item.resource["service.name"] == "checkout"
    end
  end

  test "attribute operations run in order on the attributes or the resource" do
    [entry] = spans([span()])

    item =
      sent(entry, %{
        "attributes" => [
          %{"op" => "set", "key" => "team", "value" => "shop"},
          %{"op" => "rename", "from" => "http.route", "to" => "route"},
          %{"op" => "rename", "from" => "absent", "to" => "route"},
          %{"op" => "drop", "keys" => ["ret*"]},
          %{"op" => "keep_only", "on" => "resource", "keys" => ["service.*"]},
          %{"op" => "set", "on" => "resource", "key" => "region", "value" => "eu"}
        ]
      })

    assert item.attrs == %{"team" => "shop", "route" => "/cart", "user" => %{"plan" => "pro"}}
    assert item.resource == %{"service.name" => "checkout", "region" => "eu"}
  end

  property "drop and keep_only split the attributes" do
    keys = member_of(~w(a.x a.y b.x b.y c))

    check all(
            attrs <- keys |> list_of() |> map(&Map.new(&1, fn k -> {k, 1} end)),
            globs <- list_of(member_of(~w(a.* *.x c *)), min_length: 1, max_length: 3)
          ) do
      [entry] = spans([span(%{"attributes" => Item.kv(attrs)})])
      dropped = sent(entry, %{"attributes" => [%{"op" => "drop", "keys" => globs}]})
      kept = sent(entry, %{"attributes" => [%{"op" => "keep_only", "keys" => globs}]})
      assert Map.merge(dropped.attrs, kept.attrs) == attrs

      assert MapSet.disjoint?(
               MapSet.new(Map.keys(dropped.attrs)),
               MapSet.new(Map.keys(kept.attrs))
             )
    end
  end

  describe "metric re-aggregation" do
    @drop_pod %{"attributes" => [%{"op" => "drop", "keys" => ["pod"]}]}

    defp aggregate(entries, d) do
      r = rule(d)

      items =
        for e <- entries do
          {:send, _, item} = route(e, r)
          item
        end

      Pipeline.aggregate(items, r)
    end

    property "delta sums keep their total per remaining series" do
      point =
        tuple({member_of(~w(a b)), member_of(~w(1 2 3)), integer(0..1000), integer(0..500)})

      check all(points <- list_of(point, min_length: 1, max_length: 20)) do
        entries =
          metric(sum(for {t, pod, at, v} <- points, do: {%{"tier" => t, "pod" => pod}, at, v}))

        out = aggregate(entries, @drop_pod)

        total = fn list ->
          Enum.reduce(list, %{}, fn {k, v}, m -> Map.update(m, k, v, &(&1 + v)) end)
        end

        want = total.(for {t, _, _, v} <- points, do: {t, v * 1.0})
        assert total.(for {i, _} <- out, do: {i.attrs["tier"], i.c.value}) == want
        refute Enum.any?(out, fn {i, _} -> is_map_key(i.attrs, "pod") end)

        # every point is in exactly one result
        assert out |> Enum.flat_map(&elem(&1, 1)) |> Enum.sort() ==
                 Enum.to_list(0..(length(points) - 1))
      end
    end

    test "cumulative sums add the newest point of each original series, gauges keep the newest" do
      points = [
        {%{"pod" => "1"}, 10, 5.0},
        {%{"pod" => "1"}, 20, 9.0},
        {%{"pod" => "2"}, 15, 4.0}
      ]

      assert [{item, [0, 1, 2]}] =
               aggregate(metric(sum(points, %{"aggregationTemporality" => 2})), @drop_pod)

      assert item.c.value == 13.0
      assert item.time_ns == @t0 + 20

      gauge = %{"name" => "temp", "gauge" => Map.take(sum(points)["sum"], ["dataPoints"])}
      assert [{%{c: %{value: 9.0}}, [0, 1, 2]}] = aggregate(metric(gauge), @drop_pod)
    end

    test "points of one series, or with nothing removed, are left alone" do
      points = [{%{"pod" => "1"}, 10, 5.0}, {%{"pod" => "1"}, 20, 9.0}]
      assert [{_, [0]}, {_, [1]}] = aggregate(metric(sum(points)), @drop_pod)
      two = [{%{"pod" => "1"}, 10, 5.0}, {%{"pod" => "2"}, 20, 9.0}]
      assert [{_, [0]}, {_, [1]}] = aggregate(metric(sum(two)), %{})
    end

    test "a dropped resource attribute combines series of different resources" do
      a = metric(sum([{%{}, 10, 1.0}]), %{"service.name" => "s", "host.name" => "a"})
      b = metric(sum([{%{}, 10, 2.0}]), %{"service.name" => "s", "host.name" => "b"})
      d = %{"attributes" => [%{"op" => "drop", "on" => "resource", "keys" => ["host.*"]}]}
      assert [{%{c: %{value: 3.0}}, [0, 1]}] = aggregate(a ++ b, d)
    end

    test "histograms add bucket by bucket; different bounds stay apart" do
      h = fn pod, bounds, counts, sum ->
        %{
          "attributes" => Item.kv(%{"pod" => pod}),
          "timeUnixNano" => Integer.to_string(@t0),
          "count" => Integer.to_string(Enum.sum(counts)),
          "sum" => sum,
          "min" => sum / 10,
          "max" => sum / 2,
          "explicitBounds" => bounds,
          "bucketCounts" => Enum.map(counts, &Integer.to_string/1)
        }
      end

      points = [
        h.("1", [1, 5], [1, 2, 3], 20.0),
        h.("2", [1, 5], [4, 0, 1], 10.0),
        h.("3", [9], [1, 1], 5.0)
      ]

      m = %{
        "name" => "lat",
        "histogram" => %{"aggregationTemporality" => 1, "dataPoints" => points}
      }

      assert [{both, [0, 1]}, {alone, [2]}] = aggregate(metric(m), @drop_pod)
      assert both.c.bucket_counts == [5, 2, 4]
      assert {both.c.count, both.c.sum, both.c.min, both.c.max} == {11, 30.0, 1.0, 10.0}
      assert alone.c.bucket_counts == [1, 1]
    end

    property "exponential histograms of different scales keep every count" do
      side = tuple({integer(-20..20), list_of(integer(0..9), max_length: 12)})
      point = tuple({integer(-2..6), side, side, integer(0..5)})

      check all(points <- list_of(point, min_length: 2, max_length: 4)) do
        data =
          for {{scale, {po, pc}, {no, nc}, zero}, i} <- Enum.with_index(points) do
            %{
              "attributes" => Item.kv(%{"pod" => "#{i}"}),
              "timeUnixNano" => Integer.to_string(@t0),
              "count" => Integer.to_string(Enum.sum(pc) + Enum.sum(nc) + zero),
              "sum" => 1.0,
              "scale" => scale,
              "zeroCount" => Integer.to_string(zero),
              "positive" => %{
                "offset" => po,
                "bucketCounts" => Enum.map(pc, &Integer.to_string/1)
              },
              "negative" => %{
                "offset" => no,
                "bucketCounts" => Enum.map(nc, &Integer.to_string/1)
              }
            }
          end

        m = %{
          "name" => "l",
          "exponentialHistogram" => %{"aggregationTemporality" => 1, "dataPoints" => data}
        }

        [{i, _}] = aggregate(metric(m), @drop_pod)

        assert i.c.exp_scale <= points |> Enum.map(&elem(&1, 0)) |> Enum.min()

        assert Enum.sum(i.c.bucket_counts) ==
                 points |> Enum.flat_map(fn {_, {_, c}, _, _} -> c end) |> Enum.sum()

        assert Enum.sum(i.c.exp_negative_counts) ==
                 points |> Enum.flat_map(fn {_, _, {_, c}, _} -> c end) |> Enum.sum()

        assert i.c.count ==
                 Enum.sum(i.c.bucket_counts) + Enum.sum(i.c.exp_negative_counts) +
                   i.c.exp_zero_count

        assert length(i.c.bucket_counts) <= 160
      end
    end
  end

  test "an item survives the way out and back in" do
    for {signal, name, in_} <- [
          {:traces, "traces", spans([span()])},
          {:logs, "logs",
           logs([log(%{"body" => %{"kvlistValue" => %{"values" => Item.kv(%{"a" => 1})}}})])},
          {:metrics, "metrics", metric(sum([{%{"n" => 1}, 5, 2.0}]))}
        ] do
      items = Enum.map(in_, &sent(&1, %{}))
      out = entries(signal, Item.request(name, items))
      assert out == in_, name
      assert Item.size(hd(items)) > 400
    end
  end
end
