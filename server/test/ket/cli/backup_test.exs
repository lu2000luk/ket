defmodule Ket.CLI.BackupTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Ket.CLI
  alias Ket.Test.BackupFixtures, as: F

  @moduletag :tmp_dir
  @io [tty: false, color: false, env: %{}]

  defp run(argv, opts \\ [], input \\ "") do
    me = self()

    err =
      capture_io(:stderr, fn ->
        out =
          capture_io(input, fn -> send(me, {:code, CLI.run(argv, Keyword.merge(@io, opts))}) end)

        send(me, {:out, out})
      end)

    assert_received {:code, code}
    assert_received {:out, out}
    {code, out, err}
  end

  defp fixture(name), do: Path.join(F.dir(), name)

  test "inspect prints the header without wrapped keys" do
    {0, out, _} = run(["backup", "inspect", fixture("zstd-keyring+passphrase.ketbak")])
    assert out =~ "format 1, auth dek"
    assert out =~ ~s("processedHash")
    refute out =~ "wrappedKey"

    {0, out, _} = run(["backup", "inspect", "--json", "file://" <> fixture("none-none.ketbak")])
    assert %{"format_version" => 1, "header" => %{"auth" => "keyring:test"}} = Jason.decode!(out)
  end

  test "verify and verify --deep, with the passphrase from the env or the prompt" do
    {0, out, _} = run(["backup", "verify", fixture("gzip-keyring.ketbak")])
    assert out =~ "processedHash matches" and out =~ "header authenticated"

    {0, out, _} = run(["backup", "verify", "--deep", fixture("gzip-keyring.ketbak")])
    assert out =~ "5 entries"

    pw = fixture("zstd-passphrase.ketbak")
    {0, out, _} = run(["backup", "verify", pw])
    assert out =~ "header not verified"

    env = %{"KET_BACKUP_PASSPHRASE" => F.passphrase()}
    {0, out, _} = run(["backup", "verify", "--deep", pw], env: env)
    assert out =~ "5 entries"

    {0, out, _} = run(["backup", "verify", "--deep", pw], [], F.passphrase() <> "\n")
    assert out =~ "5 entries"

    {4, _, err} = run(["backup", "verify", "--deep", pw], [], "wrong\n")
    assert err =~ "no recipient opened"

    {0, out, _} =
      run(["backup", "verify", "--deep", "--json", fixture("zstd-none-noauth.ketbak")])

    assert %{"deep" => true, "auth" => "unauthenticated", "entries" => 5} = Jason.decode!(out)
  end

  test "exit codes: mismatch 3, version 5, usage and missing input 2", %{tmp_dir: dir} do
    bin = File.read!(fixture("none-none.ketbak"))

    flipped = Path.join(dir, "flipped.ketbak")
    File.write!(flipped, F.flip(bin, byte_size(bin) - 20))
    {3, _, err} = run(["backup", "verify", flipped])
    assert err =~ "processedHash"

    <<magic::binary-8, _::16, rest::binary>> = bin
    newer = Path.join(dir, "v2.ketbak")
    File.write!(newer, <<magic::binary, 2::16, rest::binary>>)
    {5, _, err} = run(["backup", "inspect", newer])
    assert err =~ "upgrade Ket"

    {2, _, _} = run(["backup", "verify", Path.join(dir, "missing.ketbak")])
    {2, _, err} = run(["backup", "inspect", "s3://bucket/x.ketbak"])
    # remote URLs are read since #252; without credentials the CLI asks for them
    assert err =~ "KET_BACKUP_ACCESS_KEY_ID"
    {2, _, _} = run(["backup"])
    {2, _, _} = run(["backup", "verify", "--bogus", flipped])
  end

  test "help lists the backup command" do
    {0, out, _} = run(["help"])
    assert out =~ "  backup create [--scope S]"
  end
end
