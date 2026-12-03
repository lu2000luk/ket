defmodule Ket.Backups.FormatTest do
  use ExUnit.Case, async: true

  alias Ket.Backups.{Crypto, Format, Frames}
  alias Ket.Test.BackupFixtures, as: F

  @moduletag :tmp_dir
  # fast Argon2 for files written here; the committed fixtures use the defaults
  @kdf %{"m" => 1024, "t" => 1, "p" => 1}
  @region 65_536

  defp fast(opts), do: opts ++ [kdf: @kdf]

  defp deep(src, opts \\ []), do: Format.reduce(src, %{}, &F.collect/2, opts)

  describe "fixtures (format 1)" do
    if System.get_env("KET_REGEN_BACKUP_FIXTURES") == "1" do
      test "regenerate test/fixtures/backup/v1" do
        File.mkdir_p!(F.dir())

        for {name, opts} <- F.combos(),
            do: assert({:ok, _} = F.write(Path.join(F.dir(), name), opts))
      end
    end

    test "every compression × encryption combination opens and holds the fixture content" do
      expected = F.content(F.entries())

      files =
        F.dir() |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".ketbak")) |> Enum.sort()

      assert files == F.combos() |> Enum.map(&elem(&1, 0)) |> Enum.sort()

      for name <- files do
        path = Path.join(F.dir(), name)
        assert {:ok, info} = Format.read_header(path)
        h = info.header
        assert info.version == 1 and h["formatVersion"] == 1
        assert {:ok, content, report} = deep(path, passphrase: F.passphrase())
        assert content == expected, name
        assert report.deep

        [comp, enc | _] = String.split(Path.rootname(name), "-", parts: 3)
        assert h["compression"]["compAlgo"] == comp
        assert h["compression"]["compressed"] == (comp != "none")
        assert h["encrypted"] == (enc != "none")

        cond do
          enc != "none" -> assert h["auth"] == "dek" and report.auth == :verified
          name =~ "noauth" -> assert h["auth"] == "none" and report.auth == :unauthenticated
          true -> assert h["auth"] == "keyring:test" and report.auth == :verified
        end

        if comp == "none" and enc == "none", do: assert(h["processedHash"] == h["rawHash"])
        assert {:ok, %{deep: false}} = Format.verify(path)
      end
    end

    test "keyring+passphrase files open with either recipient" do
      path = Path.join(F.dir(), "gzip-keyring+passphrase.ketbak")
      bin = File.read!(path)
      assert {:ok, _, %{auth: :verified}} = deep({:binary, bin})

      # only the passphrase recipient left: the keyring one is removed from the header (the MAC breaks, so the
      # read stops right after the passphrase opened the DEK)
      no_keyring =
        F.rewrite_header(bin, fn h ->
          update_in(
            h,
            ["encryption", "recipients"],
            &Enum.reject(&1, fn r -> r["type"] == "keyring" end)
          )
        end)

      assert {:error, %{code: :backup_key_failed, details: %{reason: "no_key"}}} =
               deep({:binary, no_keyring})

      assert {:error, %{code: :backup_hash_mismatch, message: msg}} =
               deep({:binary, no_keyring}, passphrase: F.passphrase())

      assert msg =~ "MAC"
    end

    test "the header leaves out wrapped keys when shown" do
      {:ok, info} = Format.read_header(Path.join(F.dir(), "zstd-keyring+passphrase.ketbak"))
      shown = Format.public_header(info.header)
      assert Enum.all?(shown["encryption"]["recipients"], &(not Map.has_key?(&1, "wrappedKey")))
      assert Enum.any?(shown["encryption"]["recipients"], &(&1["kdf"]["m"] == 65_536))
    end
  end

  describe "round trips" do
    test "every combination written here reads back", %{tmp_dir: dir} do
      expected = F.content(F.entries())

      for {name, opts} <- F.combos() do
        path = Path.join(dir, name)
        assert {:ok, header} = F.write(path, fast(opts), chunk_size: 4096)
        refute File.exists?(path <> ".partial")
        result = deep(path, passphrase: F.passphrase())
        assert match?({:ok, ^expected, _}, result), "#{name}: #{inspect(result)}"
        assert header["processedSize"] == File.stat!(path).size - @region
        assert {:ok, %{entries: 5}} = Format.verify(path, deep: true, passphrase: F.passphrase())
      end
    end

    test "large raw entries and row batches split into frames of at most 1 MiB", %{tmp_dir: dir} do
      path = Path.join(dir, "big.ketbak")
      blob = :crypto.strong_rand_bytes(2_500_000)
      rows = for i <- 1..3000, do: [i, String.duplicate("x", 1000)]

      entries = [
        %{begin: %{path: "objects/blob"}, data: [blob]},
        %{begin: %{path: "app_db/wide", table: "wide"}, data: [{:rows, rows}]}
      ]

      assert {:ok, _} = Format.write(path, entries, compression: :none, recipients: [])

      sizes =
        Format.reduce(path, [], fn
          {:data, _, b}, acc -> [byte_size(b) | acc]
          {:rows, _, r}, acc -> [{:rows, length(r)} | acc]
          _, acc -> acc
        end)

      assert {:ok, events, _} = sizes
      assert Enum.all?(events, &(is_tuple(&1) or &1 <= 1_048_576))
      assert Enum.sum(for n <- events, is_integer(n), do: n) == 2_500_000
      assert Enum.sum(for {:rows, n} <- events, do: n) == 3000
      assert Enum.count(events, &is_tuple/1) > 1
      assert {:ok, %{"objects/blob" => {:raw, ^blob}}, _} = deep(path)
    end

    test "invalid write options are refused", %{tmp_dir: dir} do
      path = Path.join(dir, "x.ketbak")
      assert {:error, %{code: :invalid_input}} = Format.write(path, [], compression: {:zstd, 22})
      assert {:error, %{code: :invalid_input}} = Format.write(path, [], compression: {:gzip, 0})
      assert {:error, %{code: :invalid_id}} = Format.write(path, [], backup_id: "prj_x")
      assert {:error, %{code: :invalid_input}} = Format.write(path, [], chunk_size: 0)

      assert {:error, %{code: :invalid_input}} =
               Format.write(path, [], chunk_size: 16 * 1_048_576 + 1)

      assert {:error, %{code: :invalid_input}} =
               Format.write(path, [], recipients: [{:passphrase, "pw"}], kdf: %{"m" => 3000})

      refute File.exists?(path) or File.exists?(path <> ".partial")
    end
  end

  describe "tampering" do
    defp positions(bin) do
      <<_::binary-16, n::32, _::binary>> = bin
      header = Enum.to_list(0..(52 + n - 1))
      padding = Enum.take_every((52 + n)..(@region - 1), 997)
      # every body byte of the compressed fixtures; every 13th of the 46 KB uncompressed one
      body =
        Enum.take_every(
          @region..(byte_size(bin) - 1),
          if(byte_size(bin) > 100_000, do: 13, else: 1)
        )

      header ++ padding ++ body
    end

    test "any bit flip in the header, padding or body fails" do
      for name <-
            ~w(zstd-keyring.ketbak none-none.ketbak zstd-none-noauth.ketbak gzip-keyring.ketbak) do
        bin = File.read!(Path.join(F.dir(), name))
        assert {:ok, _, %{auth: auth}} = deep({:binary, bin})

        # noticed: refused, or the header can no longer be authenticated (a flip in the auth kid)
        for pos <- positions(bin) do
          result = deep({:binary, F.flip(bin, pos)})

          assert match?({:error, %Ket.Error{}}, result) or elem(result, 2).auth != auth,
                 "#{name}: flip at #{pos} went unnoticed"
        end
      end
    end

    test "dropped, reordered, truncated or appended chunks fail", %{tmp_dir: dir} do
      path = Path.join(dir, "chunks.ketbak")
      data = :crypto.strong_rand_bytes(10_000)

      {:ok, _} =
        Format.write(path, [%{begin: %{path: "objects/x"}, data: [data]}],
          compression: :none,
          recipients: [:keyring],
          chunk_size: 1024
        )

      <<head::binary-size(@region), body::binary>> = File.read!(path)
      chunks = for <<c::binary-size(1040) <- body>>, do: c
      tail = binary_part(body, length(chunks) * 1040, byte_size(body) - length(chunks) * 1040)
      all = chunks ++ [tail]
      assert length(all) > 4

      cases = %{
        dropped: List.delete_at(all, 2),
        reordered: [Enum.at(all, 0), Enum.at(all, 2), Enum.at(all, 1) | Enum.drop(all, 3)],
        last_dropped: Enum.drop(all, -1),
        truncated: Enum.drop(all, -1) ++ [binary_part(tail, 0, byte_size(tail) - 1)],
        appended_copy: all ++ [hd(all)],
        appended_bytes: all ++ ["x"]
      }

      for {what, parts} <- cases do
        assert {:error, %{code: :backup_hash_mismatch}} =
                 deep({:binary, IO.iodata_to_binary([head | parts])}),
               "#{what} went unnoticed"
      end
    end

    test "the STREAM cipher alone catches chunk edits" do
      key = :crypto.strong_rand_bytes(32)
      st = Crypto.sealer(key, <<1::128>>, <<7::56>>, 16)
      {st, chunks} = Crypto.seal(st, :crypto.strong_rand_bytes(100))
      chunks = chunks ++ [Crypto.seal_final(st)]

      open = fn parts ->
        try do
          o = Crypto.opener(key, <<1::128>>, <<7::56>>, 16)
          {o, acc} = Crypto.open(o, IO.iodata_to_binary(parts), [], &[&1 | &2])
          IO.iodata_to_binary(Enum.reverse([Crypto.open_final(o) | acc]))
        catch
          {:chunk, _} -> :failed
        end
      end

      assert byte_size(open.(chunks)) == 100
      assert open.(List.delete_at(chunks, 1)) == :failed
      assert open.(Enum.drop(chunks, -1)) == :failed
      assert open.(chunks ++ [hd(chunks)]) == :failed
      assert open.([Enum.at(chunks, 1), hd(chunks) | Enum.drop(chunks, 2)]) == :failed
    end
  end

  describe "frames" do
    test "a DATA frame with compressed ETF is refused before it is decoded" do
      begin = IO.iodata_to_binary(Frames.frame(1, Jason.encode!(%{path: "t", codec: "etf"})))
      bomb = :erlang.term_to_binary({:rows, [List.duplicate(0, 100_000)]}, [:compressed])
      assert <<131, 80, _::binary>> = bomb
      data = IO.iodata_to_binary(Frames.frame(2, bomb))

      assert {:frames, msg} =
               catch_throw(Frames.feed(Frames.parser(), begin <> data, nil, fn _, a -> a end))

      assert msg =~ "compressed ETF"
    end
  end

  describe "versions" do
    defp fixture, do: File.read!(Path.join(F.dir(), "zstd-keyring.ketbak"))

    defp with_version(bin, v) do
      <<magic::binary-8, _::16, rest::binary>> = bin
      <<magic::binary, v::16, rest::binary>>
    end

    test "a version 2 file is refused before its JSON is parsed" do
      # the JSON is garbage: a parse would fail with another code
      bin = fixture()
      <<pre::binary-52, _::binary-4, rest::binary>> = bin
      garbage = with_version(<<pre::binary, "{{{{", rest::binary>>, 2)

      assert {:error, %{code: :backup_format_too_new, message: msg}} =
               Format.read_header({:binary, garbage})

      assert msg =~ "backup format 2" and msg =~ "reads up to 1" and msg =~ "upgrade Ket"

      assert {:error, %{code: :backup_format_too_new}} =
               Format.verify({:binary, garbage}, deep: true)

      # with a readable header the message names the Ket that wrote it (ketVersion is frozen)
      assert {:error, %{message: msg}} = Format.read_header({:binary, with_version(bin, 2)})
      assert msg =~ "(Ket "
    end

    test "version 0, the reserved range and unknown flags are refused" do
      bin = fixture()

      for v <- [0, 0x8000, 0xFFFF] do
        assert {:error, %{code: :backup_format_unknown}} =
                 Format.read_header({:binary, with_version(bin, v)})
      end

      <<a::binary-10, _::16, b::binary>> = bin

      assert {:error, %{code: :backup_format_unknown, message: msg}} =
               Format.read_header({:binary, <<a::binary, 4::16, b::binary>>})

      assert msg =~ "flags"
      assert {:error, %{code: :backup_format_unknown}} = Format.read_header({:binary, "short"})

      assert {:error, %{code: :backup_format_unknown}} =
               Format.read_header({:binary, String.duplicate("x", 100)})

      assert {:error, %{code: :not_found}} = Format.read_header("/nonexistent/x.ketbak")
    end

    test "an unknown critical field is refused", %{tmp_dir: dir} do
      path = Path.join(dir, "crit.ketbak")
      {:ok, _} = F.write(path, [compression: :none, recipients: []], critical: ["chainedBase"])

      assert {:error, %{code: :backup_critical_unknown, details: %{critical: ["chainedBase"]}}} =
               Format.read_header(path)
    end

    test "oversized Argon2 parameters are refused before any key derivation", %{tmp_dir: dir} do
      path = Path.join(dir, "kdf.ketbak")
      {:ok, _} = F.write(path, fast(compression: :none, recipients: [{:passphrase, "pw"}]))
      bin = File.read!(path)
      assert {:ok, _, _} = deep({:binary, bin}, passphrase: "pw")

      for {k, v} <- [{"m", 4_194_304}, {"t", 11}, {"p", 1000}] do
        evil =
          F.rewrite_header(bin, fn h ->
            update_in(h, ["encryption", "recipients"], fn [r] -> [put_in(r, ["kdf", k], v)] end)
          end)

        assert {:error, %{code: :backup_key_failed, details: %{kdf: _}}} =
                 deep({:binary, evil}, passphrase: "pw")
      end
    end
  end

  describe "keys" do
    test "a passphrase-only file needs the right passphrase for a deep read", %{tmp_dir: dir} do
      path = Path.join(dir, "pw.ketbak")
      {:ok, _} = F.write(path, fast(compression: {:gzip, 1}, recipients: [{:passphrase, "pw"}]))

      assert {:error, %{code: :backup_key_failed, details: %{reason: "no_key"}}} = deep(path)
      assert {:error, %{code: :backup_key_failed}} = deep(path, passphrase: "nope")
      assert {:ok, %{auth: :unverified, deep: false}} = Format.verify(path)
      assert {:ok, %{auth: :verified}} = Format.verify(path, passphrase: "pw")
      assert {:ok, _, %{auth: :verified}} = deep(path, passphrase: "pw")
    end
  end

  describe "memory" do
    @tag timeout: 900_000
    test "a 2 GiB generated stream round-trips with the process heap ≤ 64 MiB", %{tmp_dir: dir} do
      path = Path.join(dir, "big.ketbak")
      parent = self()
      mib = 1_048_576

      {pid, ref} =
        spawn_monitor(fn ->
          # 64 MiB in words, counting the off-heap binaries the process references
          Process.flag(:max_heap_size, %{
            size: div(64 * mib, :erlang.system_info(:wordsize)),
            kill: true,
            error_logger: false,
            include_shared_binaries: true
          })

          data = Stream.map(0..2047, &:binary.copy(<<&1::32>>, div(mib, 4)))
          entries = [%{begin: %{path: "objects/big"}, data: data}]

          {:ok, header} =
            Format.write(path, entries, compression: {:zstd, 1}, recipients: [:keyring])

          {:ok, n, _} =
            Format.reduce(path, 0, fn
              {:data, _, b}, n -> n + byte_size(b)
              _, n -> n
            end)

          send(parent, {:done, header, n})
        end)

      assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 900_000
      assert reason == :normal, "the stream process died: #{inspect(reason)} (heap limit?)"
      assert_received {:done, header, n}
      assert n == 2048 * mib
      assert header["rawSize"] > 2048 * mib
      assert header["encrypted"]
    end
  end
end
