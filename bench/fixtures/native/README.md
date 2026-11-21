Seeded fixture generators for the native offload harnesses in `server/bench/native/` (01 §11.4, roadmap #147):
`fixtures.exs` (`Ket.Bench.NativeFixtures`) builds IP lists, bucketing units, ≥ 1M-row RowBinaryWithNamesAndTypes chart
bodies, git packs and behavior vectors. Generated at harness start, so nothing large is committed; the same seed gives
the same bytes, so an Elixir path and its Rust candidate (#149) see identical inputs.
