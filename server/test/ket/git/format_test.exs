defmodule Ket.Git.FormatTest do
  # 03 §21.2: objects, pkt-lines, deltas and packs, without a DB. The fuzz properties are the pack fuzz target
  # (#158): any byte string, and any mutation of a valid pack, is answered with {:ok, _} or {:error, _}, never a crash.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Ket.GitFixture

  alias Ket.Git.{Object, Pack, PktLine, Walk}

  describe "objects" do
    test "ids match git (blob 'hello\\n', the empty tree)" do
      assert Object.hex(Object.sha(:blob, "hello\n")) ==
               "ce013625030ba8dba906f756967f9e9ca394464a"

      assert Object.hex(Object.sha(:tree, "")) == "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
    end

    test "commits round-trip and expose links" do
      t = sha(tree([{"100644", "a", sha(blob("x"))}]))
      p = :crypto.hash(:sha, "p")
      {:commit, body} = commit(t, [p], "msg\n", 42)
      assert {:ok, c} = Object.parse_commit(body)
      assert {c.tree, c.parents, c.time, c.message} == {t, [p], 42, "msg\n"}
      assert {:ok, [{:tree, ^t}, {:commit, ^p}]} = Object.links(:commit, body)
      assert Object.check(:commit, body) == :ok
    end

    test "signed commits keep their continuation headers" do
      t = sha(tree([]))
      ident = Object.ident("A", "a@b.c", 1)

      body =
        "tree #{Object.hex(t)}\nauthor #{ident}\ncommitter #{ident}\ngpgsig -----BEGIN\n line\n -----END\n\nm\n"

      assert {:ok, %{headers: [{"gpgsig", sig}]}} = Object.parse_commit(body)
      assert sig =~ "line"
    end

    test "trees sort like git (a directory compares as name/)" do
      s = sha(blob("x"))
      body = Object.encode_tree([{"100644", "a.b", s}, {"40000", "a", s}, {"100644", "a-b", s}])
      assert {:ok, [{_, "a-b", _}, {_, "a.b", _}, {_, "a", _}]} = Object.parse_tree(body)
      assert Object.check(:tree, body) == :ok
    end

    test "fsck refuses .git entries, bad modes, slashes and unsorted trees" do
      s = sha(blob("x"))
      entry = fn mode, name -> IO.iodata_to_binary([mode, " ", name, 0, s]) end
      assert {:error, _} = Object.check(:tree, entry.("100644", ".git"))
      assert {:error, _} = Object.check(:tree, entry.("100644", ".GIT"))
      assert {:error, _} = Object.check(:tree, entry.("100600", "a"))
      # the legacy 100664 mode passes, as in git's fsck
      assert :ok = Object.check(:tree, entry.("100664", "a"))
      # a file and a directory of the same name sort apart but repeat the name
      assert {:error, _} = Object.check(:tree, entry.("100644", "a") <> entry.("40000", "a"))
      assert {:error, _} = Object.check(:tree, entry.("100644", ".."))
      assert {:error, _} = Object.check(:tree, entry.("100644", "b") <> entry.("100644", "a"))
      assert {:error, _} = Object.check(:tree, "garbage")
      assert {:error, _} = Object.check(:commit, "tree nope\n\nmsg")
      assert {:error, _} = Object.check(:tag, "object #{Object.hex(s)}\n\n")
    end

    test "annotated tags parse" do
      s = sha(blob("x"))

      body =
        "object #{Object.hex(s)}\ntype blob\ntag v1\ntagger #{Object.ident("A", "a@b", 1)}\n\nrelease\n"

      assert {:ok, %{object: ^s, type: :blob, tag: "v1"}} = Object.parse_tag(body)
    end
  end

  describe "pkt-line" do
    test "encodes, splits side-band data and parses sections" do
      assert IO.iodata_to_binary(PktLine.line("a")) == "0006a\n"
      big = :binary.copy("x", 70_000)
      parts = big |> then(&PktLine.side_band(1, &1)) |> IO.iodata_to_binary() |> packets([])
      assert length(parts) == 2
      assert Enum.map_join(parts, fn {:data, <<1, d::binary>>} -> d end) == big

      assert {:ok, ["a", "b"], :delim, "rest"} = PktLine.read_section("0006a\n0005b0001rest")
      assert {:error, _} = PktLine.read_section("00zzab")
      assert {:error, _} = PktLine.read_section("0003")
      assert {:error, _} = PktLine.read_section("0009abc")
    end
  end

  describe "deltas" do
    test "copy and insert" do
      assert {:ok, "hello world"} = Pack.apply_delta("hello", append_delta("hello", " world"))
      assert {:ok, "abc"} = Pack.apply_delta("", append_delta("", "abc"))
    end

    test "malformed deltas are errors" do
      assert {:error, "delta base size mismatch"} =
               Pack.apply_delta("hell", append_delta("hello", "!"))

      # copy past the base
      assert {:error, _} = Pack.apply_delta("ab", <<2, 10, 0x91, 0, 10>>)
      # reserved opcode, truncated insert, result size mismatch
      assert {:error, _} = Pack.apply_delta("ab", <<2, 1, 0>>)
      assert {:error, _} = Pack.apply_delta("ab", <<2, 3, 3, ?a>>)
      assert {:error, _} = Pack.apply_delta("ab", <<2, 5, 1, ?a>>)
      assert {:error, "delta result over the size limit"} = Pack.apply_delta("ab", <<2, 100>>, 10)
    end
  end

  describe "packs" do
    test "whole objects, OFS_DELTA chains and REF_DELTA, with ids and reusable zlib streams" do
      base = blob("version one\n")
      e1 = whole(base)
      d1 = ofs_delta(byte_size(e1), append_delta("version one\n", "two\n"))
      d2 = ref_delta(sha(base), append_delta("version one\n", "three\n"))
      assert {:ok, objs} = Pack.read(pack([e1, d1, d2]))

      assert Enum.map(objs, & &1.sha) == [
               sha(base),
               Object.sha(:blob, "version one\ntwo\n"),
               Object.sha(:blob, "version one\nthree\n")
             ]

      assert :zlib.uncompress(hd(objs).z) == "version one\n"
    end

    test "thin packs resolve REF_DELTA bases through the base callback" do
      base = blob("stored\n")
      p = pack([ref_delta(sha(base), append_delta("stored\n", "more\n"))])
      assert {:error, "delta base missing"} = Pack.read(p)
      fun = fn s -> if s == sha(base), do: {:ok, :blob, "stored\n"}, else: :error end
      assert {:ok, [o]} = Pack.read(p, base: fun)
      assert o.sha == Object.sha(:blob, "stored\nmore\n")
    end

    test "a REF_DELTA whose base comes later in the pack resolves" do
      base = blob("late\n")
      p = pack([ref_delta(sha(base), append_delta("late\n", "x")), whole(base)])
      assert {:ok, objs} = Pack.read(p)
      assert length(objs) == 2
    end

    test "limits: object count, chain depth, object size, inflated total" do
      objs = for i <- 1..3, do: blob("b#{i}")
      assert {:error, "pack has 3 objects, limit 2"} = Pack.read(pack_of(objs), max_objects: 2)

      {entries, _} =
        Enum.map_reduce(1..4, {"", nil}, fn
          1, _ ->
            {whole(blob("x")), {"x", byte_size(whole(blob("x")))}}

          _, {text, last} ->
            {ofs_delta(last, append_delta(text, "x")),
             {text <> "x", byte_size(ofs_delta(last, append_delta(text, "x")))}}
        end)

      assert {:ok, _} = Pack.read(pack(entries), max_depth: 3)
      assert {:error, "delta chain deeper than 2"} = Pack.read(pack(entries), max_depth: 2)

      assert {:error, "object of 5 bytes over the 4 limit"} =
               Pack.read(pack_of([blob("12345")]), max_object_bytes: 4)

      assert {:error, "pack inflates past the limit"} =
               Pack.read(pack_of(objs), max_inflated_bytes: 5)
    end

    test "large resolved objects spill to the temp dir" do
      dir = Path.join(System.tmp_dir!(), "ket-pack-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      text = :crypto.strong_rand_bytes(2000)
      e1 = whole(blob(text))
      p = pack([e1, ofs_delta(byte_size(e1), append_delta(text, "tail"))])
      assert {:ok, [_, %{z: {:file, path}}]} = Pack.read(p, tmp_dir: dir, spill_bytes: 100)
      assert :zlib.uncompress(File.read!(path)) == text <> "tail"
    end

    test "corruption: checksum, version, truncation, trailing data, bad type" do
      good = pack_of([blob("a")])
      n = byte_size(good) - 1
      <<head::binary-size(^n), last>> = good
      assert {:error, "pack checksum mismatch"} = Pack.read(head <> <<Bitwise.bxor(last, 1)>>)
      assert {:error, "not a pack"} = Pack.read("nope")

      assert {:error, "unsupported pack version"} =
               Pack.read(
                 pack([])
                 |> then(fn <<"PACK", _::32, r::binary>> -> "PACK" <> <<9::32>> <> r end)
               )

      assert {:error, _} = Pack.read(pack([binary_part(whole(blob("abc")), 0, 4)]))

      assert {:error, "trailing data after the last object"} =
               Pack.read(pack([whole(blob("a")) <> "zz"]))

      assert {:error, "bad object type 5"} = Pack.read(pack([<<0x51>> <> :zlib.compress("a")]))
    end

    test "the writer's packs read back" do
      objs = [blob("a"), blob(""), tree([])]
      entries = for {type, body} <- objs, do: {type, byte_size(body), :zlib.compress(body)}
      bin = entries |> Pack.stream(3) |> Enum.to_list() |> IO.iodata_to_binary()
      assert {:ok, read} = Pack.read(bin)
      assert Enum.map(read, & &1.sha) == Enum.map(objs, &sha/1)
    end
  end

  describe "fuzz" do
    property "random bytes never crash the reader" do
      check all(bytes <- binary(max_length: 512), max_runs: 300) do
        assert match?({:ok, _}, Pack.read(bytes)) or match?({:error, _}, Pack.read(bytes))

        assert match?({:ok, _}, Pack.read("PACK" <> <<2::32, 1::32>> <> bytes)) or
                 match?({:error, _}, Pack.read("PACK" <> <<2::32, 1::32>> <> bytes))
      end
    end

    property "mutated valid packs (checksum fixed up) never crash the reader" do
      base = "the base text of a delta chain\n"
      e1 = whole(blob(base))
      e2 = ofs_delta(byte_size(e1), append_delta(base, "and more\n"))
      e3 = whole(tree([{"100644", "f", sha(blob(base))}]))
      valid = pack([e1, e2, e3])
      body = binary_part(valid, 0, byte_size(valid) - 20)

      check all(
              pos <- integer(12..(byte_size(body) - 1)),
              byte <- integer(0..255),
              cut <- integer(0..8),
              max_runs: 500
            ) do
        <<a::binary-size(^pos), _, b::binary>> = body
        mutated = a <> <<byte>> <> binary_part(b, 0, max(byte_size(b) - cut, 0))
        result = Pack.read(mutated <> :crypto.hash(:sha, mutated), base: fn _ -> :error end)
        assert match?({:ok, _}, result) or match?({:error, _}, result)
      end
    end

    property "random delta streams never crash apply_delta" do
      check all(base <- binary(max_length: 64), delta <- binary(max_length: 64), max_runs: 500) do
        r = Pack.apply_delta(base, delta, 4096)
        assert match?({:ok, _}, r) or match?({:error, _}, r)
      end
    end
  end

  describe "fetch plan" do
    # a linear history of `n` commits, each adding one file; returns the objects and the commit ids, oldest first
    defp history(n) do
      Enum.map_reduce(1..n, {nil, []}, fn i, {parent, entries} ->
        b = blob("v#{i}")
        entries = Enum.sort_by([{"100644", "f#{i}", sha(b)} | entries], &elem(&1, 1))
        t = tree(entries)
        c = commit(sha(t), List.wrap(parent), "c#{i}", 1_700_000_000 + i)
        {{sha(c), [c, t, b]}, {sha(c), entries}}
      end)
      |> elem(0)
    end

    defp counting_load(objects) do
      db = Map.new(objects, &{sha(&1), &1})
      seen = :counters.new(1, [])

      load = fn shas ->
        :counters.add(seen, 1, length(shas))
        Map.take(db, shas)
      end

      {load, fn -> :counters.get(seen, 1) end}
    end

    test "an incremental fetch sends the new commit only and does not walk the history behind the have" do
      commits = history(300)
      {load, loaded} = counting_load(Enum.flat_map(commits, &elem(&1, 1)))
      {have, _} = Enum.at(commits, 298)
      {want, [c, t, b]} = Enum.at(commits, 299)

      plan = Walk.plan(load, [want], [have], [], nil)
      assert plan.send == MapSet.new([want, sha(t), sha(b)])
      assert sha(c) == want
      # the want, the have and the have's tree, not 300 commits and trees
      assert loaded.() < 20
    end

    test "a clone sends everything; a merge of an old branch stops at the common commits" do
      commits = history(5)
      all = Enum.flat_map(commits, &elem(&1, 1))
      {load, _} = counting_load(all)
      {tip, _} = List.last(commits)
      assert Walk.plan(load, [tip], [], [], nil).send == MapSet.new(all, &sha/1)

      # side branch off commit 2, merged with the tip; the client has the tip
      {base, _} = Enum.at(commits, 1)
      {:ok, base_c} = Object.parse_commit(elem(hd(elem(Enum.at(commits, 1), 1)), 1))
      side = commit(base_c.tree, [base], "side", 1_700_000_100)
      merge = commit(base_c.tree, [tip, sha(side)], "merge", 1_700_000_200)
      {load, _} = counting_load([side, merge | all])
      plan = Walk.plan(load, [sha(merge)], [tip], [], nil)
      assert plan.send == MapSet.new([sha(merge), sha(side)])
    end
  end
end
