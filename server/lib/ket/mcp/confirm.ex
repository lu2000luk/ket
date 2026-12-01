defmodule Ket.MCP.Confirm do
  @moduledoc """
  Confirmations of MCP tool calls (07 §4.7). A call `Ket.Ops` gates (`confirmation_required` with
  `details.confirm`: the policy of the 07 §4.7 matrix) becomes a pending proposal (`Ket.Ops.Proposals`, with the
  Op's dry run when it has one), and the client gets:

  * **A, form elicitation** (2026-07-28 client declaring `elicitation.form`, policy `form`): `input_required` with
    a confirm form and a sealed `requestState` (`Ket.MCP.RequestState`). The retry's `inputResponses.confirm`
    accepted with `confirm: true` approves and runs the call once; decline, cancel or `confirm: false` rejects it
    (`rejected_by_user`).
  * **B, URL elicitation** (client declaring `elicitation.url`; policy `url` or `second_member`, or `form` for a
    client without form support): `input_required` with `<public URL>/approve/<prp_id>`, a dashboard page that
    needs a member session. On the retry an approved proposal runs; a pending one answers `approval_pending`
    (a tool error, not another `input_required`: no hot retry loop); rejected or expired ones are errors.
  * **C, no elicitation** (or compat mode): a tool error `confirmation_required` with `proposal_id`, `approve_url`,
    `summary` and `diff`. Calling the tool again with `confirmation_id` = the proposal id runs it once a member
    approved it.

  The approved call must carry the same arguments (digest) from the same member (or key) within 10 minutes; a
  model can never approve anything itself.
  """
  alias Ket.{Error, Tenancy}
  alias Ket.MCP.RequestState
  alias Ket.Ops.{Catalog, Proposals}

  @caps "io.modelcontextprotocol/clientCapabilities"
  @policies %{"form" => :form, "url" => :url, "second_member" => :second_member}

  @doc """
  Runs tool `op` with `args` for `ctx` (the token's actor), `params` the `tools/call` params (retry fields,
  `_meta`). `{:result, {:ok, out} | {:error, %Ket.Error{}}}` (a tool result), `{:input_required, result}` or
  `{:rpc_error, code, message}`.
  """
  @spec call(map(), map(), map(), map()) ::
          {:result, {:ok, term()} | {:error, Error.t()}}
          | {:input_required, map()}
          | {:rpc_error, integer(), String.t()}
  def call(op, args, params, ctx) do
    {confirmation_id, args} = Map.pop(args, "confirmation_id")

    cond do
      Map.has_key?(params, "requestState") -> resume(op, args, params, ctx)
      confirmation_id != nil -> confirmed(op, args, confirmation_id, ctx)
      true -> first(op, args, params, ctx)
    end
  end

  defp first(op, args, params, ctx) do
    case run(op, args, ctx, []) do
      {:error, %Error{code: :confirmation_required, details: %{confirm: c}}} ->
        propose(op, args, c, params, ctx)

      other ->
        {:result, other}
    end
  end

  defp run(op, args, ctx, extra) do
    args = Catalog.defaults(op, ctx.actor, args)
    Ket.Ops.run(op.name, ctx.actor, args, [ip: ctx[:ip], user_agent: ctx[:user_agent]] ++ extra)
  end

  # -- a new proposal -------------------------------------------------------------------------------------------

  defp propose(op, args, c, params, ctx) do
    {:ok, gated} = Ket.Ops.fetch(c.op)
    target = %{org_id: c.org_id, project_id: c.project_id, env_id: c.env_id}
    dry = dry_run(op, gated, args, ctx)

    attrs = %{
      tool: op.name,
      op: gated,
      args: args,
      target: target,
      policy: Map.fetch!(@policies, c.policy),
      dry_run: dry
    }

    case Proposals.create(ctx.actor, attrs) do
      {:ok, p} -> present(p, op, args, summary(gated, c, args, dry), params, ctx)
      {:error, e} -> {:result, {:error, e}}
    end
  end

  # the change as it would happen, when the gated Op can say (ops.call passes dry_run through)
  defp dry_run(op, gated, args, ctx) do
    if gated.dry_run do
      case run(op, Map.put(args, "dry_run", true), ctx, []) do
        {:ok, out} -> %{"output" => Catalog.json(out)}
        {:error, _} -> %{}
      end
    else
      %{}
    end
  end

  defp present(p, op, args, {summary, cut?}, params, ctx) do
    {form?, url?} = elicitation(params, ctx)
    url = Proposals.approve_url(base(ctx), p)

    cond do
      # a prompt that cannot show the whole call is never answered in the client: the member reads it in Ket
      p.policy == :form and form? and not cut? ->
        {:input_required, input_required("confirm", form(summary), seal(p, op, args, ctx))}

      url? ->
        {:input_required,
         input_required("approve", url_request(url, summary), seal(p, op, args, ctx))}

      true ->
        {:result,
         {:error,
          Error.new(:confirmation_required, "#{p.op} needs a human approval: #{url}", %{
            proposal_id: p.id,
            approve_url: url,
            policy: to_string(p.policy),
            summary: summary,
            diff: %{input: p.input, dry_run: p.dry_run},
            expires_at: p.expires_at,
            hint: "call #{tool_name(op)} again with confirmation_id once a member approved it"
          })}}
    end
  end

  # 2026-07-28: the client declares elicitation per request; `elicitation: {}` means form only
  defp elicitation(params, %{era: :modern}) do
    case dig(params, ["_meta", @caps, "elicitation"]) do
      %{} = e when map_size(e) == 0 -> {true, false}
      %{} = e -> {Map.has_key?(e, "form"), Map.has_key?(e, "url")}
      _ -> {false, false}
    end
  end

  defp elicitation(_params, _ctx), do: {false, false}

  # get_in that answers nil instead of raising on a non-map in the caller's JSON
  defp dig(value, []), do: value
  defp dig(%{} = map, [k | rest]), do: dig(Map.get(map, k), rest)
  defp dig(_value, _keys), do: nil

  defp input_required(key, request, state),
    do: %{
      "resultType" => "input_required",
      "inputRequests" => %{key => %{"method" => "elicitation/create", "params" => request}},
      "requestState" => state
    }

  defp form(summary),
    do: %{
      "mode" => "form",
      "message" => summary,
      "requestedSchema" => %{
        "type" => "object",
        "properties" => %{
          "confirm" => %{"type" => "boolean", "title" => "Apply this change", "default" => false},
          "note" => %{"type" => "string", "title" => "Audit note (optional)", "maxLength" => 500}
        },
        "required" => ["confirm"]
      }
    }

  defp url_request(url, summary),
    do: %{"mode" => "url", "url" => url, "message" => "Approve in Ket: " <> summary}

  defp seal(p, op, args, ctx) do
    RequestState.seal(
      %{
        "sub" => sub(ctx.actor),
        "m" => "tools/call",
        "n" => op.name,
        "d" => Base.url_encode64(Proposals.digest(args), padding: false),
        "p" => p.id
      },
      ctx.actor.key_id
    )
  end

  defp sub(actor), do: Proposals.member_of(actor) || actor.key_id

  # -- retries --------------------------------------------------------------------------------------------------

  defp resume(op, args, params, ctx) do
    digest = Base.url_encode64(Proposals.digest(args), padding: false)

    with {:ok, claims} <- RequestState.open(params["requestState"], ctx.actor.key_id),
         true <-
           claims["sub"] == sub(ctx.actor) and claims["n"] == op.name and claims["d"] == digest,
         {:ok, p} <- Proposals.fetch(claims["p"]) do
      case dig(params, ["inputResponses", "confirm"]) do
        %{} = answer when p.policy == :form -> form_answer(p, op, args, answer, ctx)
        _ -> url_answer(p, op, args, ctx)
      end
    else
      _ -> {:rpc_error, -32_602, "invalid requestState"}
    end
  end

  defp form_answer(
         p,
         op,
         args,
         %{"action" => "accept", "content" => %{"confirm" => true} = c},
         ctx
       ) do
    note = if is_binary(c["note"]), do: c["note"]

    case Proposals.approve_form(p, Proposals.member_of(ctx.actor), note) do
      {:ok, p} -> execute(p, op, args, ctx)
      {:error, e} -> {:result, {:error, e}}
    end
  end

  defp form_answer(p, _op, _args, _answer, ctx) do
    Proposals.reject_form(p, Proposals.member_of(ctx.actor))
    {:result, {:error, rejected(p)}}
  end

  defp url_answer(p, op, args, ctx) do
    case Proposals.status(p) do
      :approved -> execute(p, op, args, ctx)
      :pending -> {:result, {:error, pending(p, ctx)}}
      :rejected -> {:result, {:error, rejected(p)}}
      s -> {:result, {:error, Error.new(:gone, "the proposal is #{s}: ask for the change again")}}
    end
  end

  defp confirmed(op, args, id, ctx) do
    case Proposals.fetch(id) do
      {:ok, %{tool: tool} = p} when tool == op.name -> url_answer(p, op, args, ctx)
      _ -> {:result, {:error, Error.new(:not_found, "no proposal #{inspect(id)} for this tool")}}
    end
  end

  defp execute(p, op, args, ctx) do
    case Proposals.claim(p, ctx.actor, Proposals.digest(args)) do
      {:ok, p} ->
        result = run(op, args, ctx, proposal: %{id: p.id, op: p.op})
        Proposals.finish(p, result)
        {:result, result}

      {:error, e} ->
        {:result, {:error, e}}
    end
  end

  defp pending(p, ctx),
    do:
      Error.new(:approval_pending, "waiting for a member to approve #{p.id}", %{
        proposal_id: p.id,
        approve_url: Proposals.approve_url(base(ctx), p),
        policy: to_string(p.policy)
      })

  defp rejected(p),
    do: Error.new(:rejected_by_user, "the change was not approved", %{proposal_id: p.id})

  # -- text -----------------------------------------------------------------------------------------------------

  @summary_max 4000
  @value_max 1000

  # `{text, cut?}`: every argument on its own line; `cut?` when a value or a line did not fit
  defp summary(gated, c, args, dry) do
    fields =
      args
      |> Map.drop(["dry_run"])
      |> Enum.sort()
      |> Enum.map(fn {k, v} -> clip("- #{flat(to_string(k))}: ", v) end)

    impact = if dry["output"], do: [clip("Dry run: ", dry["output"])], else: []
    {shown, hidden} = fit(fields ++ impact)
    cut? = hidden > 0 or Enum.any?(shown, &elem(&1, 1))

    more =
      if cut?,
        do: ["(#{hidden} more lines not shown, long values cut: read the full call in Ket)"],
        else: []

    head = ["Ket: #{verb(gated.risk)} in #{where(c)}?", "#{tool_name(gated)} (#{gated.risk})"]
    {Enum.join(head ++ Enum.map(shown, &elem(&1, 0)) ++ more, "\n"), cut?}
  end

  defp clip(prefix, v) do
    text = flat(if is_binary(v), do: v, else: Jason.encode!(Catalog.json(v)))

    if String.length(text) > @value_max,
      do: {prefix <> String.slice(text, 0, @value_max) <> "...", true},
      else: {prefix <> text, false}
  end

  # control characters (newlines) would let a value fake extra lines of the prompt
  defp flat(text), do: String.replace(text, ~r/[\p{Cc}\x{2028}\x{2029}]+/u, " ")

  defp fit(lines) do
    {shown, _size, hidden} =
      Enum.reduce(lines, {[], 0, 0}, fn {text, _} = line, {shown, size, hidden} ->
        n = String.length(text) + 1

        if hidden == 0 and size + n <= @summary_max,
          do: {[line | shown], size + n, 0},
          else: {shown, size, hidden + 1}
      end)

    {Enum.reverse(shown), hidden}
  end

  defp verb(:write), do: "apply this change"
  defp verb(:destructive), do: "delete"
  defp verb(:egress), do: "send data out"
  defp verb(:irreversible), do: "make this irreversible change"
  defp verb(_risk), do: "run this"

  defp where(%{env_id: id}) when is_binary(id) do
    case Tenancy.get_environment(id) do
      %{} = e ->
        if Tenancy.env_behaviour?(e, "production_warnings"),
          do: "PRODUCTION (#{e.slug})",
          else: "#{e.name} (#{e.kind})"

      nil ->
        id
    end
  end

  defp where(%{project_id: id}) when is_binary(id), do: "project #{id}"
  defp where(_c), do: "the org"

  defp tool_name(op), do: String.replace(op.name, ".", "_")

  defp base(ctx), do: ctx[:base] || Proposals.public_base()
end
