defmodule Ket.Error do
  @moduledoc """
  The error every context and Op returns (01 §9.2): `{:error, %Ket.Error{}}`. `code` is a stable snake_case atom,
  `status` the HTTP status the API layer answers with.
  """
  use Boundary, deps: [], exports: []

  require Logger

  @enforce_keys [:code, :message]
  defstruct [:code, :message, details: %{}, status: 500]

  @type t :: %__MODULE__{code: atom(), message: String.t(), details: map(), status: 400..599}

  # codes not listed here are 500 until their owner adds them
  @status %{
    invalid_input: 400,
    invalid_id: 400,
    input_required: 400,
    unauthenticated: 401,
    # dashboard sign-in (01 §4.4, 08 §2.8)
    invalid_credentials: 401,
    totp_required: 401,
    # 2FA and SSO (08 §2.8, §9.3, #126)
    invalid_totp: 401,
    two_factor_required: 403,
    sso_required: 403,
    sso_failed: 400,
    sso_no_account: 403,
    sso_email_unverified: 403,
    sso_domain_not_allowed: 403,
    reauth_required: 403,
    forbidden: 403,
    identity_unverified: 403,
    not_found: 404,
    conflict: 409,
    confirmation_required: 409,
    # 01 §4.5: the change waits as an approval request for a second member (`details.approval_request`)
    approval_required: 409,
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
    # the export render worker (15 §6.3): every render slot of the node is busy, or the worker threw
    render_busy: 429,
    render_failed: 422,
    # app-DB connectors (03 §12): the customer's database failed or ran out of time
    connector_error: 502,
    deadline_exceeded: 504,
    # the analytics backend has no equivalent for a construct (11 §3.3, a Doris statement left with a ClickHouse
    # function)
    capability_missing: 501,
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
    # a model name with an unknown variant suffix (04 §25.1)
    invalid_model_variant: 400,
    # a resolveAlias hook chained placeholders past 3 hops (04 §7.3b): the script's routing is broken
    alias_loop: 500,
    # a video job's output is neither stored nor still at the provider (04 §24.4)
    output_expired: 410,
    # the OAuth 2.1 authorization server (07 §4.10): RFC 6749 §5.2 / RFC 7591 §3.2.2 / RFC 8707 error codes
    invalid_request: 400,
    invalid_client: 401,
    invalid_grant: 400,
    unauthorized_client: 400,
    unsupported_grant_type: 400,
    unsupported_response_type: 400,
    invalid_scope: 400,
    invalid_target: 400,
    invalid_redirect_uri: 400,
    invalid_client_metadata: 400,
    access_denied: 403,
    # an agent guard (07 §5.9): the step the call needs first has not happened in this run
    precondition_failed: 412,
    # a write from a script hook with deps, whose result is cached (03 §6.4)
    read_only_cached_hook: 403,
    # `.ketbak` backups (13 §5.3, §8.2, §8.4): refused versions, keys that do not open the file, changed bytes
    backup_format_too_new: 422,
    backup_format_unknown: 422,
    backup_critical_unknown: 422,
    backup_schema_too_new: 422,
    backup_key_failed: 422,
    backup_hash_mismatch: 422,
    # restore (13 §8.5): the restored rows do not match the backup's manifest (nothing is rolled back)
    restore_mismatch: 422,
    # message templates (05 §11.5): Liquid, MJML, variables or CAN-SPAM checks failed (`details.errors`)
    template_invalid: 422,
    # maintenance mode (13 §8.6): `details.retry_after` becomes the `Retry-After` header
    maintenance: 503,
    # the KRM agent API (26 §8.2, §9.3): the agent's protocol range misses the server's; `details` names
    # `min_protocol`/`max_protocol`
    protocol_unsupported: 426
  }

  @doc "The registered codes with their HTTP status (`internal` and unlisted codes are 500)."
  @spec codes() :: %{atom() => 400..599}
  def codes, do: Map.put(@status, :internal, 500)

  @spec new(atom(), String.t(), map()) :: t()
  def new(code, message, details \\ %{}),
    do: %__MODULE__{
      code: code,
      message: message,
      details: details,
      status: Map.get(@status, code, 500)
    }

  @doc """
  The `unavailable` error for a failed ClickHouse call in `context` (the caller's module or Op name). Logs the
  underlying `reason` once (`Logger.warning`: kind, ClickHouse code and message with quoted literals redacted; an
  exit is reduced to its tag, never the call it carried, which holds the query and params) and emits
  `[:ket, :ch, :unavailable]` (`%{count: 1}`, metadata `context`, `reason` kind atom, `ch_code`).
  `details.ch_code` is set when ClickHouse answered with an error code.
  """
  @spec ch_unavailable(module() | String.t(), term()) :: t()
  def ch_unavailable(context, reason) do
    {kind, code, text} = ch_reason(reason)
    code_text = if code, do: " code #{code}", else: ""

    Logger.warning(
      "analytics store unavailable in #{inspect_context(context)}: #{kind}#{code_text}: #{text}"
    )

    :telemetry.execute([:ket, :ch, :unavailable], %{count: 1}, %{
      context: context,
      reason: kind,
      ch_code: code
    })

    new(:unavailable, "analytics store unavailable", if(code, do: %{ch_code: code}, else: %{}))
  end

  defp inspect_context(c) when is_atom(c), do: inspect(c)
  defp inspect_context(c), do: to_string(c)

  # a `Ket.Analytics.Error` (or a driver error with a code); matched by shape: this boundary has no deps
  defp ch_reason(%{__exception__: true, code: code, message: m}) when is_integer(code),
    do: {:ch_error, code, redact(m)}

  defp ch_reason(%DBConnection.ConnectionError{message: m}),
    do: {:connection, nil, redact(m)}

  defp ch_reason(%Mint.TransportError{reason: r}),
    do: {:transport, nil, redact(inspect(r))}

  defp ch_reason({:exit, reason}), do: {:exit, nil, exit_tag(reason)}
  defp ch_reason(e) when is_exception(e), do: {:other, nil, redact(Exception.message(e))}
  defp ch_reason(a) when is_atom(a), do: {:other, nil, Atom.to_string(a)}
  defp ch_reason(_), do: {:other, nil, "unexpected reply"}

  # `{:timeout, {GenServer, :call, [pid, msg, t]}}` carries the request: keep only the tag
  defp exit_tag({tag, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp exit_tag(tag) when is_atom(tag), do: Atom.to_string(tag)
  defp exit_tag(_), do: "exit"

  # ClickHouse quotes the offending value ('...'); a bound parameter must not reach the log
  defp redact(m),
    do: m |> to_string() |> String.slice(0, 500) |> then(&Regex.replace(~r/'[^']*'/, &1, "'…'"))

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
