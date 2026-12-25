defmodule Ket.Op do
  @moduledoc """
  Declares one Op of the registry (01 §9.3, metadata semantics for MCP and the agent in 07 §2.1):

      defmodule Ket.Ops.Environments.Create do
        use Ket.Op,
          name: "environments.create",
          summary: "...", description: "...",
          permission: "projects:admin", scope: :project,
          input: Input, output: Output,
          http: {:post, "/api/v1/projects/:project_id/environments"},
          risk: :write, toolset: :projects,
          examples: [%{input: %{...}, note: "..."}]

        @impl true
        def run(actor, input, opts), do: ...
      end

  Options are validated at compile time (schema below). The Op is callable once it is listed in `Ket.Ops`.
  `run/3` gets the input cast to the `input` schema's struct and returns `{:ok, result}`, `{:ok, result, changes}`
  (`changes` = the audit row's `{field => [old, new]}`; the default is `{field => [nil, new]}` from the input,
  right for create Ops) or `{:error, %Ket.Error{} | %Ecto.Changeset{}}`. An optional `prepare/3` runs first, outside
  the write transaction. `approval: true` puts the Op behind its environment's approval gate (`Ket.Ops.Approvals`).
  """
  use Boundary, deps: [Ket.Actor], exports: []

  @schema NimbleOptions.new!(
            name: [type: :string, required: true, doc: "`<resource>.<verb>`"],
            summary: [type: :string, required: true],
            description: [
              type: :string,
              required: true,
              doc: "≤ 1200 chars, written for an LLM reader"
            ],
            permission: [type: :string, required: true, doc: "`<resource>:<action>` (01 §4.5)"],
            scope: [
              type: {:in, [:org, :project, :environment, :instance]},
              required: true,
              doc:
                "where the target id comes from; `:instance`: no target, only for the public and share-key " <>
                  "Ops of `/api/v1/peering` (21 §8)"
            ],
            input: [type: :atom, required: true, doc: "OpenApiSpex schema module"],
            output: [type: :atom, required: true, doc: "OpenApiSpex schema module"],
            http: [
              type: {:tuple, [{:in, [:get, :post, :put, :patch, :delete]}, :string]},
              required: true
            ],
            risk: [
              type: {:in, [:read, :write, :destructive, :egress, :irreversible]},
              required: true
            ],
            toolset: [type: :atom, required: true],
            examples: [type: {:list, :map}, default: []],
            confirm: [type: {:in, [:never, :destructive, :production, :always]}, default: :never],
            dry_run: [type: :boolean, default: false],
            idempotent: [type: :boolean, default: false],
            exposure: [
              type: {:list, {:in, [:rest, :mcp, :agent]}},
              default: [:rest, :mcp, :agent]
            ],
            core: [type: :boolean, default: false],
            undo: [
              type: :any,
              default: :none,
              doc: ":soft_delete | :none | :irreversible | {:inverse, op_name}"
            ],
            sensitive_inputs: [
              type: {:list, :atom},
              default: [],
              doc: "redacted in audit, never shown to a model"
            ],
            pii_output: [
              type: :boolean,
              default: false,
              doc: "raw end-user PII in the output: masked via `opts[:mask_pii]` without pii:read"
            ],
            audit_read: [
              type: :boolean,
              default: false,
              doc:
                "a `:read` Op still writes an audit row, op `read:<name>` (06 §5.9 sensitive reads)"
            ],
            secret_output: [
              type: :boolean,
              default: false,
              doc:
                "the output holds a secret (shown once): an `Idempotency-Key` retry is a `conflict`, the body is never stored"
            ],
            sensitive: [
              type: :boolean,
              default: false,
              doc:
                "08 §2.8 sudo mode: a browser session gets `403 reauth_required` unless it re-entered its password in the last 10 minutes"
            ],
            long_running: [type: :boolean, default: false],
            maintenance_ok: [
              type: :boolean,
              default: false,
              doc:
                "runs while its scope is in maintenance mode (13 §8.6): restore status, maintenance, health"
            ],
            page_items: [
              type: :atom,
              default: nil,
              doc: "a list Op whose output has several arrays: the one it pages (`x-ket-page`)"
            ],
            deprecated: [
              type: :any,
              default: nil,
              doc:
                "nil or `%{since: Date.t(), sunset: Date.t() | nil}`: `Deprecation`/`Sunset` headers (08 §3.2)"
            ],
            inert: [
              type: :boolean,
              default: false,
              doc:
                "a project write that changes nothing an environment runs (an empty script, an immutable version " <>
                  "that runs only once deployed): models need no production confirmation for it (07 §4.7, §5.9)"
            ],
            approval: [
              type: :boolean,
              default: false,
              doc:
                "an environment Op whose change waits for a second member where the env's `require_approval` lists its permission (`Ket.Ops.Approvals`)"
            ],
            resource_key: [
              type: :any,
              default: nil,
              doc:
                "R-19 name matcher (01 §4.5): `{matcher, field}` (an input field holds the name), " <>
                  "`{matcher, {mod, fun}}` (`fun.(input, target)` returns it) or `{matcher, :list}` (a list Op " <>
                  "that narrows its result with `Ket.Authz.filter_keys/6`); matchers flag, script, branch, " <>
                  "insight, dashboard"
            ]
          )

  defstruct [:module | Keyword.keys(@schema.schema)]

  @type t :: %__MODULE__{}

  @callback run(Ket.Actor.t(), struct(), keyword()) ::
              {:ok, term()} | {:ok, term(), map() | :unchanged} | {:error, term()}

  @doc """
  Optional: work a write Op does before its transaction (after the target, authz and confirm checks), e.g. builds
  that commit in their own transactions. Returns the opts `run/3` gets. Skipped when the Op is called inside an
  outer transaction.
  """
  @callback prepare(Ket.Actor.t(), struct(), keyword()) :: {:ok, keyword()} | {:error, term()}
  @doc """
  Optional, for `approval: true` Ops: true when this input needs no approval even in a protected environment (the
  kill switch turning a flag off, a staging call). Inputs with `dry_run: true` never need one.
  """
  @callback approval_exempt?(struct()) :: boolean()

  @doc """
  Optional, for `approval: true` Ops: what the change is made against (e.g. the flag state's version), stored with
  the request; approving it fails when the same call now returns something else, unless the approver forces it.
  """
  @callback approval_base(struct(), map()) :: map() | nil

  @doc """
  Optional: true when `actor` may run this input on `target` without the Op's `permission` (self-service, e.g. a
  member managing its own personal access tokens, #146). Called only after the permission check failed; the Op's
  `run/3` keeps its own ceiling checks.
  """
  @callback self_service?(Ket.Actor.t(), struct(), map()) :: boolean()

  @doc """
  Optional, for `approval: true` Ops: the permission the environment's `require_approval` is matched against for
  this input (and that deciding the request needs), when it is not the Op's own permission, e.g.
  `experiments.conclude` shipping to the flag gates like `flags.update`.
  """
  @callback approval_permission(struct()) :: String.t()

  @optional_callbacks prepare: 3,
                      approval_exempt?: 1,
                      approval_base: 2,
                      self_service?: 3,
                      approval_permission: 1

  defmacro __using__(opts) do
    quote do
      @behaviour Ket.Op
      @ket_op Ket.Op.build!(__MODULE__, unquote(opts))
      @doc false
      def __op__, do: @ket_op
    end
  end

  @doc false
  def build!(module, opts) do
    op = struct!(__MODULE__, [module: module] ++ NimbleOptions.validate!(opts, @schema))

    cond do
      not Regex.match?(~r/\A[a-z][a-z0-9_]*\.[a-z][a-z0-9_]*\z/, op.name) ->
        raise ArgumentError, "#{inspect(module)}: op name must be <resource>.<verb>"

      # R-3: every Op is on the app API
      :rest not in op.exposure ->
        raise ArgumentError, "#{inspect(module)}: exposure must include :rest"

      # unknown fields must be rejected, not silently dropped
      op.input.schema().additionalProperties != false ->
        raise ArgumentError, "#{inspect(module)}: input schema needs additionalProperties: false"

      String.length(op.description) > 1200 ->
        raise ArgumentError, "#{inspect(module)}: description over 1200 chars"

      not deprecation?(op.deprecated) ->
        raise ArgumentError,
              "#{inspect(module)}: deprecated must be %{since: Date, sunset: Date | nil}"

      not valid_resource_key?(op.resource_key) ->
        raise ArgumentError, "#{inspect(module)}: bad resource_key #{inspect(op.resource_key)}"

      true ->
        approval!(module, op)
    end
  end

  defp deprecation?(nil), do: true
  defp deprecation?(%{since: %Date{}, sunset: %Date{}}), do: true
  defp deprecation?(%{since: %Date{}} = d), do: Map.get(d, :sunset) == nil
  defp deprecation?(_), do: false

  # the request stores the caller's params: never secrets, and only environment changes are gated
  defp approval!(module, %{approval: true} = op)
       when op.sensitive_inputs != [] or op.scope != :environment or op.risk == :read,
       do:
         raise(
           ArgumentError,
           "#{inspect(module)}: approval Ops are environment-scoped writes without sensitive inputs"
         )

  defp approval!(_module, op), do: op

  @matchers ~w(flag script branch insight dashboard)a

  defp valid_resource_key?(nil), do: true

  defp valid_resource_key?({m, f}) when m in @matchers,
    do: f == :list or is_atom(f) or match?({mod, fun} when is_atom(mod) and is_atom(fun), f)

  defp valid_resource_key?(_), do: false

  @doc "The input struct as a map without the fields the caller left out (nil)."
  @spec params(struct()) :: map()
  def params(input), do: input |> Map.from_struct() |> Map.reject(fn {_, v} -> is_nil(v) end)

  @doc """
  `fields` (nullable inputs of an update Op) the caller sent as an explicit null, as `%{field => nil}` to merge into
  `params/1`: "clear this" (`Ket.Ops.run/4` passes them in `opts[:nulls]`).
  """
  @spec nulls(keyword(), [atom()]) :: map()
  def nulls(opts, fields), do: Map.new(for f <- opts[:nulls] || [], f in fields, do: {f, nil})
end
