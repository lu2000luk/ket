defmodule Ket.ID.TypeTest do
  use ExUnit.Case, async: true

  alias Ket.ID

  @org Ecto.ParameterizedType.init(Ket.ID.Type, prefix: "org")

  test "init rejects an unregistered prefix" do
    assert_raise ArgumentError, fn -> Ecto.ParameterizedType.init(Ket.ID.Type, prefix: "zzz") end
  end

  test "cast, dump and load" do
    id = ID.generate("org")
    {:ok, <<_::128>> = bin} = ID.decode(id, "org")

    assert Ecto.Type.cast(@org, id) == {:ok, id}
    assert Ecto.Type.dump(@org, id) == {:ok, bin}
    assert Ecto.Type.load(@org, bin) == {:ok, id}
    assert Ecto.Type.cast(@org, nil) == {:ok, nil}
  end

  test "wrong prefix and malformed values fail" do
    prj = ID.generate("prj")
    assert Ecto.Type.cast(@org, prj) == :error
    assert Ecto.Type.dump(@org, prj) == :error
    assert Ecto.Type.cast(@org, "org_nope") == :error
    assert Ecto.Type.cast(@org, 5) == :error
    assert Ecto.Type.load(@org, "short") == :error
  end
end
