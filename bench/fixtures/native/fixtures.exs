# Deterministic fixtures for the native offload harnesses (server/bench/native/*.exs, 01 §11.4, roadmap #147).
# Every generator is seeded, so two runs (and the Elixir vs a future NIF variant in #149) see the same bytes.
# Loaded with Code.require_file/2; nothing here runs in the test suite.
defmodule Ket.Bench.NativeFixtures do
  @moduledoc false

  @doc "Benchee settings: `quick` (argv) is a smoke run whose numbers mean nothing."
  def bench_opts(extra \\ []) do
    quick? = "quick" in System.argv()

    Keyword.merge(
      [
        warmup: if(quick?, do: 0.01, else: 2),
        time: if(quick?, do: 0.05, else: 10),
        memory_time: 0,
        print: [fancy_config: false]
      ],
      extra
    )
  end

  def quick?, do: "quick" in System.argv()

  @doc "Writes `{scenario: {median, p99}}` (ns) to `$KET_BENCH_OUT` (default tmp/bench/native/<name>.json); returns it."
  def write_stats(suite, name) do
    stats =
      Map.new(suite.scenarios, fn s ->
        st = s.run_time_data.statistics
        key = if s.input_name in [nil, :__no_input], do: s.name, else: "#{s.name}/#{s.input_name}"
        {key, %{"median" => st.median, "p99" => st.percentiles[99]}}
      end)

    out = System.get_env("KET_BENCH_OUT", "tmp/bench/native/#{name}.json")
    File.mkdir_p!(Path.dirname(out))
    File.write!(out, Jason.encode!(stats))
    stats
  end

  @doc "`n` IPv4 tuples: the MaxMind test-DB hits first (so the test mmdb answers), then seeded public addresses."
  def ips(n, seed \\ 1) do
    known = [{81, 2, 69, 142}, {2, 125, 160, 216}, {89, 160, 20, 112}, {175, 16, 199, 0}, {216, 160, 83, 56}]
    rng = :rand.seed_s(:exsss, seed)

    {rest, _} =
      Enum.map_reduce(1..max(n - length(known), 0)//1, rng, fn _, rng ->
        {a, rng} = :rand.uniform_s(223, rng)
        {b, rng} = :rand.uniform_s(256, rng)
        {c, rng} = :rand.uniform_s(256, rng)
        {d, rng} = :rand.uniform_s(254, rng)
        {{a, b - 1, c - 1, d}, rng}
      end)

    Enum.take(known ++ rest, n)
  end

  @doc "`n` bucketing units with the length mix real apps send: app user ids, UUID strings, emails, short ints."
  def units(n, seed \\ 1) do
    rng = :rand.seed_s(:exsss, seed)

    {units, _} =
      Enum.map_reduce(1..n, rng, fn i, rng ->
        {kind, rng} = :rand.uniform_s(4, rng)
        {r, rng} = :rand.uniform_s(1_000_000_000, rng)

        unit =
          case kind do
            1 -> "user-#{r}"
            2 -> uuid(r, i)
            3 -> "person.#{r}@example.com"
            4 -> Integer.to_string(r)
          end

        {unit, rng}
      end)

    units
  end

  defp uuid(r, i) do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.hash(:md5, "#{r}:#{i}")
    :io_lib.format("~8.16.0b-~4.16.0b-~4.16.0b-~4.16.0b-~12.16.0b", [a, b, c, d, e]) |> IO.iodata_to_binary()
  end

  @chart_names ["bucket", "breakdown", "count", "uniques", "ratio"]
  @chart_types ["DateTime", "String", "UInt64", "UInt64", "Float64"]

  @doc """
  A RowBinaryWithNamesAndTypes body as ClickHouse answers a ≥ 1M-row chart (hourly buckets × a breakdown):
  `{body, rows}`.
  """
  def chart_result(rows, seed \\ 1) do
    rng = :rand.seed_s(:exsss, seed)
    start = ~U[2026-01-01 00:00:00Z]

    {data, _} =
      Enum.map_reduce(0..(rows - 1), rng, fn i, rng ->
        {c, rng} = :rand.uniform_s(100_000, rng)
        {u, rng} = :rand.uniform_s(10_000, rng)

        row = [
          DateTime.add(start, div(i, 200) * 3600, :second),
          "variant-#{rem(i, 200)}",
          c,
          u,
          u / c
        ]

        {row, rng}
      end)

    body = [Ch.RowBinary.encode_names_and_types(@chart_names, @chart_types) | Ch.RowBinary.encode_rows(data, @chart_types)]
    {IO.iodata_to_binary(body), rows}
  end

  @doc """
  A git pack (v2, undeltified blobs) of `count` script-sized objects: `{pack, [{sha1_hex, offset, size}]}`, the
  shape a `git push` of changed scripts sends (03 §21, R18).
  """
  def git_pack(count, seed \\ 1) do
    rng = :rand.seed_s(:exsss, seed)

    {objects, _} =
      Enum.map_reduce(1..count, rng, fn i, rng ->
        {lines, rng} = :rand.uniform_s(400, rng)
        body = Enum.map_join(1..lines, "\n", &"export const v#{i}_#{&1} = ctx.user?.props?.plan === \"p#{&1}\";")
        {body, rng}
      end)

    {entries, index, _} =
      Enum.reduce(objects, {[], [], 12}, fn body, {acc, idx, off} ->
        entry = [header(3, byte_size(body)), :zlib.compress(body)] |> IO.iodata_to_binary()
        sha = :crypto.hash(:sha, ["blob ", Integer.to_string(byte_size(body)), 0, body]) |> Base.encode16(case: :lower)
        {[entry | acc], [{sha, off, byte_size(body)} | idx], off + byte_size(entry)}
      end)

    body = IO.iodata_to_binary(["PACK", <<2::32, count::32>>, Enum.reverse(entries)])
    {body <> :crypto.hash(:sha, body), Enum.reverse(index)}
  end

  # pack object header: type in bits 4..6 of the first byte, size as a little-endian base-128 varint
  defp header(type, size) do
    import Bitwise
    first = type <<< 4 ||| (size &&& 0x0F)
    rest = size >>> 4
    if rest == 0, do: <<first>>, else: <<first ||| 0x80, varint(rest)::binary>>
  end

  defp varint(n) do
    import Bitwise
    if n < 0x80, do: <<n>>, else: <<(n &&& 0x7F) ||| 0x80, varint(n >>> 7)::binary>>
  end

  @doc """
  `{x, d}`: `n` behavior vectors of `d` dims as packed f32, drawn around `clusters` seeded centers (02 §9.6), plus
  matching 0/1 labels (a noisy linear rule) for propensity fits.
  """
  def behavior(n, d, clusters, seed \\ 1) do
    rng = :rand.seed_s(:exsss, seed)

    {centers, rng} =
      Enum.map_reduce(1..clusters, rng, fn _, rng ->
        Enum.map_reduce(1..d, rng, fn _, rng ->
          {z, rng} = :rand.normal_s(rng)
          {3 * z, rng}
        end)
      end)

    centers = List.to_tuple(centers)

    {rows, _} =
      Enum.map_reduce(1..n, rng, fn _, rng ->
        {j, rng} = :rand.uniform_s(clusters, rng)

        {row, rng} =
          Enum.map_reduce(elem(centers, j - 1), rng, fn c, rng ->
            {z, rng} = :rand.normal_s(rng)
            {c + z, rng}
          end)

        {u, rng} = :rand.uniform_real_s(rng)
        label = if hd(row) + 0.5 * (u - 0.5) > 0, do: 1.0, else: 0.0
        {{row, label}, rng}
      end)

    x = for {row, _} <- rows, v <- row, into: <<>>, do: <<v::float-32-little>>
    y = for {_, l} <- rows, into: <<>>, do: <<l::float-32-little>>
    %{x: x, y: y, d: d, n: n}
  end
end
