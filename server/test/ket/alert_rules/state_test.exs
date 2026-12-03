defmodule Ket.AlertRules.StateTest do
  # The pure parts of ops alert rules (12 §4.2, §4.4): the state machine (pending, for_s, resolve_after, no_data),
  # flapping, route and quiet-hours validation, quiet windows (overnight, days, zones, except_severity) and route
  # resolution.
  use ExUnit.Case, async: true

  alias Ket.AlertRules.{Incident, Routing, Rule, State}

  @t0 ~U[2026-12-07 10:00:00Z]

  defp rule(extra \\ %{}),
    do:
      struct(
        %Rule{op: ">", threshold: 10.0, for_s: 0, resolve_after: 2, no_data: :keep},
        extra
      )

  defp inc(state, extra \\ %{}),
    do: struct(%Incident{state: state, started_at: @t0, ok_count: 0, transitions: []}, extra)

  describe "step" do
    test "nothing open: a true condition opens firing (no for_s) or pending" do
      assert State.step(rule(), nil, {:value, 11}, @t0) == {:open, :firing}
      assert State.step(rule(%{for_s: 120}), nil, {:value, 11}, @t0) == {:open, :pending}
      assert State.step(rule(), nil, {:value, 10}, @t0) == :none
      assert State.step(rule(), nil, :no_data, @t0) == :none
    end

    test "pending fires once held for for_s, and clears when the condition drops" do
      r = rule(%{for_s: 120})
      assert State.step(r, inc(:pending), {:value, 11}, DateTime.add(@t0, 60)) == {:stay, 0}
      assert State.step(r, inc(:pending), {:value, 11}, DateTime.add(@t0, 120)) == :fire
      assert State.step(r, inc(:pending), {:value, 1}, DateTime.add(@t0, 60)) == :clear
    end

    test "firing resolves after resolve_after clean evaluations; a bad one resets the count" do
      r = rule()
      assert State.step(r, inc(:firing), {:value, 1}, @t0) == {:stay, 1}
      assert State.step(r, inc(:firing, %{ok_count: 1}), {:value, 1}, @t0) == :resolve
      assert State.step(r, inc(:firing, %{ok_count: 1}), {:value, 50}, @t0) == {:stay, 0}
    end

    test "no_data: keep holds the state, ok counts as clean, alert as firing" do
      assert State.step(rule(), inc(:firing, %{ok_count: 1}), :no_data, @t0) == {:stay, 1}

      assert State.step(rule(%{no_data: :ok, resolve_after: 1}), inc(:firing), :no_data, @t0) ==
               :resolve

      assert State.step(rule(%{no_data: :alert}), nil, :no_data, @t0) == {:open, :firing}
    end

    test "every operator" do
      for {op, v, want} <- [
            {">", 11, true},
            {">=", 10, true},
            {"<", 9, true},
            {"<=", 10, true},
            {"==", 10, true},
            {"!=", 10, false}
          ],
          do: assert(State.compare(op, v, 10) == want, op)
    end
  end

  describe "flapping" do
    test "more than 4 transitions in an hour flap; 30 quiet minutes are stable" do
      ts = Enum.reduce(0..4, [], fn i, acc -> State.push(acc, DateTime.add(@t0, i * 60)) end)
      assert length(ts) == 5
      assert State.flapping?(ts, DateTime.add(@t0, 300))
      refute State.flapping?(Enum.take(ts, 4), DateTime.add(@t0, 300))
      refute State.stable?(ts, DateTime.add(@t0, 600))
      assert State.stable?(ts, DateTime.add(@t0, 240 + 1800))
      # older than an hour drops out
      assert State.push(ts, DateTime.add(@t0, 3700)) |> length() == 4
    end
  end

  describe "routing" do
    test "routes validate names, severities and quiet hours; at most 10" do
      assert {:ok, [r]} = Routing.routes([%{integration: "ops-ntfy"}], "routes")

      assert r == %{
               "integration" => "ops-ntfy",
               "min_severity" => "warning",
               "notify_resolved" => nil,
               "quiet_hours" => nil
             }

      assert {:error, "routes: integration names an integration"} =
               Routing.routes([%{"integration" => "a b"}], "routes")

      assert {:error, "routes: min_severity" <> _} =
               Routing.routes([%{"integration" => "a", "min_severity" => "x"}], "routes")

      assert {:error, _} = Routing.routes(List.duplicate(%{"integration" => "a"}, 11), "routes")
      assert {:error, "routes: each route needs" <> _} = Routing.routes([%{}], "routes")
    end

    test "quiet hours validate and normalize" do
      assert {:ok, qh} =
               Routing.quiet_hours(%{
                 "from" => "22:00",
                 "to" => "07:00",
                 "tz" => "Europe/Rome",
                 "days" => ["fri", "mon"]
               })

      assert qh["days"] == ["mon", "fri"]
      assert qh["mode"] == "suppress"
      assert qh["except_severity"] == ["critical"]

      assert {:error, "quiet_hours.tz" <> _} =
               Routing.quiet_hours(%{"from" => "22:00", "to" => "07:00", "tz" => "Mars/Base"})

      assert {:error, "quiet_hours.from and to are HH:MM"} =
               Routing.quiet_hours(%{"from" => "25:00", "to" => "07:00"})

      assert {:error, "quiet_hours.from and to differ"} =
               Routing.quiet_hours(%{"from" => "07:00", "to" => "07:00"})

      assert {:error, "quiet_hours.mode" <> _} =
               Routing.quiet_hours(%{"from" => "22:00", "to" => "07:00", "mode" => "x"})
    end

    test "overnight windows belong to the day they start on, in the zone" do
      # 2026-12-07 is a Monday; Rome is UTC+1 in December
      qh = %{"tz" => "Europe/Rome", "days" => ["mon"], "from" => "22:00", "to" => "07:00"}
      assert Routing.inside?(qh, ~U[2026-12-07 21:30:00Z])
      assert Routing.inside?(qh, ~U[2026-12-08 05:59:00Z])
      refute Routing.inside?(qh, ~U[2026-12-08 06:00:00Z])
      refute Routing.inside?(qh, ~U[2026-12-07 20:59:00Z])
      # Sunday night is not listed
      refute Routing.inside?(qh, ~U[2026-12-06 22:30:00Z])
      day = %{"tz" => "Etc/UTC", "from" => "09:00", "to" => "17:00"}
      assert Routing.inside?(day, @t0)
      refute Routing.inside?(day, ~U[2026-12-07 17:00:00Z])
    end

    test "held: the mode inside the window, except the listed severities" do
      qh = %{
        "from" => "09:00",
        "to" => "17:00",
        "mode" => "defer",
        "except_severity" => ["critical"]
      }

      assert Routing.held(qh, "warning", @t0) == "defer"
      assert Routing.held(qh, "critical", @t0) == nil
      assert Routing.held(qh, "warning", ~U[2026-12-07 18:00:00Z]) == nil
      assert Routing.held(nil, "warning", @t0) == nil
    end

    test "effective routes: the rule's or the defaults, quiet hours and notify_resolved filled in" do
      qh = %{"from" => "22:00", "to" => "07:00"}
      defaults = [%{"integration" => "d"}]

      assert [%{"integration" => "d", "quiet_hours" => ^qh, "notify_resolved" => true}] =
               Routing.effective([], defaults, qh, true)

      own = [%{"integration" => "own", "notify_resolved" => false, "quiet_hours" => nil}]

      assert [%{"integration" => "own", "notify_resolved" => false, "quiet_hours" => ^qh}] =
               Routing.effective(own, defaults, qh, true)

      assert Routing.passes?(%{"min_severity" => "error"}, "critical")
      refute Routing.passes?(%{"min_severity" => "error"}, "warning")
    end
  end
end
