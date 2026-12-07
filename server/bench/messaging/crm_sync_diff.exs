# F20 (05 §15, roadmap #120): CRM sync diff, 1M members x 10 properties, destination time excluded. This harness
# measures the Elixir side of one 1000-member page (hash every record, compare against the page's state rows: half
# unchanged, a quarter changed, a quarter new); a run is 1000 such pages plus the analytics page reads
# (`Ket.Cohorts.export/3`, `members_among/4`) and the app-DB state reads. Not in the bench-micro gate; run on request:
#   cd server && MIX_ENV=test mix run --no-start bench/messaging/crm_sync_diff.exs
#   (Windows: MIX_ENV=test scripts/dmix run --no-start bench/messaging/crm_sync_diff.exs)
alias Ket.Messaging.Sync.{Engine, Member}

props = fn n -> Map.new(1..10, &{"field_#{&1}", "value #{n} #{&1}"}) end

records =
  for n <- 1..1000 do
    user = "usr_" <> String.pad_leading(Integer.to_string(n), 26, "0")

    %{
      user_id: user,
      match: "u#{n}@example.com",
      props: props.(n),
      remote_id: nil,
      ket_created: false,
      op: :add
    }
  end

state =
  for {r, i} <- Enum.with_index(records), rem(i, 4) != 0, into: %{} do
    hash = if rem(i, 4) == 1, do: 0, else: Engine.props_hash(r.match, r.props)

    {r.user_id,
     %Member{user_id: r.user_id, props_hash: hash, remote_id: "r#{i}", ket_created: true}}
  end

Benchee.run(
  %{"diff one 1000-member page (10 props)" => fn -> Engine.diff_state(records, state) end},
  time: 5,
  warmup: 1
)
