defmodule KetSdk.LimitsTest do
  use ExUnit.Case, async: true

  alias KetSdk.Limits

  test "properties leave room for the context keys under the server's 512-key cap" do
    props = Map.new(1..600, &{"p#{&1}", &1})
    ctx = [{"$lib", "ket-elixir"}, {"$lib_version", "1.0.0"}]
    e = %{event: "e", anonymous_id: "a", ts: 0, properties: props, context: ctx, set: props}

    {:ok, out, 0} = Limits.sanitize(e)
    assert length(out.properties) == 510
    assert out.context == ctx
    assert length(out.set) == 512
  end
end
