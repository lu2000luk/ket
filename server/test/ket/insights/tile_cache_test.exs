defmodule Ket.Insights.TileCacheTest do
  # 15 §5.8 (#284 review): the run cache is bounded by bytes, skips oversized results and evicts the oldest
  # entries instead of refusing new keys.
  use ExUnit.Case, async: false

  alias Ket.Insights.TileCache

  setup do
    TileCache.clear()
    on_exit(fn -> Application.delete_env(:ket, TileCache) end)
  end

  defp blob(n), do: %{"rows" => [String.duplicate("x", n)]}

  test "oversized results are not kept; past the byte budget the oldest go and new keys still land" do
    size = :erlang.external_size(blob(1000))

    Application.put_env(:ket, TileCache,
      max_entry_bytes: 2000,
      max_bytes: size * 3,
      max_entries: 100
    )

    TileCache.put("big", blob(5000))
    assert TileCache.get("big") == nil

    for k <- ~w(a b c), do: TileCache.put(k, blob(1000))
    assert TileCache.bytes() == size * 3
    # make the order unambiguous: a is oldest
    for {k, age} <- [{"a", 3}, {"b", 2}, {"c", 1}] do
      {r, at} = TileCache.get(k)
      :ets.insert(:ket_tile_cache, {k, r, at - age * 1000, size})
    end

    TileCache.put("d", blob(1000))
    assert TileCache.get("d") != nil
    assert TileCache.get("a") == nil and TileCache.get("b") == nil
    assert TileCache.get("c") != nil
    assert TileCache.bytes() == size * 2

    # replacing a key counts its bytes once
    TileCache.put("d", blob(1000))
    assert TileCache.bytes() == size * 2
  end

  test "past the entry bound new keys are still cached" do
    Application.put_env(:ket, TileCache, max_entries: 10)
    for i <- 1..11, do: TileCache.put("k#{i}", blob(10))
    assert TileCache.get("k11") != nil
    assert :ets.info(:ket_tile_cache, :size) <= 10
  end
end
