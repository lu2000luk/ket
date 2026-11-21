defmodule Ket.Computed.Auth do
  @moduledoc """
  The `/c/v1` access matrix (02 §11.2, 01 §4.7, `require_verified_identity` on):

  | key | `secret` | `public` | `public_verified` |
  |---|---|---|---|
  | `sk` | read | read | read |
  | `pk` | `403 forbidden` | read | read with a valid `ket-user-token`: any user for a global value, `sub` = the requested `app_user_id` for a user value; else `403 identity_unverified` |

  User KV over `/c/v1` is `sk` only until KV namespace policies exist (02 §9.5 `user_kv_namespaces`): every key is
  `secret` for `pk`.

  When the env opted out of `require_verified_identity` (`Ket.Keys.require_verified_identity?/1`, 01 §4.7), a pk caller
  reads `public_verified` values like `public` ones, token or not.

  Tokens are verified by `Ket.Keys.verify_user_token/2` (01 §4.7). Tests may stub it with
  `config :ket, #{inspect(__MODULE__)}, verifier: module`, where `module.verify_user_token(env_id, token)` returns
  `{:ok, app_user_id}` or `{:error, reason}`; any other result rejects the token (fail closed).
  """
  alias Ket.Computed.Definition
  alias Ket.{Error, Keys}

  @doc "`:ok` when a `kind` key (with `token`, the `ket-user-token` or nil) may read `definition`'s value."
  @spec check(:pk | :sk, String.t(), Definition.t(), String.t() | nil, String.t() | nil) ::
          :ok | {:error, Error.t()}
  def check(:sk, _env_id, _definition, _token, _app_user_id), do: :ok
  def check(:pk, _env_id, %Definition{visibility: :public}, _token, _app_user_id), do: :ok

  def check(
        :pk,
        env_id,
        %Definition{visibility: :public_verified, scope: scope},
        token,
        app_user_id
      ) do
    case verify(env_id, token) do
      {:ok, _sub} when scope == :global ->
        :ok

      {:ok, sub} when sub == app_user_id ->
        :ok

      _ ->
        if Keys.require_verified_identity?(env_id),
          do:
            {:error,
             Error.new(:identity_unverified, "a valid ket-user-token for this user is required")},
          else: :ok
    end
  end

  def check(:pk, _env_id, %Definition{}, _token, _app_user_id), do: forbidden()

  @doc "User KV over `/c/v1`: `sk` only (see the moduledoc)."
  @spec check_kv(:pk | :sk) :: :ok | {:error, Error.t()}
  def check_kv(:sk), do: :ok
  def check_kv(:pk), do: forbidden()

  @doc "The `app_user_id` a Ket user token proves in `env_id`, or `:error`."
  @spec verify(String.t(), String.t() | nil) :: {:ok, String.t()} | :error
  def verify(_env_id, nil), do: :error

  def verify(env_id, token) do
    verifier = Application.get_env(:ket, __MODULE__, [])[:verifier] || Keys

    case verifier.verify_user_token(env_id, token) do
      {:ok, sub} -> {:ok, sub}
      _ -> :error
    end
  end

  defp forbidden, do: {:error, Error.new(:forbidden, "this key cannot read this value")}
end
