# P29 (01 §11.3, R-19): API key authenticate + grant check for a key with 50 grants and a 20-entry IP allowlist:
# `Ket.Keys.authenticate/3` (ETS row, surface, CIDR check) and the pure grant check `Ket.Authz.key_allowed?/4` (the
# compiled `%{perm_prefix => [grant]}` lookup plus glob matches). Budget 1 µs (target), 2 µs (est.). No DB: the
# cache tables are created here and the row is built by `Ket.Keys.Cache.row/3`.
# Run only when asked: `cd server && MIX_ENV=test mix run --no-start bench/authz.exs` (Windows: `scripts/dmix run
# --no-start bench/authz.exs`). Writes medians and p99 (ns) to $KET_BENCH_OUT as JSON for `mix ket.bench.compare`.
alias Ket.{Authz, Keys}
alias Ket.Keys.Cache

out = System.get_env("KET_BENCH_OUT", "tmp/bench/authz.json")
# with the app started (`mix run` without --no-start) the tables already exist
if :ets.whereis(:ket_keys_by_hash) == :undefined, do: Cache.new_tables()

alphabet = ~c"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"

b62 = fn n, width ->
  Enum.map_join(width..1//-1, fn i ->
    <<Enum.at(alphabet, rem(div(n, Integer.pow(62, i - 1)), 62))>>
  end)
end

body = "ket_sat_" <> for(_ <- 1..30, into: "", do: <<Enum.random(alphabet)>>)
token = body <> b62.(:erlang.crc32(body), 6)

org = Ket.ID.generate("org")
prj = Ket.ID.generate("prj")
envs = for _ <- 1..5, do: Ket.ID.generate("env")
resources = ~w(flags scripts insights cohorts events users computed crashes feedback experiments)

grants =
  for i <- 1..50 do
    g = %{
      "perm" => "#{Enum.at(resources, rem(i, 10))}:write",
      "envs" => [Enum.at(envs, rem(i, 5))]
    }

    if rem(i, 3) == 0, do: Map.put(g, "match", %{"flag" => ["team-#{i}-*", "*-#{i}"]}), else: g
  end

key = %Keys.Key{
  id: Ket.ID.generate("key"),
  org_id: org,
  kind: :sat,
  name: "bench",
  token_hash: Keys.hash(token),
  scopes: ["all"],
  grants: grants,
  ip_allow: for(i <- 1..19, do: "10.#{i}.0.0/16") ++ ["2001:db8::/32"],
  surfaces: ["rest", "mcp", "git"]
}

env_projects = Map.new(envs, &{&1, prj})
:ets.insert(:ket_keys_by_hash, Cache.row(key, nil, env_projects))

{:ok, actor} = Keys.authenticate(token, "rest", "10.19.4.2")

# grant 30 is flags:write on envs[0] matching team-30-*: the check must pass, and scan the other 49 to get there
res = %{org_id: org, project_id: prj, env_id: Enum.at(envs, 0)}
true = Authz.key_allowed?(actor, "flags:write", res, {"flag", "team-30-x"})
false = Authz.key_allowed?(actor, "flags:write", res, {"flag", "other"})

suite =
  Benchee.run(
    %{
      "authenticate" => fn -> Keys.authenticate(token, "rest", "10.19.4.2") end,
      "grant_check" => fn ->
        Authz.key_allowed?(actor, "flags:write", res, {"flag", "team-30-x"})
      end,
      "authenticate_and_check" => fn ->
        {:ok, a} = Keys.authenticate(token, "rest", "10.19.4.2")
        Authz.key_allowed?(a, "flags:write", res, {"flag", "team-30-x"})
      end
    },
    time: 5,
    warmup: 1,
    print: [fancy_config: false]
  )

stats =
  Map.new(suite.scenarios, fn s ->
    st = s.run_time_data.statistics
    {s.name, %{"median" => st.median, "p99" => st.percentiles[99]}}
  end)

File.mkdir_p!(Path.dirname(out))
File.write!(out, Jason.encode!(stats))
