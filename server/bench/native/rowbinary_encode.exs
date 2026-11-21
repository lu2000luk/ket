# Native offload candidate: RowBinary encode (01 §11.4, 10-decisions ADR-48). Rule: fuse encoding into the ket_wire
# decode output when encode is >= 15 % of edge CPU per event (I4 <= 15 µs/event, 02 §16). This harness times the
# three CPU stages of one request on one core (KPK decode in the NIF, `Ket.Ingest.Enrich.run/3`,
# `Ket.Ingest.Rows.encode_each/3` for `events`) and prints encode's share. Decompression, HTTP and the WAL append
# are left out, so the printed share is an upper bound of encode's share of I4. Not run in CI.
#
#   cd server && MIX_ENV=test mix run --no-start bench/native/rowbinary_encode.exs     (or: just bench native)
#   Windows: MIX_ENV=test scripts/dmix run --no-start bench/native/rowbinary_encode.exs
#   ... rowbinary_encode.exs quick                                                   # smoke run
#
# Fixtures: KPK web batches from test/support/fixtures/kpk.ex (50 and 1000 events, the 12-key web context).
Code.require_file("../../../bench/fixtures/native/fixtures.exs", __DIR__)

Code.ensure_loaded?(Ket.Fixtures.KPK) or
  Code.require_file("../../test/support/fixtures/kpk.ex", __DIR__)

alias Ket.Bench.NativeFixtures, as: F
alias Ket.Fixtures.KPK
alias Ket.Ingest.{Enrich, EnvConfig, Rows}

:erlang.system_flag(:schedulers_online, 1)
:erlang.system_flag(:dirty_cpu_schedulers_online, 1)
{:ok, _} = Application.ensure_all_started([:ua_inspector, :locus])
{:ok, _} = Ket.Ingest.UA.start_link([])

env = Ket.ID.generate("env")
cfg = %{EnvConfig.default() | store_ip: :truncated}

meta = %{
  env_id: env,
  key_kind: :pk,
  key_id: "key_bench",
  ip: "203.0.113.9",
  user_agent:
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_1) AppleWebKit/605.1.15 Version/18.1 Safari/605.1.15",
  received_at: System.os_time(:millisecond),
  ts_offset_ms: 0
}

inputs =
  for n <- [50, 1000], into: %{} do
    frame = KPK.frame(KPK.web_events(n))
    {:ok, batch} = Ket.Wire.decode(frame)
    events = for ev <- batch.events, do: Tuple.insert_at(ev, 13, false)
    {rows, _warnings} = Enrich.run(events, cfg, meta)
    {"web-#{n}", %{frame: frame, events: events, rows: rows, n: n}}
  end

suite =
  Benchee.run(
    %{
      "decode" => fn i -> Ket.Wire.decode(i.frame) end,
      "enrich" => fn i -> Enrich.run(i.events, cfg, meta) end,
      "encode" => fn i -> Rows.encode_each(:events, env, i.rows) end
    },
    F.bench_opts(inputs: inputs)
  )

stats = F.write_stats(suite, "rowbinary_encode")

IO.puts("\nADR-48 RowBinary encode (move when >= 15 % of edge CPU, I4):")

for {name, %{n: n}} <- Enum.sort(inputs) do
  per = fn stage -> stats["#{stage}/#{name}"]["median"] / n / 1000 end
  [d, e, w] = Enum.map(~w(decode enrich encode), per)
  share = w / (d + e + w)

  verdict =
    if share >= 0.15, do: "candidate for ket_wire fusion (#149)", else: "below 15 % -> no move"

  IO.puts(
    "  #{name}: decode #{Float.round(d, 2)} µs/ev, enrich #{Float.round(e, 2)} µs/ev, encode #{Float.round(w, 2)} µs/ev " <>
      "= #{Float.round(share * 100, 1)} % of the measured stages: #{verdict}"
  )
end
