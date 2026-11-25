defmodule Ket.MCPConfirmTest do
  # 07 §4.7: confirmations of MCP tool calls (proposals, MRTR form and URL elicitation, confirmation_id) and who may
  # decide a proposal. Shares the key cache: not async.
  use Ket.RepoCase, async: false
  use ExUnitProperties

  alias Ket.{Actor, Keys, MCP, Tenancy}
  alias Ket.MCP.RequestState
  alias Ket.Ops.Proposals
  alias Ket.Ops.Proposals.Proposal

  @base "http://ket.test"

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, dev} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "Dev",
        kind: :development
      })

    {:ok, prot} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "Prod",
        kind: :production,
        settings: %{"require_approval" => ["flags:write"]}
      })

    owner = Repo.insert!(%Tenancy.Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Tenancy.Membership{org_id: org.id, member_id: owner.id, role: "owner"})
    other = Repo.insert!(%Tenancy.Member{email: "a#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Tenancy.Membership{org_id: org.id, member_id: other.id, role: "admin"})

    %{
      org: org,
      dev: dev,
      prot: prot,
      owner: owner,
      other: other,
      actor: pat(org, owner, "mcp"),
      rest: pat(org, owner, "rest")
    }
  end

  defp pat(org, mem, surface) do
    {:ok, token, _} =
      Keys.issue(%{
        kind: :pat,
        org_id: org.id,
        member_id: mem.id,
        name: "p",
        expires_at: DateTime.add(DateTime.utc_now(), 3600)
      })

    {:ok, actor} = Keys.authenticate(token, surface, nil)
    actor
  end

  defp session(mem), do: %Actor{kind: :member, id: mem.id}

  defp call(c, name, args, params \\ %{}, caps \\ %{}) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities" => caps
    }

    msg = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => Map.merge(%{"name" => name, "arguments" => args, "_meta" => meta}, params)
    }

    ctx = %{actor: c.actor, era: :modern, version: "2026-07-28", toolsets: :all, base: @base}

    case MCP.handle(msg, ctx) do
      {:reply, %{"result" => r}} -> r
      {:reply, %{"error" => e}} -> {:rpc_error, e}
    end
  end

  defp rename(env, name), do: %{"env_id" => env.id, "name" => name}

  defp approve(mem, c, id),
    do: Ket.Ops.run("proposals.approve", session(mem), %{"org_id" => c.org.id, "id" => id})

  defp env_name(env), do: Tenancy.get_environment(env.id).name

  test "path C: confirmation_required with a proposal; a member approves; confirmation_id runs it once",
       c do
    r = call(c, "environments_update", rename(c.dev, "Dev 2"))
    assert r["isError"]
    sc = r["structuredContent"]
    assert sc["code"] == "confirmation_required" and sc["policy"] == "form"
    "prp_" <> _ = id = sc["proposal_id"]
    assert sc["approve_url"] == "#{@base}/approve/#{id}?org=#{c.org.id}"
    assert sc["summary"] =~ "Dev (development)" and sc["summary"] =~ "- name: Dev 2"
    assert sc["diff"]["input"] == rename(c.dev, "Dev 2")

    pending =
      call(c, "environments_update", Map.put(rename(c.dev, "Dev 2"), "confirmation_id", id))

    assert pending["structuredContent"]["code"] == "approval_pending"

    # never a model, never a key: only a member in a dashboard session decides
    assert {:error, %{code: :forbidden}} =
             Ket.Ops.run("proposals.approve", c.actor, %{"org_id" => c.org.id, "id" => id})

    assert {:error, %{code: :forbidden}} =
             Ket.Ops.run("proposals.approve", c.rest, %{"org_id" => c.org.id, "id" => id})

    # url/form policies: only the member the call was made for
    assert {:error, %{code: :forbidden}} = approve(c.other, c, id)
    assert {:ok, %{status: "approved", decided_via: "dashboard"}} = approve(c.owner, c, id)
    assert env_name(c.dev) == "Dev"

    other_args =
      call(c, "environments_update", Map.put(rename(c.dev, "Evil"), "confirmation_id", id))

    assert other_args["structuredContent"]["code"] == "invalid_input"

    ok = call(c, "environments_update", Map.put(rename(c.dev, "Dev 2"), "confirmation_id", id))
    refute ok["isError"]
    assert env_name(c.dev) == "Dev 2"
    assert %{status: :applied, result: %{"output" => _}} = Repo.get(Proposal, id)

    again = call(c, "environments_update", Map.put(rename(c.dev, "Dev 2"), "confirmation_id", id))
    assert again["isError"] and again["structuredContent"]["code"] == "gone"
  end

  test "path A: a form elicitation; accepting runs the call, declining rejects it", c do
    caps = %{"elicitation" => %{"form" => %{}}}
    r = call(c, "environments_update", rename(c.dev, "Dev A"), %{}, caps)
    assert r["resultType"] == "input_required"
    assert %{"method" => "elicitation/create", "params" => p} = r["inputRequests"]["confirm"]
    assert p["mode"] == "form" and p["message"] =~ "Ket: apply this change"
    assert p["requestedSchema"]["required"] == ["confirm"]
    state = r["requestState"]

    accept = %{
      "confirm" => %{
        "action" => "accept",
        "content" => %{"confirm" => true, "note" => "looks right"}
      }
    }

    # the state binds the arguments, the tool and the token
    assert {:rpc_error, %{"code" => -32_602}} =
             call(
               c,
               "environments_update",
               rename(c.dev, "Other"),
               %{"inputResponses" => accept, "requestState" => state},
               caps
             )

    flipped =
      state |> Base.url_decode64!(padding: false) |> flip(20) |> Base.url_encode64(padding: false)

    assert {:rpc_error, %{"code" => -32_602}} =
             call(
               c,
               "environments_update",
               rename(c.dev, "Dev A"),
               %{"inputResponses" => accept, "requestState" => flipped},
               caps
             )

    done =
      call(
        c,
        "environments_update",
        rename(c.dev, "Dev A"),
        %{"inputResponses" => accept, "requestState" => state},
        caps
      )

    refute done["isError"]
    assert env_name(c.dev) == "Dev A"

    assert [%{status: :applied, decided_via: "mcp_form", decision_note: "looks right"}] =
             Repo.all(Proposal)

    r = call(c, "environments_update", rename(c.dev, "Dev B"), %{}, caps)
    decline = %{"confirm" => %{"action" => "decline"}}

    no =
      call(
        c,
        "environments_update",
        rename(c.dev, "Dev B"),
        %{"inputResponses" => decline, "requestState" => r["requestState"]},
        caps
      )

    assert no["isError"] and no["structuredContent"]["code"] == "rejected_by_user"
    assert env_name(c.dev) == "Dev A"
  end

  test "the form prompt keeps each value on one line; malformed _meta or inputResponses are no crash",
       c do
    caps = %{"elicitation" => %{"form" => %{}}}
    r = call(c, "environments_update", rename(c.dev, "Dev
Dry run: no changes"), %{}, caps)
    msg = r["inputRequests"]["confirm"]["params"]["message"]
    assert msg =~ "- name: Dev Dry run: no changes"
    refute msg =~ "
Dry run"

    assert %{"structuredContent" => %{"code" => "confirmation_required"}} =
             call(c, "environments_update", rename(c.dev, "Dev M"), %{"_meta" => "x"})

    assert %{"structuredContent" => %{"code" => "approval_pending"}} =
             call(
               c,
               "environments_update",
               rename(c.dev, "Dev
Dry run: no changes"),
               %{"inputResponses" => [], "requestState" => r["requestState"]},
               caps
             )
  end

  test "path B: strict mode asks for a URL approval; pending until a member approves", c do
    {:ok, _} = Tenancy.update_org(c.org, %{settings: %{"mcp" => %{"confirmation" => "strict"}}})
    caps = %{"elicitation" => %{"form" => %{}, "url" => %{}}}
    r = call(c, "environments_update", rename(c.dev, "Dev U"), %{}, caps)
    assert r["resultType"] == "input_required"
    assert %{"params" => %{"mode" => "url", "url" => url}} = r["inputRequests"]["approve"]
    [_, id] = Regex.run(~r{/approve/(prp_[a-z0-9]+)\?}, url)

    retry = %{
      "inputResponses" => %{"approve" => %{"action" => "accept"}},
      "requestState" => r["requestState"]
    }

    # a form answer does not approve a URL proposal
    form = %{
      "inputResponses" => %{
        "confirm" => %{"action" => "accept", "content" => %{"confirm" => true}}
      },
      "requestState" => r["requestState"]
    }

    assert call(c, "environments_update", rename(c.dev, "Dev U"), form, caps)["structuredContent"][
             "code"
           ] == "approval_pending"

    assert call(c, "environments_update", rename(c.dev, "Dev U"), retry, caps)[
             "structuredContent"
           ]["code"] ==
             "approval_pending"

    assert {:ok, _} = approve(c.owner, c, id)
    refute call(c, "environments_update", rename(c.dev, "Dev U"), retry, caps)["isError"]
    assert env_name(c.dev) == "Dev U"
  end

  test "protected production: a second member approves", c do
    r = call(c, "environments_update", rename(c.prot, "Production"))
    sc = r["structuredContent"]
    assert sc["code"] == "confirmation_required" and sc["policy"] == "second_member"
    assert sc["summary"] =~ "PRODUCTION (prod)"
    id = sc["proposal_id"]

    assert {:error, %{code: :forbidden, message: msg}} = approve(c.owner, c, id)
    assert msg =~ "second member"
    assert {:ok, _} = approve(c.other, c, id)

    refute call(
             c,
             "environments_update",
             Map.put(rename(c.prot, "Production"), "confirmation_id", id)
           )["isError"]

    assert env_name(c.prot) == "Production"
  end

  test "ops_call: the wrapped call is the one confirmed", c do
    args = %{"name" => "environments_update", "input" => rename(c.dev, "Dev O")}
    sc = call(c, "ops_call", args)["structuredContent"]
    assert sc["code"] == "confirmation_required"
    assert %{tool: "ops.call", op: "environments.update"} = Repo.get(Proposal, sc["proposal_id"])

    assert {:ok, _} = approve(c.owner, c, sc["proposal_id"])
    done = call(c, "ops_call", Map.put(args, "confirmation_id", sc["proposal_id"]))
    refute done["isError"]
    assert done["structuredContent"]["op"] == "environments.update"
    assert env_name(c.dev) == "Dev O"
  end

  test "rejecting, listing, a model sees only its own proposals", c do
    id =
      call(c, "environments_update", rename(c.dev, "Dev R"))["structuredContent"]["proposal_id"]

    assert {:ok, %{proposals: [%{id: ^id, status: "pending"}]}} =
             Ket.Ops.run("proposals.list", c.actor, %{"org_id" => c.org.id})

    other = pat(c.org, c.other, "mcp")
    assert {:ok, %{proposals: []}} = Ket.Ops.run("proposals.list", other, %{"org_id" => c.org.id})

    assert {:error, %{code: :not_found}} =
             Ket.Ops.run("proposals.get", other, %{"org_id" => c.org.id, "id" => id})

    assert {:ok, %{op: "environments.update"}} =
             Ket.Ops.run("proposals.get", c.actor, %{"org_id" => c.org.id, "id" => id})

    # the member it was made for may withdraw it
    assert {:ok, %{status: "rejected"}} =
             Ket.Ops.run("proposals.reject", session(c.owner), %{
               "org_id" => c.org.id,
               "id" => id,
               "note" => "no"
             })

    r = call(c, "environments_update", Map.put(rename(c.dev, "Dev R"), "confirmation_id", id))
    assert r["structuredContent"]["code"] == "rejected_by_user"

    tools =
      MCP.handle(%{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list", "params" => %{}}, %{
        actor: c.actor,
        era: :legacy,
        toolsets: :all
      })

    {:reply, %{"result" => %{"tools" => list}}} = tools
    update = Enum.find(list, &(&1["name"] == "environments_update"))
    assert Map.has_key?(update["inputSchema"]["properties"], "confirmation_id")
    read = Enum.find(list, &(&1["name"] == "projects_list"))
    refute Map.has_key?(read["inputSchema"]["properties"], "confirmation_id")
  end

  test "an expired proposal cannot be approved or run", c do
    id =
      call(c, "environments_update", rename(c.dev, "Dev X"))["structuredContent"]["proposal_id"]

    past = DateTime.add(DateTime.utc_now(), -1)
    Repo.update_all(from(p in Proposal, where: p.id == ^id), set: [expires_at: past])

    assert {:ok, %{status: "expired"}} =
             Ket.Ops.run("proposals.get", c.actor, %{"org_id" => c.org.id, "id" => id})

    assert {:error, %{code: :gone}} = approve(c.owner, c, id)

    assert call(c, "environments_update", Map.put(rename(c.dev, "Dev X"), "confirmation_id", id))[
             "isError"
           ]

    assert Proposals.status(Repo.get(Proposal, id)) == :expired
  end

  describe "requestState (07 §4.7 tamper fuzzing)" do
    @claims %{
      "sub" => "mem_1",
      "m" => "tools/call",
      "n" => "flags.update",
      "d" => "abc",
      "p" => "prp_1"
    }

    test "round trip, key binding, expiry" do
      s = RequestState.seal(@claims, "key_a")

      assert {:ok, %{"sub" => "mem_1", "kid" => "key_a", "exp" => _}} =
               RequestState.open(s, "key_a")

      assert RequestState.open(s, "key_b") == :error
      assert RequestState.open(s, nil) == :error
      assert RequestState.open(s, "key_a", System.system_time(:second) + 601) == :error
      assert RequestState.open(nil, "key_a") == :error
      assert RequestState.open("!!!", "key_a") == :error
    end

    property "any flipped bit breaks it" do
      s = RequestState.seal(@claims, "key_a")
      raw = Base.url_decode64!(s, padding: false)

      check all(bit <- StreamData.integer(0..(bit_size(raw) - 1)), max_runs: 200) do
        bad = raw |> flip_bit(bit) |> Base.url_encode64(padding: false)
        assert RequestState.open(bad, "key_a") == :error
      end
    end

    property "truncated or extended tokens fail" do
      s = RequestState.seal(@claims, "key_a")
      raw = Base.url_decode64!(s, padding: false)

      check all(
              n <- StreamData.integer(0..(byte_size(raw) - 1)),
              extra <- StreamData.binary(min_length: 1, max_length: 8)
            ) do
        assert RequestState.open(
                 Base.url_encode64(binary_part(raw, 0, n), padding: false),
                 "key_a"
               ) == :error

        assert RequestState.open(Base.url_encode64(raw <> extra, padding: false), "key_a") ==
                 :error
      end
    end
  end

  defp flip(raw, byte) do
    <<a::binary-size(^byte), b, rest::binary>> = raw
    <<a::binary, Bitwise.bxor(b, 1), rest::binary>>
  end

  defp flip_bit(raw, bit) do
    <<a::bitstring-size(^bit), b::1, rest::bitstring>> = raw
    <<a::bitstring, 1 - b::1, rest::bitstring>>
  end
end
