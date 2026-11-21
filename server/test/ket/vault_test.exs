defmodule Ket.VaultTest do
  # touches the :ket app env (keyring): not async
  use ExUnit.Case, async: false

  alias Ket.Vault

  @k1 {"k1", :binary.copy(<<1>>, 32)}
  @k2 {"k2", :binary.copy(<<2>>, 32)}

  setup do
    old = Application.get_env(:ket, Vault)
    on_exit(fn -> Application.put_env(:ket, Vault, old) end)
    keys([@k1])
    :ok
  end

  defp keys(list), do: Application.put_env(:ket, Vault, keys: list)

  test "round trip; the envelope carries the kid, not the plaintext" do
    {:ok, ct, "k1"} = Vault.encrypt("hunter2-secret", "row-1")
    refute ct =~ "hunter2"
    assert Vault.kid(ct) == {:ok, "k1"}
    assert Vault.decrypt(ct, "row-1") == {:ok, "hunter2-secret"}
    # a fresh data key and IV per record
    assert {:ok, ct2, _} = Vault.encrypt("hunter2-secret", "row-1")
    assert ct2 != ct
  end

  test "the payload is bound to its AAD; tampering and unknown kids are refused" do
    {:ok, ct, _} = Vault.encrypt("v", "row-1")
    assert Vault.decrypt(ct, "row-2") == {:error, :invalid}

    n = byte_size(ct) - 1
    <<head::binary-size(^n), last>> = ct
    assert Vault.decrypt(head <> <<Bitwise.bxor(last, 1)>>, "row-1") == {:error, :invalid}
    assert Vault.decrypt("junk", "row-1") == {:error, :invalid}

    keys([@k2])
    assert Vault.decrypt(ct, "row-1") == {:error, :unknown_kid}
  end

  test "keyring rotation: prepend, rewrap (payload untouched), drop the old key" do
    {:ok, ct, "k1"} = Vault.encrypt("rotate me", "aad")

    keys([@k2, @k1])
    assert Vault.active_kid() == "k2"
    # the old kid still unwraps
    assert Vault.decrypt(ct, "aad") == {:ok, "rotate me"}
    {:ok, re, "k2"} = Vault.rewrap(ct)
    # the payload part (iv, tag, ciphertext) after the 64-byte key header is the same bytes
    payload = fn x -> binary_part(x, 64, byte_size(x) - 64) end
    assert payload.(re) == payload.(ct)
    assert binary_part(re, 0, 64) != binary_part(ct, 0, 64)

    keys([@k2])
    assert Vault.decrypt(re, "aad") == {:ok, "rotate me"}
    assert Vault.decrypt(ct, "aad") == {:error, :unknown_kid}
  end

  test "no keyring: encrypt is refused" do
    keys([])
    assert Vault.encrypt("v", "a") == {:error, :no_keys}
    assert Vault.active_kid() == nil
  end

  test "keyring parsing and the fingerprint" do
    b = Base.encode64(:binary.copy(<<3>>, 32))
    assert {:ok, [{"a", _}, {"b.2", _}]} = Vault.parse_keyring("a:#{b}, b.2:#{b}")
    assert Vault.parse_keyring("a:#{b},a:#{b}") == :error
    assert Vault.parse_keyring("a:" <> Base.encode64("short")) == :error
    assert Vault.parse_keyring("no-colon") == :error
    assert Vault.parse_keyring("") == :error

    assert Vault.fingerprint("x") ==
             binary_part(Base.encode16(:crypto.hash(:sha256, "x"), case: :lower), 0, 8)
  end

  test "KET_ENCRYPTION_KEYS is parsed by Ket.Config and never echoed or dumped" do
    b = Base.encode64(:binary.copy(<<4>>, 32))
    assert {:ok, c} = Ket.Config.from_env(%{"KET_ENCRYPTION_KEYS" => "k9:#{b}"})
    assert [{"k9", <<4, _::binary>>}] = c[:encryption_keys]
    refute inspect(Ket.Config.redact(c)) =~ b

    assert {:error, msg} = Ket.Config.from_env(%{"KET_ENCRYPTION_KEYS" => "k9:#{b}x"})
    assert msg =~ "KET_ENCRYPTION_KEYS" and msg =~ "value not shown"
    refute msg =~ b

    assert {:ok, c} = Ket.Config.from_env(%{"KET_SCRIPTS_ALLOW_HTTP" => "true"})
    assert c[:scripts_allow_http]
  end
end
