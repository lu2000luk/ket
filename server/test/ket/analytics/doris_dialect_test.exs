defmodule Ket.Analytics.DorisDialectTest do
  # The Doris inliner (11 §4.3: typed literals instead of server-side prepared statements, fuzzed with hostile
  # strings) and the Stream Load JSON-lines encoder (11 §4.4).
  use ExUnit.Case, async: true

  alias Ket.Analytics.Dialect.Doris, as: D
  alias Ket.Analytics.Doris.Encoder

  describe "final/1 and sample/2" do
    test "final drops soft-deleted rows of the is_deleted tables, other tables stay bare" do
      assert D.final("ket.cohort_members") ==
               "(SELECT * FROM ket.cohort_members WHERE is_deleted = 0) AS cohort_members"

      for t <- ~w(user_id_overrides user_properties group_properties),
          do: assert(D.final("ket." <> t) =~ "WHERE is_deleted = 0) AS #{t}")

      assert D.final("ket.events") == "ket.events"
    end

    test "sample is a FROM item with a non-negative hash bucket" do
      sql = D.sample("ket.events", 0.1)

      assert sql ==
               "(SELECT * FROM ket.events WHERE pmod(murmur_hash3_64(distinct_id), 10000) < 1000) AS events"
    end
  end

  describe "render/2" do
    test "placeholders become typed literals; string literals in the SQL are left alone" do
      uuid = <<1::128>>

      {sql, []} =
        D.render(
          "SELECT '{a:String}' AS x FROM t WHERE e = {p0:String} AND u = {p1:UUID} AND n = {p2:Int64} " <>
            "AND f = {p3:Float64} AND l IN {p4:Array(String)} AND d = {p5:DateTime64(3, 'UTC')} AND z = {p6:Nullable(String)}",
          %{
            "p0" => "it's",
            "p1" => uuid,
            "p2" => -3,
            "p3" => 2.0,
            "p4" => ["a", "b"],
            "p5" => ~U[2026-01-02 03:04:05.678Z],
            "p6" => nil
          }
        )

      assert sql ==
               "SELECT '{a:String}' AS x FROM t WHERE e = 'it\\'s' AND u = '00000000-0000-0000-0000-000000000001' " <>
                 "AND n = -3 AND f = 2.0 AND l IN ['a', 'b'] AND d = '2026-01-02 03:04:05.678' AND z = NULL"
    end

    test "a missing parameter raises, atom keys are accepted" do
      assert_raise ArgumentError, fn -> D.render("SELECT {x:String}", %{}) end
      assert {"SELECT 1", []} = D.render("SELECT {n:UInt64}", %{n: 1})
    end

    test "fuzz: any byte string is one literal that reads back as itself" do
      alphabet = [?', ?\\, ?", 0, ?\n, ?\r, 26, ?;, ?-, ?/, ?*, ?a, 0xC3, 0xA9, ?{, ?}]

      for _ <- 1..500 do
        s = for _ <- 1..Enum.random(0..40)//1, into: "", do: <<Enum.random(alphabet)>>
        lit = D.lit(s)
        assert String.starts_with?(lit, "'") and String.ends_with?(lit, "'")
        assert unescape(binary_part(lit, 1, byte_size(lit) - 2)) == {:ok, s}
      end
    end

    test "identifiers are backquoted with ` doubled" do
      assert D.quote_ident("a`b") == "`a``b`"
    end
  end

  # a MySQL-style string body reader: every quote must be escaped, so an unescaped one means the literal ended early
  defp unescape(body), do: unescape(body, "")
  defp unescape("", acc), do: {:ok, acc}
  defp unescape("\\0" <> r, acc), do: unescape(r, acc <> <<0>>)
  defp unescape("\\n" <> r, acc), do: unescape(r, acc <> "\n")
  defp unescape("\\r" <> r, acc), do: unescape(r, acc <> "\r")
  defp unescape("\\Z" <> r, acc), do: unescape(r, acc <> <<26>>)
  defp unescape(<<?\\, c, r::binary>>, acc), do: unescape(r, acc <> <<c>>)
  defp unescape("'" <> _, _acc), do: :unescaped_quote
  defp unescape(<<c, r::binary>>, acc), do: unescape(r, acc <> <<c>>)

  describe "encoder" do
    test "one JSON object per row, keyed by position, values in their Doris form" do
      env = :crypto.strong_rand_bytes(16)

      types = [
        "UUID",
        "DateTime64(3, 'UTC')",
        "LowCardinality(String)",
        "Enum8('click' = 1, 'rageclick' = 2)",
        "FixedString(16)",
        "Array(Float32)",
        "Map(LowCardinality(String), UInt16)",
        "Nullable(UInt8)",
        "IPv6",
        "Date",
        "Bool",
        "UInt8"
      ]

      row = [
        env,
        ~U[2026-01-02 03:04:05.006789Z],
        "q\"x",
        2,
        <<255, 0>> <> <<0::112>>,
        [1.5, 2.0],
        %{"a" => 1},
        nil,
        {0, 0, 0, 0, 0, 0, 0, 1},
        ~D[2026-01-02],
        true,
        true
      ]

      [line] = Encoder.encode([row], types)
      assert String.ends_with?(line, "}\n")
      json = Jason.decode!(line)

      assert json == %{
               "c0" => Ecto.UUID.cast!(env),
               "c1" => "2026-01-02 03:04:05.006",
               "c2" => "q\"x",
               "c3" => "rageclick",
               "c4" => "ff00" <> String.duplicate("0", 28),
               "c5" => [1.5, 2.0],
               "c6" => %{"a" => 1},
               "c7" => nil,
               "c8" => "::1",
               "c9" => "2026-01-02",
               "c10" => true,
               "c11" => 1
             }

      assert Encoder.row_env(line) == env
      assert Encoder.jsonpaths(2) == ~s(["$.c0","$.c1"])
    end

    test "a value the type cannot hold raises (the batcher counts it as encode_failed)" do
      assert_raise ArgumentError, fn -> Encoder.encode([[{:tuple}]], ["UInt8"]) end
    end

    test "a row shorter or longer than its types raises instead of loading NULLs" do
      assert_raise ArgumentError, ~r/1 values for 2 columns/, fn ->
        Encoder.encode([[1]], ["UInt8", "UInt8"])
      end

      assert_raise ArgumentError, fn -> Encoder.encode([[1, 2]], ["UInt8"]) end
    end
  end
end
