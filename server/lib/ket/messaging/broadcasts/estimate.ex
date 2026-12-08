defmodule Ket.Messaging.Broadcasts.Estimate do
  @moduledoc """
  `broadcasts.estimate` (22 §4.3, R-41, #417): what a broadcast block would reach, counts only (never an address).

    * Audience: the exact count from the analytics backend (`Ket.Messaging.Audience.count/3`), with the users each
      include and exclude part matches on its own.
    * Reachable per channel: the send pipeline's checks 2–5 (address, consent, topic, suppression;
      `Ket.Messaging.Send.prepare/1` and `reachable/3`, nothing written) and the audience `where` on a deterministic
      sample of at most #{10_000} members (default #{1_000}), scaled to the audience with a 95 % Wilson interval and
      the top suppression reasons (`audience` for `where`). With `delivery: first_reachable` the sample walks the
      channels in order and counts where each recipient would land (`none` when no channel passes).
    * Split: holdout, test (A/B), remainder and per-variant sizes from `ab`, `holdout` and the variant weights.
    * ETA: the engine's enroll rate (`Ket.Messaging.Broadcasts.eta_seconds/1`), at least the throttle's time and the
      send-time window.

  The planned run's exact numbers replace these once it is planned.
  shortcut: no 60 s result cache per audience hash (22 §4.3); the dashboard debounces edits, add an ETS cache when
  estimates show up in the analytics query load.
  """
  alias Ket.Error
  alias Ket.Messaging.{Audience, Broadcasts, Send}
  alias Ket.Messaging.Journeys.Engine
  alias Ket.Users.Read

  @max_sample 10_000
  @default_sample 1_000
  @parts 100_000
  @z 1.96

  @doc "The largest reachability sample."
  def max_sample, do: @max_sample

  @doc """
  Estimates block `b` (a checked `broadcast` block: `audience`, `channels`, `delivery`, `variants`, `ab`,
  `holdout`, `schedule`) in env `env`. `opts`: `sample` (1..#{@max_sample}), plus the analytics options.
  """
  @spec run(map(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def run(env, b, opts \\ []) do
    n = opts |> Keyword.get(:sample, @default_sample) |> max(1) |> min(@max_sample)
    a = b["audience"]

    with {:ok, count} <- Audience.count(env.id, a, opts),
         {:ok, users} <- Audience.sample(env.id, a, n, opts),
         {:ok, props} <- props(env.id, users, opts) do
      reach = reach(env, b, users, props)

      {:ok,
       %{
         audience: count.audience,
         parts: %{include: count.include, exclude: count.exclude},
         sample: length(users),
         delivery: b["delivery"] || "first_reachable",
         channels: channels(b, reach, count.audience, length(users)),
         first_reachable: first_reachable(b, reach, count.audience, length(users)),
         split: split(b, count.audience),
         eta_seconds: eta(b, count.audience)
       }}
    end
  end

  defp props(_env_id, [], _opts), do: {:ok, %{}}

  defp props(env_id, users, opts) do
    {:ok, st} = Audience.st(env_id, opts)

    Read.props(env_id, Enum.map(users, &Audience.uuid!(&1, "usr")),
      conn: st.conn,
      database: st.ctx.database,
      canon_fn: st.ctx.canon_fn
    )
  end

  # per sampled user, per channel: :ok or {:suppressed, reason}
  defp reach(env, b, users, props) do
    prepared = Enum.map(b["channels"] || [], &prepare(env, b, &1))
    where = get_in(b, ["audience", "where"])

    for u <- users do
      p = %{props: Map.get(props, Audience.uuid!(u, "usr"), %{})}
      {u, checks(env, where, prepared, u, p)}
    end
  end

  defp checks(env, where, prepared, u, p) do
    if where_ok?(env, where, u, p),
      do: Enum.map(prepared, &check(&1, u, p)),
      else: Enum.map(prepared, fn _ -> {:suppressed, "audience"} end)
  end

  defp where_ok?(_env, nil, _u, _p), do: true

  defp where_ok?(env, src, u, p),
    do: Engine.matches?(src, env.id, %{user_id: u}, Map.merge(%{counts: %{}, cohorts: []}, p))

  defp prepare(_env, _b, %{"channel" => "in_app"}), do: :in_app

  defp prepare(env, b, ch) do
    content = get_in(b, ["variants", Access.at(0), "content", ch["channel"]]) || %{}

    send = %Send{
      env_id: env.id,
      user_id: "usr_00000000000000000000000000",
      channel: ch["channel"],
      connection_id: ch["connection"],
      topic: ch["topic"],
      template_id: content["template_id"] || content["template"],
      template_version: content["template_version"],
      source: "broadcast"
    }

    Send.prepare(send)
  end

  # in-app messages need no address: every member who passes `where` can see one
  defp check(:in_app, _u, _p), do: :ok
  defp check({:ok, prepared}, u, p), do: Send.reachable(prepared, u, p)
  defp check({:error, e}, _u, _p), do: {:suppressed, "channel_error:" <> e.message}

  defp channels(b, reach, audience, n) do
    (b["channels"] || [])
    |> Enum.with_index()
    |> Enum.map(fn {ch, i} ->
      results = Enum.map(reach, fn {_, checks} -> Enum.at(checks, i) end)
      ok = Enum.count(results, &(&1 == :ok))

      %{
        channel: ch["channel"],
        connection: ch["connection"],
        reachable: scale(ok, n, audience),
        interval: interval(ok, n, audience),
        rate: rate(ok, n),
        suppressed: reasons(results, n, audience)
      }
    end)
  end

  defp first_reachable(%{"delivery" => "all"}, _reach, _audience, _n), do: nil

  defp first_reachable(b, reach, audience, n) do
    names = Enum.map(b["channels"] || [], & &1["channel"])

    landed =
      Enum.map(reach, fn {_, checks} ->
        case Enum.find_index(checks, &(&1 == :ok)) do
          nil -> "none"
          i -> Enum.at(names, i)
        end
      end)

    for name <- Enum.uniq(names ++ ["none"]) do
      k = Enum.count(landed, &(&1 == name))
      %{channel: name, recipients: scale(k, n, audience), rate: rate(k, n)}
    end
  end

  defp reasons(results, n, audience) do
    results
    |> Enum.flat_map(fn
      {:suppressed, r} -> [r]
      _ -> []
    end)
    |> Enum.frequencies()
    |> Enum.sort_by(fn {r, k} -> {-k, r} end)
    |> Enum.take(5)
    |> Enum.map(fn {r, k} ->
      %{reason: r, recipients: scale(k, n, audience), rate: rate(k, n)}
    end)
  end

  defp rate(_k, 0), do: 0.0
  defp rate(k, n), do: Float.round(k / n, 4)

  defp scale(_k, 0, _audience), do: 0
  defp scale(k, n, audience), do: round(k / n * audience)

  # Wilson score interval of k/n at 95 %, scaled to the audience
  defp interval(_k, 0, _audience), do: [0, 0]

  defp interval(k, n, audience) do
    p = k / n
    z2 = @z * @z
    center = (p + z2 / (2 * n)) / (1 + z2 / n)
    half = @z * :math.sqrt(p * (1 - p) / n + z2 / (4 * n * n)) / (1 + z2 / n)
    [max(0, floor((center - half) * audience)), min(audience, ceil((center + half) * audience))]
  end

  @doc "The split of `audience` recipients: holdout, test, remainder and per-variant sizes (22 §5.1)."
  @spec split(map(), non_neg_integer()) :: map()
  def split(b, audience) do
    holdout = part(audience, get_in(b, ["holdout", "fraction"]) || 0)
    rest = audience - holdout
    variants = b["variants"] || []
    mode = get_in(b, ["ab", "mode"]) || if(length(variants) > 1, do: "split", else: "off")
    {test, remainder, assigned} = test_split(mode, b, audience, rest)

    %{
      mode: mode,
      holdout: holdout,
      test: test,
      remainder: remainder,
      variants: per_variant(mode, variants, assigned)
    }
  end

  # {test, remainder, recipients the variants share}
  defp test_split("test_then_winner", b, audience, rest) do
    t = min(rest, part(audience, get_in(b, ["ab", "test_fraction"]) || 0))
    {t, rest - t, t}
  end

  defp test_split("split", _b, _audience, rest), do: {rest, 0, rest}
  defp test_split(_mode, _b, _audience, rest), do: {0, 0, rest}

  defp per_variant("off", [v | _], assigned), do: [%{key: v["key"], recipients: assigned}]
  defp per_variant("off", [], _assigned), do: []
  defp per_variant(_mode, variants, assigned), do: weighted(variants, assigned)

  defp part(audience, fraction), do: div(audience * min(max(fraction, 0), @parts), @parts)

  # largest remainder, so the parts add up to `total`
  defp weighted([], _total), do: []

  defp weighted(variants, total) do
    exact = Enum.map(variants, &(total * (&1["weight"] || 0) / @parts))
    floors = Enum.map(exact, &floor/1)
    left = total - Enum.sum(floors)

    bonus =
      exact
      |> Enum.with_index()
      |> Enum.sort_by(fn {x, i} -> {-(x - floor(x)), i} end)
      |> Enum.take(max(left, 0))
      |> MapSet.new(fn {_, i} -> i end)

    for {{v, f}, i} <- Enum.with_index(Enum.zip(variants, floors)) do
      %{key: v["key"], recipients: f + if(MapSet.member?(bonus, i), do: 1, else: 0)}
    end
  end

  defp eta(b, audience) do
    base = Broadcasts.eta_seconds(audience) || 0
    throttle = get_in(b, ["schedule", "throttle_per_min"])

    by_throttle =
      if is_integer(throttle) and throttle > 0, do: ceil(audience / throttle * 60), else: 0

    window =
      if get_in(b, ["schedule", "time"]) == "sto",
        do: div(get_in(b, ["schedule", "sto", "window_ms"]) || 0, 1000),
        else: 0

    Enum.max([base, by_throttle, window])
  end
end
