defmodule Ket.Error do
  @moduledoc """
  The error every context and Op returns (01 §9.2): `{:error, %Ket.Error{}}`. `code` is a stable snake_case atom,
  `status` the HTTP status the API layer answers with.
  """
  use Boundary, deps: [], exports: []

  @enforce_keys [:code, :message]
  defstruct [:code, :message, details: %{}, status: 500]

  @type t :: %__MODULE__{code: atom(), message: String.t(), details: map(), status: 400..599}

  # codes not listed here are 500 until their owner adds them
  @status %{
    invalid_input: 400,
    invalid_id: 400,
    input_required: 400,
    unauthenticated: 401,
    forbidden: 403,
    identity_unverified: 403,
    not_found: 404,
    conflict: 409,
    confirmation_required: 409,
    unavailable: 503,
    # script-backed edge routes (03 Â§6.2)
    compute_failed: 503,
    script_error: 500,
    method_not_allowed: 405,
    gone: 410,
    # edge ingest (02 §5.3, packages/wire/SPEC.md §9)
    invalid_frame: 400,
    unsupported_wire_version: 400,
    unsupported_section: 400,
    unsupported_value: 400,
    batch_too_large: 400,
    request_timeout: 408,
    payload_too_large: 413,
    unsupported_codec: 415,
    unsupported_dict: 415,
    misdirected_request: 421,
    rate_limited: 429,
    # app-DB connectors (03 §12): the customer's database failed or ran out of time
    connector_error: 502,
    deadline_exceeded: 504,
    # live tail caps (08 §2.7)
    tail_limit: 429,
    # AI proxy (04 §2.4)
    budget_exceeded: 402,
    model_not_allowed: 403,
    unknown_model: 404,
    unsupported_feature: 400,
    guardrail_blocked: 400,
    context_length_exceeded: 400,
    no_healthy_target: 503,
    upstream_timeout: 504,
    provider_auth_failed: 502,
    provider_script_failed: 502,
    # the provider could not be reached, or broke a stream mid-way (04 §3.5, as built)
    upstream_error: 502,
    # a video job's output is neither stored nor still at the provider (04 §24.4)
    output_expired: 410
  }

  @spec new(atom(), String.t(), map()) :: t()
  def new(code, message, details \\ %{}),
    do: %__MODULE__{
      code: code,
      message: message,
      details: details,
      status: Map.get(@status, code, 500)
    }

  @doc "`conflict` when every error is a unique constraint, `invalid_input` otherwise; `details.errors` maps field → messages."
  @spec from_changeset(Ecto.Changeset.t()) :: t()
  def from_changeset(%Ecto.Changeset{} = cs) do
    errors =
      Ecto.Changeset.traverse_errors(cs, fn {msg, opts} ->
        Regex.replace(~r/%{(\w+)}/, msg, fn _, key ->
          opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
        end)
      end)

    code =
      if Enum.all?(cs.errors, fn {_, {_, opts}} -> opts[:constraint] == :unique end),
        do: :conflict,
        else: :invalid_input

    new(
      code,
      "invalid #{cs.data.__struct__ |> Module.split() |> List.last() |> Macro.underscore()}",
      %{
        errors: errors
      }
    )
  end
end
