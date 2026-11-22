defmodule KetWeb.Edge.OFREP do
  @moduledoc """
  OpenFeature Remote Evaluation Protocol (05 §6.2), implemented against OFREP `service/openapi.yaml` version 0.4.0,
  open-feature/protocol commit `98c4e0de5583c0d79dd938b82975c80125335e92` (2026-09-30). That version defines no
  configuration endpoint, only the two core routes:

  | Route | Body → response |
  |---|---|
  | `POST /ofrep/v1/evaluate/flags/{key}` | `{"context"}` → `{"key", "value", "reason", "variant", "metadata"}` |
  | `POST /ofrep/v1/evaluate/flags` | `{"context"}` → `{"flags": [item], "metadata": {"version"}}`; `ETag`, `If-None-Match` → 304 |

  Auth, admission and evaluation are `/f/v1/evaluate`'s (`KetWeb.Edge.Flags`): a `ket_pk_` or `ket_sk_` key in
  `authorization: Bearer …` or, OFREP's API-key scheme, in `x-api-key` (401 without), an optional
  `ket-user-token` (01 §4.7), one token of the flag rate bucket (429 with `Retry-After`) and an in-flight slot
  (503); a pk sees only client-visible flags, and a flag it may not see answers
  exactly like a missing one (404 `FLAG_NOT_FOUND`; left out of the bulk list). Those transport errors, a too-large or
  timed-out body and snapshot failures are `application/problem+json` (the OFREP schemas for them have no required
  field).

  Context mapping (OFREP context → Ket context of 05 §3.5): `targetingKey` → `user.appId` (it wins over
  `user.appId`); the Ket roots `user`, `group`, `device`, `app`, `client`, `ctx`, `geo`, `request` pass through
  (a pk's `geo`/`request` are dropped by the snapshot as on `/f/v1`); every other attribute → `user.props.<name>`
  (`user.props` wins on a clash).

  Results: `value` as typed by the flag (R-14: boolean, string, number, integer as a JSON number without a fraction,
  enum as its member string, json as the object). `reason` is Ket's when OFREP lists it (`STATIC`, `TARGETING_MATCH`,
  `SPLIT`, `DISABLED`), else `UNKNOWN` (`DEFAULT`, `UNVERIFIED`); `metadata` holds Ket's own `reason`,
  `reasonDetail`, `ruleId`, `fv`, `id` and `experimentId`. An `ERROR` result is `{"key", "errorCode",
  "errorDetails"}`: `FLAG_NOT_FOUND` (404 single), any other Ket code is `GENERAL` (400 single) with the Ket code as
  `errorDetails`. Request errors: a body that is not a JSON object is 400 `PARSE_ERROR`; a context, `targetingKey`,
  `user` or `user.props` of the wrong type is 400 `INVALID_CONTEXT`. Ket never answers `TARGETING_KEY_MISSING`: the
  key is optional since protocol #86, and a flag lacking its bucketing unit serves its default (`DEFAULT`,
  `reasonDetail: MISSING_UNIT`).

  Bulk: every flag the key may see, sorted by key; the `ETag` is a hash of the response body, so it changes exactly
  when this context's results do. Exposures: a single evaluation records one like `/f/v1/evaluate` with `keys`
  (`auto`); bulk evaluation (client providers) records none.
  """
  import Plug.Conn

  alias Ket.Error
  alias Ket.Flags.Eval.Result
  alias KetWeb.Edge.Flags
  alias KetWeb.Problem

  @roots ~w(user group device app client ctx geo request)
  @reasons ~w(STATIC TARGETING_MATCH SPLIT DISABLED)

  @doc "Serves `POST /ofrep/v1/evaluate/flags/{key}` (`key`) or `POST /ofrep/v1/evaluate/flags` (`nil`)."
  def call(conn, key) do
    case Flags.authenticate(conn, api_key: true) do
      {:ok, a} ->
        Flags.admit(conn, a, :flags, &evaluate(&1, &2, key))

      :error ->
        Problem.send(conn, Error.new(:unauthenticated, "a ket_pk_ or ket_sk_ key is required"))
    end
  end

  defp evaluate(conn, a, key) do
    with {:ok, body, conn} <- Flags.body(conn),
         {:ok, ctx} <- request(body),
         {:ok, version, results} <- Flags.run(conn, a, ctx, key && [key]) do
      respond(conn, a, ctx, key, version, results)
    else
      {:error, code, details} ->
        {json(conn, 400, reject_nil(%{key: key, errorCode: code, errorDetails: details})),
         &noop/0}

      {:error, %Error{} = e} ->
        {Problem.send(conn, e), &noop/0}

      %Plug.Conn{} = sent ->
        {sent, &noop/0}
    end
  end

  defp respond(conn, a, ctx, key, _version, results) when is_binary(key) do
    case results[key] do
      nil ->
        {json(conn, 404, not_found(key)), &noop/0}

      r ->
        {status, body} = item(r)
        conn = json(conn, status, body)
        {conn, fn -> Flags.record(conn, a, ctx, [r], "remote") end}
    end
  end

  defp respond(conn, _a, _ctx, nil, version, results) do
    flags =
      results |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&(&1 |> elem(1) |> item() |> elem(1)))

    body = Jason.encode!(%{flags: flags, metadata: %{version: version}})

    etag =
      ~s("#{:crypto.hash(:sha256, body) |> binary_part(0, 16) |> Base.url_encode64(padding: false)}")

    conn = put_resp_header(conn, "etag", etag)

    conn =
      if Flags.not_modified?(conn, etag),
        do: send_resp(conn, 304, ""),
        else: conn |> put_resp_content_type("application/json") |> send_resp(200, body)

    {conn, &noop/0}
  end

  defp item(%Result{reason: "ERROR", error_code: "FLAG_NOT_FOUND"} = r),
    do: {404, not_found(r.key)}

  defp item(%Result{reason: "ERROR"} = r),
    do: {400, reject_nil(%{key: r.key, errorCode: "GENERAL", errorDetails: r.error_code})}

  defp item(%Result{} = r) do
    metadata = r |> Result.json() |> Map.drop(~w(value variant errorCode enum track))

    {200,
     reject_nil(%{
       key: r.key,
       value: r.value,
       reason: if(r.reason in @reasons, do: r.reason, else: "UNKNOWN"),
       variant: r.variant,
       metadata: metadata
     })}
  end

  defp not_found(key),
    do: %{
      key: key,
      errorCode: "FLAG_NOT_FOUND",
      errorDetails: "flag #{inspect(key)} was not found"
    }

  # OFREP context → Ket context (see the moduledoc)
  defp request(body) do
    case Jason.decode(body) do
      {:ok, %{} = b} -> context(Map.get(b, "context", %{}))
      _ -> {:error, "PARSE_ERROR", "the body must be a JSON object"}
    end
  end

  defp context(%{} = c) do
    {tk, attrs} = Map.pop(c, "targetingKey")
    {ket, attrs} = Map.split(attrs, @roots)
    user = Map.get(ket, "user", %{})

    cond do
      not (is_nil(tk) or is_binary(tk)) ->
        {:error, "INVALID_CONTEXT", "targetingKey must be a string"}

      not is_map(user) or not is_map(Map.get(user, "props", %{})) ->
        {:error, "INVALID_CONTEXT", "user and user.props must be objects"}

      true ->
        user = Map.put(user, "props", Map.merge(attrs, Map.get(user, "props", %{})))
        user = if tk, do: Map.put(user, "appId", tk), else: user
        {:ok, Map.put(ket, "user", user)}
    end
  end

  defp context(_), do: {:error, "INVALID_CONTEXT", "context must be an object"}

  defp reject_nil(map), do: Map.reject(map, &is_nil(elem(&1, 1)))

  defp noop, do: :ok

  defp json(conn, status, body),
    do:
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
end
