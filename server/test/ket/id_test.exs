defmodule Ket.IDTest do
  use ExUnit.Case, async: true

  alias Ket.ID

  test "registry matches the table in 01 §4.2" do
    doc = File.read!(Path.expand("../../../docs/plan/01-architecture.md", __DIR__))
    [_, table] = String.split(doc, "Registered prefixes", parts: 2)
    [table | _] = String.split(table, "CI lint `plan-registry`", parts: 2)

    documented =
      for row <- String.split(table, "\n"),
          cell <- row |> String.split("|") |> Enum.drop(1) |> Enum.take_every(2),
          [_, prefix] <- [Regex.run(~r/^\s*`([a-z]{2,8})`\s*$/, cell)],
          do: prefix

    assert Enum.sort(documented) == Enum.sort(ID.prefixes())
  end

  test "generated ids round trip and have the documented shape" do
    for _ <- 1..200, prefix <- ["org", "vk", "evt"] do
      id = ID.generate(prefix)
      assert id =~ ~r/\A#{prefix}_[0-7][0-9a-hjkmnp-tv-z]{25}\z/
      assert {:ok, {^prefix, bin}} = ID.decode(id)
      assert ID.encode(prefix, bin) == id
      assert {:ok, ^bin} = ID.decode(id, prefix)
      # RFC 9562 version 7, variant 10
      assert <<_::48, 7::4, _::12, 2::2, _::62>> = bin
    end
  end

  test "encoding of fixed values" do
    assert ID.encode("prj", <<0::128>>) == "prj_00000000000000000000000000"

    assert ID.encode("prj", <<0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF::128>>) ==
             "prj_7zzzzzzzzzzzzzzzzzzzzzzzzz"

    assert {:ok, {"prj", <<0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF::128>>}} =
             ID.decode("prj_7zzzzzzzzzzzzzzzzzzzzzzzzz")
  end

  test "ids from different milliseconds sort by time, as strings and as bytes" do
    ids =
      for _ <- 1..20 do
        Process.sleep(2)
        ID.generate("evt")
      end

    assert Enum.sort(ids) == ids
    bins = for id <- ids, do: elem(ID.decode(id, "evt"), 1)
    assert Enum.sort(bins) == bins
  end

  test "ids from different microseconds of one millisecond sort by time" do
    ids =
      for _ <- 1..20 do
        t = System.system_time(:microsecond)
        wait_past(t)
        ID.generate("evt")
      end

    assert Enum.sort(ids) == ids
  end

  test "wrong or unregistered prefixes are rejected" do
    id = ID.generate("org")
    suffix = String.slice(id, 4..-1//1)
    assert ID.decode(id, "prj") == :error
    assert ID.decode("zzz_" <> suffix) == :error
    assert {:ok, _} = ID.decode("org_" <> suffix, "org")
    assert_raise FunctionClauseError, fn -> ID.encode("zzz", <<0::128>>) end
  end

  test "malformed input is rejected" do
    valid = "org_01jdc3v6p8fq2t9x7n4k5m3w2a"
    assert {:ok, _} = ID.decode(valid)

    for bad <- [
          nil,
          123,
          "",
          "org",
          "org_",
          "_01jdc3v6p8fq2t9x7n4k5m3w2a",
          "01jdc3v6p8fq2t9x7n4k5m3w2a",
          "org_01jdc3v6p8fq2t9x7n4k5m3w2",
          "org_01jdc3v6p8fq2t9x7n4k5m3w2aa",
          "org_01JDC3V6P8FQ2T9X7N4K5M3W2A",
          "org_01jdc3v6p8fq2t9x7n4k5m3w2u",
          "org_01jdc3v6p8fq2t9x7n4k5m3w2i",
          "org_81jdc3v6p8fq2t9x7n4k5m3w2a",
          "org__01jdc3v6p8fq2t9x7n4k5m3w2a",
          "org_01jdc3v6p8fq2t9x7n4k5m3w2a_x"
        ] do
      assert ID.decode(bad) == :error, inspect(bad)
    end
  end

  describe "UUIDv8 name-based ids" do
    setup do: %{env: ID.generate("env")}

    test "usr is deterministic, version 8, and separates kind, env and distinct id", %{env: env} do
      id = ID.derive_user(env, :app_user, "42")
      assert id == ID.derive_user(env, :app_user, "42")
      assert {:ok, {"usr", <<_::48, 8::4, _::12, 2::2, _::62>>}} = ID.decode(id)
      assert id != ID.derive_user(env, :anonymous, "42")
      assert id != ID.derive_user(env, :app_user, "43")
      assert id != ID.derive_user(ID.generate("env"), :app_user, "42")
    end

    # Known-answer vectors (02 8.1): other implementations must reproduce these exactly.
    test "known-answer vectors" do
      env = "env_01jdc3v6p8fq2t9x7n4k5m3w2a"
      assert ID.derive_user(env, :anonymous, "42") == "usr_2vkqwetsp2gqfv7q0avvdbsnvc"
      assert ID.derive_user(env, :app_user, "alice") == "usr_0xe6d1jyv3hzka3mjg3zcawg2c"
      assert ID.derive_issue(env, "fp1") == "iss_5660qhh42yh0r8zmhd966e0vjb"
    end

    test "iss is deterministic and version 8", %{env: env} do
      id = ID.derive_issue(env, "fp1")
      assert id == ID.derive_issue(env, "fp1")
      assert id != ID.derive_issue(env, "fp2")
      assert {:ok, {"iss", <<_::48, 8::4, _::12, 2::2, _::62>>}} = ID.decode(id)
    end

    test "env id must be an env_ id" do
      assert_raise ArgumentError, fn -> ID.derive_user(ID.generate("org"), :app_user, "x") end
      assert_raise ArgumentError, fn -> ID.derive_issue("nope", "x") end
    end
  end

  defp wait_past(t), do: if(System.system_time(:microsecond) > t, do: :ok, else: wait_past(t))
end
