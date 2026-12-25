defmodule Ket.Error do
  @moduledoc """
  The error every context and Op returns (01 §9.2): `{:error, %Ket.Error{}}`. `code` is a stable snake_case atom,
  `status` the HTTP status the API layer answers with.
  """
  use Boundary, deps: [], exports: []

  require Logger

  alias Ket.Error.Fixes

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
    # script-backed edge routes (03 §6.2)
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
    # the project's repository moves to or from a forge (14 §7.6): `details.retry_after`
    migrating: 423,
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
    # script runs (03 §6): the runtime, its limits and the hook that waits for it
    script_timeout: 504,
    script_overloaded: 503,
    script_rejected: 503,
    script_unavailable: 503,
    script_quarantined: 503,
    script_load_error: 500,
    script_host_error: 500,
    script_killed: 500,
    script_crashed: 500,
    hook_failed: 503,
    forbidden_capability: 403,
    quota_exceeded: 429,
    upstream_unreachable: 502,
    # analytics queries (01 §6.2)
    query_concurrency: 429,
    query_timeout: 504,
    query_limit: 422,
    query_cancelled: 499,
    query_failed: 502,
    native_work_exceeded: 422,
    # a project or environment holds the most of a kind it may (definitions, audience lists)
    limit_exceeded: 422,
    # MCP confirmations (07 §4.6)
    approval_pending: 409,
    rejected_by_user: 403,
    # the KRM agent API (26 §8.2, §9.3): the agent's protocol range misses the server's; `details` names
    # `min_protocol`/`max_protocol`
    protocol_unsupported: 426,
    # Ket-to-Ket (21 §8.4): the calling instance's peering protocol is too old, the instance behind an address or a
    # share key is not the pinned one, an Op the peer cached changed so its schemas must be read again
    peer_upgrade_required: 426,
    peer_identity_changed: 409,
    peer_schema_changed: 409
  }

  # one line per code for the generated `docs/reference/errors.md` (30 §5.2); `Ket.MCP.ReferenceTest` keeps it complete
  @meaning %{
    invalid_input:
      "The input failed validation; `details.errors` lists `{path, message}` per field.",
    invalid_id: "An id is malformed or has the wrong prefix for this field.",
    input_required: "A required input is missing.",
    unauthenticated: "No valid key, token or session was sent.",
    invalid_credentials: "Email or password is wrong (dashboard sign-in).",
    totp_required: "The account has two-factor sign-in on: send the TOTP code too.",
    invalid_totp: "The TOTP or recovery code is wrong or expired.",
    two_factor_required:
      "The organization requires two-factor sign-in and this member has not set it up.",
    sso_required:
      "The organization requires SSO for this member: sign in through the identity provider.",
    sso_failed: "The identity provider's answer could not be verified.",
    sso_no_account: "The SSO identity matches no member and just-in-time provisioning is off.",
    sso_email_unverified: "The identity provider did not mark the email as verified.",
    sso_domain_not_allowed: "The email's domain is not on the connection's allowed domains.",
    reauth_required:
      "The action needs a fresh sign-in (password or SSO) within the last minutes.",
    forbidden: "The caller lacks the permission, scope or grant the Op needs on this resource.",
    identity_unverified:
      "The end user's identity is not verified (identity verification is required).",
    not_found: "The resource does not exist, or the caller may not see it.",
    conflict:
      "The change conflicts with the current state (a unique key, a stale version, a running job).",
    confirmation_required:
      "A model's call (MCP or the agent) needs a human approval first; `details.confirm.policy` says how " <>
        "(`form`, `url` on Ket's own page, or `second_member`). REST and script callers never get it.",
    approval_required:
      "The change waits for a second member's approval (`details.approval_request`).",
    unavailable:
      "A backing service (database, analytics store, a node role) is unavailable; retry later.",
    compute_failed: "A script-backed edge route could not compute its value.",
    script_error: "The script threw or returned an invalid value.",
    method_not_allowed: "The HTTP method is not allowed on this route.",
    gone: "The resource existed but is gone for good (an expired link, a deleted upload).",
    invalid_frame: "The ingest frame could not be decoded (wire format).",
    unsupported_wire_version: "The SDK speaks a wire version this server does not.",
    unsupported_section: "The ingest frame carries a section this server does not know.",
    unsupported_value: "A value in the ingest frame has a type this server does not accept.",
    batch_too_large: "The ingest batch has more events than allowed.",
    request_timeout: "The request body did not arrive in time.",
    payload_too_large: "The body exceeds the route's size limit.",
    migrating:
      "The project's git repository is moving to or from a forge; writes wait until that is over.",
    unsupported_codec: "The body's content encoding is not supported.",
    unsupported_dict: "The compression dictionary named by the frame is unknown.",
    misdirected_request: "The request reached a node without the role that serves it.",
    rate_limited: "Too many requests: wait for `Retry-After`.",
    render_busy: "Every export render slot of the node is busy; retry shortly.",
    render_failed: "The export render worker failed on this input.",
    connector_error: "The customer database behind a connector answered with an error.",
    deadline_exceeded: "The work ran past its deadline (a connector query, a hook).",
    capability_missing: "The analytics backend has no equivalent for a construct of this query.",
    tail_limit: "Too many live tails are open.",
    budget_exceeded: "An AI budget is spent for its period.",
    model_not_allowed: "The key or policy does not allow this model.",
    unknown_model: "No provider serves a model of this name.",
    unsupported_feature: "The model or provider does not support a requested feature.",
    guardrail_blocked: "An AI guardrail blocked the request or the response.",
    context_length_exceeded: "The prompt is longer than the model's context window.",
    no_healthy_target: "Every provider target of the model is failing or cooling down.",
    upstream_timeout: "The provider did not answer in time.",
    provider_auth_failed: "The provider rejected the stored credentials.",
    provider_script_failed: "A provider script (convert hook) failed.",
    upstream_error: "The provider could not be reached or broke the stream.",
    invalid_model_variant: "The model name carries an unknown variant suffix.",
    alias_loop: "A model alias chain is longer than 3 hops.",
    output_expired: "The generated output is no longer stored here or at the provider.",
    invalid_request: "OAuth: the request is malformed (RFC 6749 §5.2).",
    invalid_client: "OAuth: the client is unknown or failed to authenticate.",
    invalid_grant: "OAuth: the code, refresh token or verifier is invalid or expired.",
    unauthorized_client: "OAuth: the client may not use this grant type.",
    unsupported_grant_type: "OAuth: the grant type is not supported.",
    unsupported_response_type: "OAuth: the response type is not supported.",
    invalid_scope: "OAuth: a requested scope is unknown or not allowed.",
    invalid_target: "OAuth: the `resource` indicator is not this server (RFC 8707).",
    invalid_redirect_uri: "OAuth: the redirect URI is not registered for the client.",
    invalid_client_metadata: "OAuth: dynamic client registration metadata is invalid (RFC 7591).",
    access_denied: "OAuth: the member denied the authorization.",
    precondition_failed: "An agent guard: a step this call needs has not happened in the run.",
    read_only_cached_hook: "A hook whose result is cached tried to write.",
    backup_format_too_new: "The backup was written by a newer format version.",
    backup_format_unknown: "The file is not a `.ketbak` backup.",
    backup_critical_unknown: "The backup carries a critical section this version does not know.",
    backup_schema_too_new: "The backup's database schema is newer than this server's.",
    backup_key_failed: "No configured key opens the encrypted backup.",
    backup_hash_mismatch: "The backup's bytes do not match their recorded hash.",
    restore_mismatch: "The restored rows do not match the backup's manifest.",
    template_invalid: "A message template failed its checks (`details.errors`).",
    maintenance: "The instance is in maintenance mode; retry after `Retry-After`.",
    protocol_unsupported: "The KRM agent's protocol range does not overlap the server's.",
    peer_upgrade_required:
      "The calling Ket instance speaks a peering protocol this one no longer serves; `details.min_protocol` " <>
        "names the oldest one. Upgrade the calling instance.",
    peer_identity_changed:
      "The Ket instance behind the address or the share key is not the pinned one. If that is expected, an " <>
        "admin confirms it (`ket_peers.handshake` with `confirm_instance_id`, or `ket_shares.update` with `reset_peer`).",
    peer_schema_changed:
      "The other Ket instance changed an Op since its schemas were read; the next handshake reads them again.",
    script_timeout: "The script did not finish before its deadline.",
    script_overloaded: "The script process has too much work queued.",
    script_rejected: "Every script process is at its limit of calls in flight.",
    script_unavailable: "No script process is ready on the node.",
    script_quarantined: "The script version was stopped after repeated kills.",
    script_load_error: "The script version could not be loaded.",
    script_host_error: "The script process answered something unreadable.",
    script_killed: "The watchdog stopped the script (CPU time or memory).",
    script_crashed: "The script process exited during the call.",
    hook_failed: "A hook the action waits for failed, timed out or answered an invalid value.",
    forbidden_capability: "The script called something its deployment was not granted.",
    quota_exceeded: "The invocation or the caller's budget reached a limit.",
    upstream_unreachable: "The address a script called could not be reached.",
    query_concurrency: "Too many analytics queries run at once.",
    query_timeout: "The analytics query ran past its time limit.",
    query_limit: "The analytics query went over its row or memory limit.",
    query_cancelled: "The analytics query was cancelled.",
    query_failed: "The analytics database refused the query.",
    native_work_exceeded: "The analysis is over the work one run may do.",
    limit_exceeded: "The project or environment holds the most of these it may.",
    approval_pending: "A model's change still waits for a member's decision.",
    rejected_by_user: "A member rejected the model's change.",
    internal: "An unexpected server error; the `request_id` finds it in the logs."
  }

  @doc "Every registered code with its HTTP status, meaning, cause and fix, by code (`docs/reference/errors.md`)."
  @spec reference() :: [map()]
  def reference do
    cases = Enum.group_by(Fixes.cases_reference(), & &1.code, &Map.delete(&1, :code))

    for {code, status} <- Enum.sort(codes()) do
      name = Atom.to_string(code)
      entry = Fixes.entry(code) || %{cause: nil, fix: nil}

      %{code: name, status: status, meaning: @meaning[code]}
      |> Map.merge(entry)
      |> then(&if(cases[name], do: Map.put(&1, :cases, cases[name]), else: &1))
    end
  end

  @doc """
  Why `e` happened and how to fix it: `%{cause: text, fix: %{text, command?, setting?, page?, docs?}}`
  (`Ket.Error.Fixes`). A call site that knows the exact fix sets `details.fix` (`%{cause: ..., text: ..., ...}`).
  """
  @spec explain(t()) :: %{cause: String.t(), fix: Fixes.fix()}
  def explain(%__MODULE__{} = e), do: Fixes.explain(e.code, e.message, e.details, e.status)

  @doc "`e` for a terminal: the message, why, the fix and its command, one per line."
  @spec to_text(t()) :: String.t()
  def to_text(%__MODULE__{} = e) do
    %{cause: cause, fix: fix} = explain(e)

    [
      e.message,
      "Why: " <> cause,
      "Fix: " <> fix.text,
      fix[:setting] && "Setting: " <> fix.setting,
      fix[:command] && "Run: " <> fix.command
    ]
    |> Enum.filter(& &1)
    |> Enum.join("\n  ")
  end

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
