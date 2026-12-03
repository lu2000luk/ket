defmodule Ket.Analytics.RollupsTest do
  # 11 §8 (#193 "rollups match CH on fixtures"): the same rows inserted into ClickHouse (its materialized views) and
  # DuckDB (the writer-run rollups) give the same merged rollups, column by column. Every target column is read the
  # way its state merges: -Merge / SimpleAggregateFunction on ClickHouse, Ket.Analytics.Dialect.DuckDB.merge/2 and
  # plain aggregates on DuckDB (exploded uniq columns are counted, not grouped by).
  use ExUnit.Case, async: true

  alias Ket.Analytics.{CH, DuckDB, Rollups, Schema}
  alias Ket.Analytics.Dialect.DuckDB, as: D
  alias Ket.Analytics.DuckDB.Layout
  alias Ket.QueryFixture, as: F

  @env "0190c4d2-0000-7000-8000-0000000000e1"
  @zero "00000000-0000-0000-0000-000000000000"
  # recent (ClickHouse drops rows past their TTL at merge time) and at an hour start, so the fixture spans one hour
  # set per test (a module attribute is fixed at compile time: past the TTL in a cached run weeks later)
  setup do
    t0 =
      DateTime.utc_now()
      |> DateTime.truncate(:second)
      |> Map.merge(%{minute: 0, second: 0})
      |> DateTime.add(-2 * 3600, :second)

    Process.put(:t0, t0)
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    Map.merge(Ket.DuckDBFixture.start(), %{fx: fx})
  end

  defp u(n), do: "0190c4d2-0000-7000-8000-" <> String.pad_leading(Integer.to_string(n), 12, "0")
  defp at(s), do: DateTime.add(Process.get(:t0), s * 37, :second)

  @ev ~w(env_id ts event uuid distinct_id user_id app_user_id session_id device_id client_id os os_version browser
    device_type device_model app_version country_code region city locale referring_domain utm_source utm_medium
    utm_campaign utm_content utm_term url host pathname screen_name group_0 group_1 properties is_bot retention_days)

  # user, session (0 = none), event, extra columns
  defp ev(s, user, session, event, x \\ %{}) do
    base = %{
      "env_id" => @env,
      "ts" => at(s),
      "event" => event,
      "uuid" => u(10_000 + s),
      "distinct_id" => "d#{user}",
      "user_id" => u(user),
      "app_user_id" => "",
      "session_id" => if(session == 0, do: @zero, else: u(500 + session)),
      "device_id" => if(rem(user, 3) == 0, do: @zero, else: u(700 + user)),
      "client_id" => u(900),
      # constant per web_hourly key (referring_domain), where os merges as `any`
      "os" => Enum.at(~w(iOS Android), rem(s, 2)),
      "properties" => "{}",
      "is_bot" => 0,
      "retention_days" => 30 + rem(s, 4),
      "url" => "https://a.test/p#{rem(s, 5)}",
      "pathname" => "/p#{rem(s, 5)}",
      "host" => "a.test",
      "referring_domain" => Enum.at(["", "g.test"], rem(s, 2))
    }

    Map.merge(base, x)
  end

  defp events do
    for s <- 1..40 do
      # one user per session: sessions.user_id merges as `any`
      session = rem(s, 5)
      user = session + 1
      event = Enum.at(["$pageview", "$screen", "$autocapture", "click", "$rageclick"], rem(s, 5))

      ev(s, user, session, event, extra(s, user, event))
    end
  end

  defp extra(s, user, event),
    do: %{
      "app_user_id" => if(rem(s, 7) == 0, do: "app#{user}", else: ""),
      "group_0" => if(rem(s, 2) == 0, do: "org#{rem(s, 3)}", else: ""),
      "group_1" => if(rem(s, 3) == 0, do: "team", else: ""),
      "screen_name" => if(event == "$screen", do: "Home#{rem(s, 2)}", else: ""),
      "is_bot" => if(s == 13, do: 1, else: 0),
      "properties" => props(s)
    }

  defp props(s) do
    cond do
      rem(s, 4) == 0 -> ~s({"$screen_width":1280,"$screen_height":800})
      rem(s, 9) == 0 -> ~s({"$gclid":"g1"})
      true -> "{}"
    end
  end

  @ai ~w(env_id ts uuid key_id user_id alias_id provider_connection_id model_kind resolved_model app input_tokens
    output_tokens cache_read_tokens cache_write_tokens cost_micros insured retention_days)
  defp ai_rows do
    for s <- 1..12 do
      %{
        "env_id" => @env,
        "ts" => at(s * 11),
        "uuid" => u(20_000 + s),
        "key_id" => u(rem(s, 2)),
        "user_id" => u(rem(s, 3)),
        "alias_id" => @zero,
        "provider_connection_id" => u(40),
        "model_kind" => "chat",
        "resolved_model" => Enum.at(["m1", "m2"], rem(s, 2)),
        "app" => "",
        "input_tokens" => 10 * s,
        "output_tokens" => s,
        "cache_read_tokens" => rem(s, 3),
        "cache_write_tokens" => 1,
        "cost_micros" => if(s == 5, do: -3, else: 100 * s),
        "insured" => if(s == 4, do: 1, else: 0),
        "retention_days" => 30
      }
    end
  end

  @rs ~w(env_id release ts session_id client_id user_id status seq errors duration_ms retention_days)
  defp rs_rows do
    statuses = ~w(ok exited errored abnormal crashed)

    for s <- 1..15 do
      %{
        "env_id" => @env,
        "release" => Enum.at(["1.0", "1.1"], rem(s, 2)),
        "ts" => at(s * 3),
        "session_id" => u(800 + rem(s, 7)),
        "client_id" => u(900),
        "user_id" => if(rem(s, 4) == 0, do: @zero, else: u(rem(s, 3))),
        "status" => Enum.at(statuses, rem(s, 5)),
        "seq" => s,
        "errors" => 0,
        "duration_ms" => 1,
        "retention_days" => 30 + s
      }
    end
  end

  @os ~w(env_id service_name ts end_ts trace_id span_id parent_span_id name status_code user_id retention_days)
  # #235: 4 traces, each with a root span (the earliest span without a parent) and children in other services
  defp os_rows do
    for s <- 1..16 do
      trace = rem(s, 4)

      %{
        "env_id" => @env,
        "service_name" => Enum.at(~w(web api db), rem(s, 3)),
        "ts" => at(s * 5),
        "end_ts" => at(s * 5 + 2),
        "trace_id" => String.duplicate(Integer.to_string(trace + 1), 32),
        "span_id" => s |> Integer.to_string(16) |> String.pad_leading(16, "0"),
        "parent_span_id" => if(s <= 4, do: "", else: "00000000000000a#{trace}"),
        "name" => "op#{s}",
        "status_code" => if(rem(s, 5) == 0, do: 2, else: 0),
        "user_id" => if(trace == 3, do: @zero, else: u(trace)),
        "retention_days" => 14 + rem(s, 3)
      }
    end
  end

  defp both(ctx, table, cols, maps, types \\ nil) do
    types = types || types(table, cols)
    rows = for m <- maps, do: Enum.map(cols, &Map.get(m, &1, ""))

    :ok =
      CH.insert("#{ctx.fx.db}.#{table}", rows,
        columns: cols,
        types: types,
        conn: ctx.fx.w,
        settings: [input_format_binary_read_json_as_string: 1, json_type_escape_dots_in_keys: 1]
      )

    :ok = DuckDB.insert(table, rows, columns: cols, types: types, conn: ctx.duck)
  end

  defp types(table, cols) do
    by_name = Map.new(Schema.table(table).columns, &{&1.name, &1.type})
    Enum.map(cols, fn c -> if c == "properties", do: "String", else: Map.fetch!(by_name, c) end)
  end

  test "every rollup target matches ClickHouse on the same rows", ctx do
    # two batches: the second merges into the keys of the first
    {a, b} = Enum.split(events(), 25)
    both(ctx, :events, @ev, a)
    both(ctx, :events, @ev, b)
    both(ctx, :ai_requests, @ai, ai_rows())
    both(ctx, :release_sessions, @rs, rs_rows())
    both(ctx, :otel_spans, @os, os_rows())

    targets = Rollups.specs() |> Enum.map(& &1.target) |> Enum.uniq()
    assert length(targets) == 12

    for t <- targets do
      {ch_sql, duck_sql} = reads(Layout.layout(Schema.table(t)), ctx.fx.db)
      ch = Ch.query!(ctx.fx.r, ch_sql).rows |> norm()
      duck = ctx.duck |> Ket.DuckDBFixture.q(duck_sql) |> norm()
      assert ch != [], t

      assert duck == ch,
             "#{t}: only CH #{inspect(ch -- duck)}, only DuckDB #{inspect(duck -- ch)}"
    end
  end

  # the merged read of every column of a rollup target, grouped by its (non-exploded) key
  defp reads(lay, db) do
    uniq = for c <- lay.columns, c.merge == :uniq, do: c.name
    keys = lay.pk -- uniq
    cols = for c <- lay.columns, not c.extra, c.name not in keys, do: c

    ch = Enum.map(cols, &ch_read/1)
    duck = Enum.map(cols, &duck_read/1)
    k = Enum.join(keys, ", ")
    dk = Enum.map_join(keys, ", ", &~s("#{&1}"))

    {"SELECT #{k}, #{Enum.join(ch, ", ")} FROM #{db}.#{lay.name} GROUP BY #{k} ORDER BY #{k}",
     "SELECT #{dk}, #{Enum.join(duck, ", ")} FROM #{lay.name} GROUP BY #{dk} ORDER BY #{dk}"}
  end

  defp ch_read(%{name: n, ch_type: t, merge: m}) do
    case Regex.run(~r/\A(Simple)?AggregateFunction\((\w+)/, t) do
      [_, "Simple", f] -> "#{f}(#{n})"
      [_, "", f] -> "#{f}Merge(#{n})"
      nil -> if m == :sum, do: "sum(#{n})", else: "any(#{n})"
    end
  end

  defp duck_read(%{name: n, merge: m}) do
    q = ~s("#{n}")

    case m do
      :sum -> "sum(#{q})"
      :min -> "min(#{q})"
      :max -> "max(#{q})"
      :any -> "any_value(#{q})"
      kind when kind in [:arg_max, :arg_min, :uniq] -> D.merge(kind, n)
    end
  end

  defp norm(rows), do: rows |> Enum.map(fn r -> Enum.map(r, &v/1) end) |> Enum.sort()

  defp v(<<_::128>> = b), do: Ecto.UUID.load!(b)
  defp v(%DateTime{} = d), do: DateTime.to_unix(d, :millisecond)

  defp v(%NaiveDateTime{} = d),
    do: d |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:millisecond)

  defp v(f) when is_float(f), do: Float.round(f, 6)
  defp v(x), do: x
end
