defmodule Ket.Peering.UnitsTest do
  # The parts of Ket-to-Ket without a database (21 §8, #411): seal and code, scope, filters, rows, trimming.
  use ExUnit.Case, async: true

  alias Ket.Ops.{PeerGate, PeerSchemas}
  alias Ket.Peering.{Filters, Peers, PeerSchema, Rows, Scope, Seal, Share}

  describe "seal" do
    test "opens only with the requester's key, in the same context, unchanged" do
      {public, _} = keys = Seal.keypair()
      {:ok, sealed} = Seal.seal("ket_shr_secret", public, "kpr_1|a")
      refute inspect(sealed) =~ "ket_shr_secret"
      # as it arrives: decoded JSON
      sealed = sealed |> Jason.encode!() |> Jason.decode!()

      assert Seal.open(sealed, keys, "kpr_1|a") == {:ok, "ket_shr_secret"}
      assert Seal.open(sealed, Seal.keypair(), "kpr_1|a") == {:error, :invalid}
      assert Seal.open(sealed, keys, "kpr_2|a") == {:error, :invalid}
      {:ok, <<b, rest::binary>>} = Base.decode64(sealed["ct"])
      flipped = Base.encode64(<<Bitwise.bxor(b, 1)>> <> rest)
      assert Seal.open(%{sealed | "ct" => flipped}, keys, "kpr_1|a") == {:error, :invalid}
      assert Seal.open(%{"v" => 2}, keys, "kpr_1|a") == {:error, :invalid}
    end

    test "refuses a public key that gives no secret" do
      # RFC 7748 §6.1: a low-order point makes the shared secret zero for every private key
      assert {:error, _} = Seal.seal("k", <<0::256>>, "c")
      assert {:error, _} = Seal.seal("k", <<1::little-256>>, "c")
    end

    test "both sides derive the same code; it changes with every input" do
      code = Seal.code("kpr_1", <<1::256>>, "inst", "nonce")
      assert code =~ ~r/\AKET-[0-9A-HJKMNP-TV-Z]{4}-[0-9A-HJKMNP-TV-Z]{4}\z/
      assert code == Seal.code("kpr_1", <<1::256>>, "inst", "nonce")

      for other <- [
            Seal.code("kpr_2", <<1::256>>, "inst", "nonce"),
            Seal.code("kpr_1", <<2::256>>, "inst", "nonce"),
            Seal.code("kpr_1", <<1::256>>, "instn", "once")
          ],
          do: assert(other != code)
    end

    test "a typed code is read as shown" do
      for typed <- ["KET-7F3K-9QXT", "ket 7f3k 9qxt", "7f3k9qxt", " 7F3K-9QXT "],
          do: assert(Seal.normalize_code(typed) == "KET-7F3K-9QXT")

      assert Seal.normalize_code("ket-o1il-0000") == "KET-0111-0000"
      assert Seal.normalize_code("KET12345") == "KET-KET1-2345"
    end
  end

  describe "scope" do
    @org %{
      projects: ["prj_a", "prj_b"],
      envs: nil,
      data_kinds: ["events", "flags"],
      mode: "read",
      ops: nil,
      push: ["alerts"],
      duration_s: 3600
    }

    test "cast names every bad field and fills the defaults" do
      assert {:ok, %{"projects" => "*", "envs" => "*", "mode" => "read", "ops" => nil}} =
               Scope.cast(%{"data_kinds" => ["events"]})

      assert {:error, errors} =
               Scope.cast(%{
                 "data_kinds" => ["secrets"],
                 "mode" => "admin",
                 "projects" => [],
                 "extra" => 1
               })

      for word <- ["unknown fields", "projects", "data_kinds", "mode"],
          do: assert(Enum.any?(errors, &String.starts_with?(&1, word)), word)

      assert {:error, ["ask for at least one" <> _]} = Scope.cast(%{})
      assert {:error, _} = Scope.cast("x")
    end

    test "an approval narrows and never widens" do
      now = ~U[2026-12-01 10:00:00Z]

      assert {:ok, share} = Scope.narrow(@org, %{projects: ["prj_a"], data_kinds: ["flags"]}, now)
      assert %{projects: ["prj_a"], envs: nil, data_kinds: ["flags"], mode: "read"} = share
      assert share.expires_at == ~U[2026-12-01 11:00:00Z]

      for {change, field} <- [
            {%{projects: nil}, :projects},
            {%{projects: ["prj_c"]}, :projects},
            {%{data_kinds: ["users"]}, :data_kinds},
            {%{mode: "read_write"}, :mode},
            {%{push: %{"events" => %{"env_id" => "env_x"}}}, :push},
            {%{expires_at: ~U[2026-12-01 12:00:00Z]}, :expires_at}
          ] do
        assert {:error, e} = Scope.narrow(@org, change, now)
        assert %{reason: "wider_than_requested", fields: [^field]} = e.details
      end
    end
  end

  describe "row filters" do
    test "compile against the kind's own row" do
      assert {:ok, _} =
               Filters.compile("events", ~s(event.name in ["a", "b"] && props.region == "eu"))

      assert {:ok, _} = Filters.compile("logs", ~s(row.service_name == "api"))
      assert {:error, _} = Filters.compile("logs", ~s(props.region == "eu"))
      assert {:error, _} = Filters.compile("events", "event.name ==")
      # nothing stored per row
      assert {:error, _} = Filters.compile("flags", "true")
    end

    test "a filter on events also holds for what is computed from them" do
      assert "events" in Filters.closure(["insights"])
      assert Filters.closure(["flags"]) == ["flags"]
    end
  end

  describe "rows" do
    test "unknown columns go, missing ones get their default, a newer major is refused" do
      row = Rows.wrap("logs", %{"service_name" => "api", "env_id" => "env_x", "future" => 1})
      assert {:ok, back} = Rows.normalize("logs", row)
      assert back["service_name"] == "api"
      refute is_map_key(back, "future") or is_map_key(back, "env_id")
      assert is_map_key(back, "severity_text")

      assert {:error, :unsupported} = Rows.normalize("logs", %{row | "schema_version" => "2.0"})
      assert {:ok, _} = Rows.normalize("logs", %{row | "schema_version" => "1.9"})

      assert Rows.unsupported(%{"logs" => "2.0", "events" => "1.4", "newkind" => "9.0"}) == [
               "logs"
             ]
    end
  end

  describe "Op schemas" do
    test "a hash ignores texts and moves with the shape" do
      {:ok, op} = Ket.Ops.fetch("flags.get")
      spec = PeerSchemas.spec(op)
      assert spec.schema_hash =~ ~r/\A[0-9a-f]{32}\z/
      assert spec.schema_hash == PeerSchemas.hash(op)
      {:ok, other} = Ket.Ops.fetch("flags.list")
      assert PeerSchemas.hash(other) != spec.schema_hash
      assert PeerSchemas.list_hash([op, other]) == PeerSchemas.list_hash([other, op])
      assert PeerSchemas.list_hash([op]) != PeerSchemas.list_hash([op, other])
    end

    test "a call leaves out what the remote does not know" do
      schema = %{
        "properties" => %{
          "key" => %{},
          "rules" => %{
            "items" => %{"properties" => %{"id" => %{}}, "additionalProperties" => false}
          },
          "free" => %{"properties" => %{"a" => %{}}}
        },
        "additionalProperties" => false
      }

      cached = %PeerSchema{schema_hash: "h", spec: %{"input_schema" => schema}}

      input = %{
        "key" => "k",
        "new_option" => true,
        "rules" => [%{"id" => 1, "added" => 2}],
        "free" => %{"a" => 1, "b" => 2}
      }

      assert Peers.op_call(cached, input) ==
               {%{"key" => "k", "rules" => [%{"id" => 1}], "free" => %{"a" => 1, "b" => 2}}, "h"}
    end
  end

  describe "the gate over the whole registry" do
    test "nothing org-level, secret or administrative is shareable, whatever the share says" do
      share = %{
        name: "all",
        mode: :read_write,
        allow_destructive: true,
        data_kinds: Share.kinds(),
        sql: true,
        ops: ["*"],
        row_filters: %{}
      }

      ops = PeerGate.ops(share)
      assert length(ops) > 100

      for op <- ops do
        [resource | _] = String.split(op.permission, ":")
        refute resource in ~w(members instance audit shares keys secrets compliance dsr), op.name
        refute op.name =~ ~r/approve|reject|proposals_/, op.name
        refute op.sensitive or op.secret_output, op.name
        refute String.ends_with?(op.permission, ":admin"), op.name
      end
    end

    test "a read share gets read Ops of its kinds only" do
      share = %{name: "r", mode: :read, data_kinds: ["flags"], ops: nil}
      ops = PeerGate.ops(share)
      assert "flags.list" in Enum.map(ops, & &1.name)
      assert Enum.all?(ops, &(&1.risk == :read and PeerGate.kinds(&1) == ["flags"]))

      assert PeerGate.idle_patterns(%{share | ops: ["flags.get", "flags.create", "nope.*"]}) ==
               ["flags.create", "nope.*"]
    end
  end
end
