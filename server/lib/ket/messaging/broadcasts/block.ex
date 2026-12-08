defmodule Ket.Messaging.Broadcasts.Block do
  @moduledoc """
  The `broadcast` block of a broadcast journey's draft (22 §3, R-41, #417), checked and compiled at
  `journeys.validate` / `journeys.publish` (`Ket.Messaging.Journeys.Graph`):

    * `audience` (`Ket.Messaging.Audience.check/2`);
    * `channels`: 1..5 of `{channel, connection?, topic?}` (email, webhook, slack, discord, in_app), each channel once;
      `delivery` `first_reachable` (in list order, the default) or `all`;
    * `variants`: 1..8 of `{key, name?, weight, content}`, keys unique, weights adding up to 100 000 (one variant
      may leave it out), `content` per listed channel: `{template, vars?, locale?}` (stored templates pinned to
      their current version like `send` nodes, repo templates follow the env's deploy), or for `in_app`
      `{message}` / `{survey}`;
    * `ab`: `mode` `off | split | test_then_winner` (default `off` for one variant, else `split`), `test_fraction`
      (parts of 100 000), `metric` (`open_rate | click_rate | goal_rate | revenue_per_recipient`),
      `decide_after_ms` ≥ 1 h, `min_per_variant`, `threshold` (0.5..0.999), `guardrails`, `fallback`
      (`best_observed | control | manual`), `reuse_winner`; `test_then_winner` needs two variants;
    * `holdout.fraction` (parts of 100 000; with `ab.test_fraction` at most 100 000);
    * `schedule`: `time` `absolute | recipient_local | sto`, `sto.window_ms` ≤ 7 days, `sto.min_signals`,
      `sto.fallback` (`audience_best | at`), `throttle_per_min`; the run time and recurrence stay on the trigger
      (`broadcasts.schedule`);
    * `goal`: `event`, optional `where` (KEX), `within_ms` ≤ 365 days, `revenue` (`none | revenue_table` or an
      event property path).

  Runs, A/B decisions, send time and stats use these fields from #418–#420; the `send_broadcast` node of #417 sends
  each recipient one variant (by the journey split hash over the weights) on the channels per `delivery`.
  """
  alias Ket.Messaging.{Audience, Connections, Providers, Subscriptions, Templates}
  alias Ket.Messaging.Journeys.Graph

  @parts 100_000
  @max_variants 8
  @max_channels 5
  @hour_ms 3_600_000
  @week_ms 7 * 86_400_000
  @year_ms 365 * 86_400_000
  @key ~r/\A[a-z0-9_-]{1,32}\z/
  @metrics ~w(open_rate click_rate goal_rate revenue_per_recipient)
  @guardrails ~w(unsubscribe_rate complaint_rate bounce_rate)
  @ab_defaults %{
    "metric" => "click_rate",
    "decide_after_ms" => 4 * 3_600_000,
    "min_per_variant" => 500,
    "threshold" => 0.95,
    "guardrails" => ["unsubscribe_rate", "complaint_rate"],
    "fallback" => "best_observed"
  }

  @doc "Checks block `b` for env `env`: `{:ok, compiled}` or `{:error, [{field, message}]}` (fields under `broadcast`)."
  @spec check(map(), term()) :: {:ok, map()} | {:error, [{String.t(), String.t()}]}
  def check(env, b) when is_map(b) do
    steps = [
      &audience(env, &1, &2),
      &channels(env, &1, &2),
      &delivery/2,
      &variants(env, &1, &2),
      &ab/2,
      &holdout/2,
      &schedule/2,
      &goal/2
    ]

    {out, errors} = Enum.reduce(steps, {%{}, []}, fn f, {out, errs} -> f.(b, {out, errs}) end)
    if errors == [], do: {:ok, out}, else: {:error, Enum.reverse(errors)}
  end

  def check(_env, _), do: {:error, [{"broadcast", "must be an object"}]}

  defp fail({out, errs}, field, msg), do: {out, [{"broadcast." <> field, msg} | errs]}
  defp put({out, errs}, k, v), do: {Map.put(out, k, v), errs}

  defp audience(env, b, acc) do
    case Audience.check(env, b["audience"]) do
      {:ok, a} -> put(acc, "audience", a)
      {:error, f, m} -> fail(acc, "audience." <> f, m)
    end
  end

  defp channels(env, %{"channels" => chs}, acc) when is_list(chs) and chs != [] do
    names = Enum.map(chs, &(is_map(&1) && &1["channel"]))

    cond do
      length(chs) > @max_channels ->
        fail(acc, "channels", "at most #{@max_channels} channels")

      length(Enum.uniq(names)) != length(names) ->
        fail(acc, "channels", "each channel at most once")

      true ->
        chs
        |> Enum.with_index()
        |> Enum.reduce(put(acc, "channels", []), &channel(env, &1, &2))
    end
  end

  defp channels(_env, _b, acc), do: fail(acc, "channels", "1..#{@max_channels} channels")

  defp channel(env, {%{"channel" => c} = ch, i}, {out, _} = acc) do
    cond do
      c not in Providers.channels() ->
        fail(acc, "channels.#{i}.channel", "one of #{Enum.join(Providers.channels(), ", ")}")

      is_binary(ch["connection"]) and not connection?(env, ch["connection"], c) ->
        fail(
          acc,
          "channels.#{i}.connection",
          "no #{c} connection #{ch["connection"]} in this environment"
        )

      is_binary(ch["topic"]) and not topic?(env, ch["topic"]) ->
        fail(acc, "channels.#{i}.topic", "topic #{inspect(ch["topic"])} not found")

      true ->
        c = Map.take(ch, ~w(channel connection topic)) |> Map.reject(fn {_, v} -> is_nil(v) end)
        put(acc, "channels", out["channels"] ++ [c])
    end
  end

  defp channel(_env, {_, i}, acc),
    do: fail(acc, "channels.#{i}", "{channel, connection?, topic?}")

  defp connection?(env, id, ch),
    do: match?({:ok, %{channel: ^ch}}, Connections.get(%{env_id: env.id}, id))

  defp topic?(env, key), do: match?({:ok, _}, Subscriptions.get_topic(env.project_id, key))

  defp delivery(b, acc) do
    case b["delivery"] || "first_reachable" do
      d when d in ~w(first_reachable all) -> put(acc, "delivery", d)
      _ -> fail(acc, "delivery", "first_reachable or all")
    end
  end

  defp variants(env, %{"variants" => vs} = b, acc) when is_list(vs) and vs != [] do
    keys = Enum.map(vs, &(is_map(&1) && &1["key"]))
    weights = Enum.map(vs, &weight(&1, length(vs)))

    first_fail(
      acc,
      [
        {"variants", length(vs) <= @max_variants, "at most #{@max_variants} variants"},
        {"variants", Enum.all?(keys, &key?/1), "every variant has a key of a-z 0-9 _ - (≤ 32)"},
        {"variants", length(Enum.uniq(keys)) == length(keys), "variant keys must be unique"},
        {"variants", weights?(weights), "weights must add up to #{@parts}"}
      ],
      fn ->
        chans = Enum.map(b["channels"] || [], &(is_map(&1) && &1["channel"]))

        vs
        |> Enum.zip(weights)
        |> Enum.with_index()
        |> Enum.reduce(put(acc, "variants", []), &variant(env, chans, &1, &2))
      end
    )
  end

  defp variants(_env, _b, acc), do: fail(acc, "variants", "1..#{@max_variants} variants")

  defp key?(k), do: is_binary(k) and Regex.match?(@key, k)
  defp weights?(ws), do: Enum.all?(ws, &(is_integer(&1) and &1 >= 0)) and Enum.sum(ws) == @parts

  defp weight(%{"weight" => w}, _n), do: w
  defp weight(_v, 1), do: @parts
  defp weight(_v, _n), do: nil

  defp variant(env, chans, {{v, w}, i}, {out, _} = acc) do
    content = if is_map(v["content"]), do: v["content"], else: %{}

    {compiled, acc} =
      Enum.reduce(chans, {%{}, acc}, fn ch, {c, acc} ->
        case content(env, ch, content[ch]) do
          {:ok, x} -> {Map.put(c, ch, x), acc}
          {:error, m} -> {c, fail(acc, "variants.#{i}.content.#{ch}", m)}
        end
      end)

    v = %{"key" => v["key"], "name" => v["name"], "weight" => w, "content" => compiled}
    {_, errs} = acc
    {Map.put(out, "variants", (out["variants"] || []) ++ [v]), errs}
  end

  defp content(_env, "in_app", %{"message" => m}) when is_binary(m) and m != "",
    do: {:ok, %{"message" => m}}

  defp content(_env, "in_app", %{"survey" => "srv_" <> _ = s}), do: {:ok, %{"survey" => s}}
  defp content(_env, "in_app", _), do: {:error, "an in-app message key ({message}) or {survey}"}

  defp content(env, ch, %{"template" => ref} = c) when is_binary(ref) do
    case Templates.for_send(env, ref) do
      {:ok, t, v} when t.channel == ch ->
        {:ok,
         %{
           "template_id" => t.id,
           "template_key" => t.key,
           "template_version" => if(t.source == "stored", do: v.version),
           "vars" => if(is_map(c["vars"]), do: c["vars"], else: %{}),
           "locale" => c["locale"]
         }
         |> Map.reject(fn {_, x} -> is_nil(x) end)}

      {:ok, t, _} ->
        {:error, "template #{t.key} is a #{t.channel} template"}

      {:error, e} ->
        {:error, e.message}
    end
  end

  defp content(_env, ch, _), do: {:error, "content for #{ch}: {template, vars?, locale?}"}

  defp ab(b, {out, _} = acc) do
    a = map_or_empty(b["ab"])
    n = length(out["variants"] || b["variants"] || [])
    mode = a["mode"] || if(n > 1, do: "split", else: "off")

    first_fail(
      acc,
      [
        {"ab.mode", mode in ~w(off split test_then_winner), "off, split or test_then_winner"},
        {"ab.mode", n >= 2 or mode != "test_then_winner",
         "test_then_winner needs at least two variants"},
        {"ab.test_fraction", fraction?(a["test_fraction"]), "0..#{@parts}"},
        {"ab.metric", a["metric"] in [nil | @metrics], Enum.join(@metrics, ", ")},
        {"ab.decide_after_ms", min_int?(a["decide_after_ms"], @hour_ms), "at least 1 h"},
        {"ab.threshold", threshold?(a["threshold"]), "0.5..0.999"},
        {"ab.guardrails", Enum.all?(List.wrap(a["guardrails"]), &(&1 in @guardrails)),
         Enum.join(@guardrails, ", ")},
        {"ab.fallback", a["fallback"] in [nil, "best_observed", "control", "manual"],
         "best_observed, control or manual"}
      ],
      fn -> put(acc, "ab", ab_out(a, mode)) end
    )
  end

  defp ab_out(a, mode) do
    given = a |> Map.take(Map.keys(@ab_defaults)) |> Map.reject(fn {_, v} -> is_nil(v) end)
    test = if mode == "test_then_winner", do: a["test_fraction"] || 20_000, else: 0

    @ab_defaults
    |> Map.merge(given)
    |> Map.merge(%{
      "mode" => mode,
      "test_fraction" => test,
      "reuse_winner" => a["reuse_winner"] == true
    })
  end

  # the first failing {field, ok?, message} check, else `ok.()`
  defp first_fail(acc, checks, ok) do
    case Enum.find(checks, fn {_, pass?, _} -> not pass? end) do
      {field, _, msg} -> fail(acc, field, msg)
      nil -> ok.()
    end
  end

  defp map_or_empty(m) when is_map(m), do: m
  defp map_or_empty(_), do: %{}

  defp min_int?(nil, _min), do: true
  defp min_int?(v, min), do: is_integer(v) and v >= min

  defp threshold?(nil), do: true
  defp threshold?(t), do: is_number(t) and t >= 0.5 and t <= 0.999

  defp fraction?(nil), do: true
  defp fraction?(f), do: is_integer(f) and f >= 0 and f <= @parts

  defp holdout(b, {out, _} = acc) do
    f = get_in(b, ["holdout", "fraction"]) || 0
    test = get_in(out, ["ab", "test_fraction"]) || 0

    cond do
      not fraction?(f) ->
        fail(acc, "holdout.fraction", "0..#{@parts}")

      f + test > @parts ->
        fail(acc, "holdout.fraction", "with ab.test_fraction at most #{@parts}")

      true ->
        put(acc, "holdout", %{"fraction" => f})
    end
  end

  defp schedule(b, acc) do
    s = map_or_empty(b["schedule"])
    sto = map_or_empty(s["sto"])
    window = sto["window_ms"] || 86_400_000
    time = s["time"] || "absolute"

    first_fail(
      acc,
      [
        {"schedule.time", time in ~w(absolute recipient_local sto),
         "absolute, recipient_local or sto"},
        {"schedule.sto.window_ms", is_integer(window) and window in @hour_ms..@week_ms,
         "1 h to 7 days"},
        {"schedule.sto.fallback", sto["fallback"] in [nil, "audience_best", "at"],
         "audience_best or at"},
        {"schedule.throttle_per_min", min_int?(s["throttle_per_min"], 1), "a positive integer"}
      ],
      fn ->
        put(acc, "schedule", %{
          "time" => time,
          "sto" => %{
            "window_ms" => window,
            "min_signals" => sto["min_signals"] || 3,
            "fallback" => sto["fallback"] || "audience_best"
          },
          "throttle_per_min" => s["throttle_per_min"]
        })
      end
    )
  end

  defp goal(%{"goal" => nil}, acc), do: put(acc, "goal", nil)
  defp goal(b, acc) when not is_map_key(b, "goal"), do: put(acc, "goal", nil)

  defp goal(%{"goal" => %{"event" => e} = g}, acc) when is_binary(e) and e != "" do
    within = g["within_ms"] || 7 * 86_400_000
    where_error = kex_error(g["where"])

    first_fail(
      acc,
      [
        {"goal.within_ms", is_integer(within) and within in 1..@year_ms, "1 ms to 365 days"},
        {"goal.where", where_error == nil, where_error},
        {"goal.revenue",
         g["revenue"] in [nil, "none", "revenue_table"] or is_binary(g["revenue"]),
         "none, revenue_table or an event property path"}
      ],
      fn ->
        put(acc, "goal", %{
          "event" => e,
          "where" => g["where"],
          "within_ms" => within,
          "revenue" => g["revenue"] || "none"
        })
      end
    )
  end

  defp goal(_b, acc), do: fail(acc, "goal", "{event, where?, within_ms?, revenue?} or null")

  defp kex_error(src) when is_binary(src) do
    case Graph.kex(src) do
      {:error, m} -> m
      _ -> nil
    end
  end

  defp kex_error(_), do: nil
end
