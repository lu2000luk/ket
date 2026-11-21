defmodule Ket.Ops do
  @moduledoc """
  Operation registry: the single source for REST, OpenAPI, MCP and agent tools (01 §9.3, R-3). Ops are declared with
  `use Ket.Op` and listed in `@ops`; `all/0` and `fetch/1` introspect the registry, `run/4` calls an Op:

  1. cast `params` to the Op's `input` schema (`invalid_input` with `details.errors [{path, message}]`)
  2. resolve the target from the scope's id field (`org_id`, `project_id`, `env_id`; `not_found` if not live)
  3. `Ket.Authz.can?/3` (`forbidden`, nothing audited)
  4. confirmation gate for `:agent`/`:mcp` actors (`confirmation_required`; approvals arrive with MCP/agent)
  5. the Op's `run/3`, then one `audit_entries` row with `sensitive_inputs` redacted

  Write Ops run 2-5 in one `Ket.Repo.transact_write/2` transaction (IMMEDIATE on SQLite): the change and its audit
  row commit or roll back together. Read Ops (`risk: :read`) run without a transaction and are not audited.
  Every error is a `%Ket.Error{}` (01 §9.2).
  """
  use Boundary,
    deps: [Ket.Actor, Ket.Audit, Ket.Authz, Ket.Error, Ket.Op, Ket.Repo, Ket.Tenancy],
    exports: []

  alias Ket.{Actor, Error, Op, Repo, Tenancy}

  @ops [Ket.Ops.Environments.Create]

  @by_name Enum.reduce(@ops, %{}, fn mod, acc ->
             op = mod.__op__()
             if Map.has_key?(acc, op.name), do: raise("duplicate op #{op.name}")
             Map.put(acc, op.name, op)
           end)

  # deterministic order (07 §2.3)
  @all @by_name |> Map.values() |> Enum.sort_by(&{&1.toolset, &1.name})

  @doc "Every registered Op, sorted by toolset then name."
  @spec all() :: [Op.t()]
  def all, do: @all

  @spec fetch(String.t()) :: {:ok, Op.t()} | :error
  def fetch(name), do: Map.fetch(@by_name, name)

  @doc """
  Calls the Op named `name` (or the `Ket.Op` module, for Ops not in the registry, e.g. in tests) as `actor`.
  Opts: `:ip`, `:user_agent` (audit), the rest is passed to the Op's `run/3`.
  """
  @spec run(String.t() | module(), Actor.t(), map(), keyword()) ::
          {:ok, term()} | {:error, Error.t()}
  def run(name, actor, params, opts \\ [])

  def run(name, %Actor{} = actor, params, opts) when is_binary(name) do
    case fetch(name) do
      {:ok, op} -> execute(op, actor, params, opts)
      :error -> {:error, Error.new(:not_found, "unknown op #{inspect(name)}")}
    end
  end

  def run(module, %Actor{} = actor, params, opts) when is_atom(module),
    do: execute(module.__op__(), actor, params, opts)

  defp execute(op, actor, params, opts) do
    :telemetry.span([:ket, :op], %{op: op.name, actor_kind: actor.kind}, fn ->
      result = with {:ok, input} <- cast(op, params), do: dispatch(op, actor, input, opts)
      {result, %{op: op.name, actor_kind: actor.kind, ok: match?({:ok, _}, result)}}
    end)
  end

  defp dispatch(%{risk: :read} = op, actor, input, opts), do: call(op, actor, input, opts)

  defp dispatch(op, actor, input, opts),
    do: Repo.transact_write(fn -> call(op, actor, input, opts) end)

  defp cast(op, params) do
    case OpenApiSpex.cast_value(params, op.input.schema()) do
      {:ok, input} ->
        {:ok, input}

      {:error, errors} ->
        errors =
          for e <- errors,
              do: %{
                path: OpenApiSpex.Cast.Error.path_to_string(e),
                message: OpenApiSpex.Cast.Error.message(e)
              }

        {:error, Error.new(:invalid_input, "invalid input for #{op.name}", %{errors: errors})}
    end
  end

  defp call(op, actor, input, opts) do
    with {:ok, target} <- resolve(op.scope, input),
         :ok <- authorize(actor, op, target),
         :ok <- confirm(actor, op, target),
         {:ok, result, changes} <- run_op(op, actor, input, opts),
         :ok <- audit(op, actor, target, result, changes, opts) do
      {:ok, result}
    end
  end

  defp resolve(:org, %{org_id: id}),
    do: found(Tenancy.get_org(id), &%{org_id: &1.id, project_id: nil, env_id: nil, env: nil})

  defp resolve(:project, %{project_id: id}),
    do:
      found(
        Tenancy.get_project(id),
        &%{org_id: &1.org_id, project_id: &1.id, env_id: nil, env: nil}
      )

  defp resolve(:environment, %{env_id: id}) do
    with {:ok, env} <- found(Tenancy.get_environment(id), & &1),
         {:ok, target} <- resolve(:project, %{project_id: env.project_id}) do
      {:ok, %{target | env_id: env.id, env: env}}
    end
  end

  defp found(nil, _fun), do: {:error, Error.new(:not_found, "not found")}
  defp found(record, fun), do: {:ok, fun.(record)}

  defp authorize(actor, op, target) do
    if Ket.Authz.can?(actor, op.permission, target),
      do: :ok,
      else:
        {:error,
         Error.new(:forbidden, "missing permission #{op.permission}", %{permission: op.permission})}
  end

  # 01 §9.3 confirm gate + 07 §2.1 (egress and irreversible always need a human)
  defp confirm(%Actor{kind: kind}, op, target) when kind in [:agent, :mcp] do
    needed =
      op.risk in [:egress, :irreversible] or op.confirm == :always or
        (op.confirm == :destructive and op.risk == :destructive) or
        (op.confirm == :production and match?(%{kind: :production}, target.env))

    if needed,
      do: {:error, Error.new(:confirmation_required, "#{op.name} needs a human approval")},
      else: :ok
  end

  defp confirm(_actor, _op, _target), do: :ok

  defp run_op(op, actor, input, opts) do
    case op.module.run(actor, input, opts) do
      {:ok, result} -> {:ok, result, Map.new(Op.params(input), fn {k, v} -> {k, [nil, v]} end)}
      {:ok, _result, _changes} = ok -> ok
      {:error, %Ecto.Changeset{} = cs} -> {:error, Error.from_changeset(cs)}
      {:error, %Error{}} = error -> error
    end
  end

  defp audit(%{risk: :read}, _actor, _target, _result, _changes, _opts), do: :ok

  defp audit(op, actor, target, result, changes, opts) do
    # a failing audit insert is a bug (e.g. an actor without id): raising rolls the Op back
    {:ok, _} =
      Ket.Audit.record(%{
        org_id: target.org_id,
        project_id: target.project_id,
        env_id: target.env_id,
        actor_kind: Atom.to_string(actor.kind),
        actor_id: actor.id,
        on_behalf_of: actor.on_behalf_of,
        op: op.name,
        resource_type: op.name |> String.split(".") |> hd(),
        resource_id: resource_id(result),
        changes: redact(changes, op.sensitive_inputs),
        request_id: actor.request_id,
        ip: opts[:ip],
        user_agent: opts[:user_agent]
      })

    :ok
  end

  defp resource_id(%{id: id}) when is_binary(id), do: id
  defp resource_id(_result), do: nil

  defp redact(changes, fields) do
    Map.new(changes, fn {k, v} ->
      if Enum.any?(fields, &(&1 == k or Atom.to_string(&1) == k)),
        do: {k, "[redacted]"},
        else: {k, v}
    end)
  end
end
