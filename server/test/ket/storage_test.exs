defmodule Ket.StorageTest do
  use ExUnit.Case, async: true

  # a test that writes objects without its own root must not hit /var/lib/ket/objects, which a non-root CI user
  # cannot write (config/runtime.exs)
  test "the test env's default storage root is a writable dir under _build" do
    assert "file://" <> dir = Application.get_env(:ket, :boot)[:storage_url]
    assert String.starts_with?(dir, Mix.Project.build_path())
    key = "storage-test/" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    assert {:ok, 1} = Ket.Storage.FS.put(dir, key, "x")
    assert {:ok, "x"} = Ket.Storage.FS.get(dir, key)
    assert :ok = Ket.Storage.FS.delete(dir, key)
  end
end
