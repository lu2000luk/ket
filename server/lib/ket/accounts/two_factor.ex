defmodule Ket.Accounts.TwoFactor do
  @moduledoc """
  Two-factor sign-in for dashboard members (08 §2.8, #126): TOTP (`Ket.Accounts.TOTP`) plus 10 single-use recovery
  codes.

  - Enrolment is two steps and stores nothing until it is confirmed: `setup/1` makes a key and seals it into an
    `enrollment` token (encrypted with the secret key base, 15 min); `enable/3` checks a code of that key and stores
    it as a `Ket.Vault` envelope in `members.totp_secret` (AAD `"ket-totp:<member id>"`), then answers the recovery
    codes, shown once.
  - Replay protection: `members.totp_last_step` holds the last accepted 30 s step; a code is accepted only for a
    later step (one atomic update, so two requests with the same code cannot both pass). Codes of the step before
    and after now are accepted for clock drift.
  - Recovery codes (`xxxxx-xxxxx`, 50 bits) are stored as SHA-256 hashes in `member_recovery_codes`; using one
    stamps `used_at` (atomically). Regenerating replaces them all.
  - Rate limits are the sign-in limiter's (`Ket.Accounts.Limiter`): the caller wraps `verify/2` in it.
  - An org can require 2FA (`settings.security.require_2fa`): `required_by/1` names the member's orgs that do.
  """
  import Ecto.Query

  alias Ket.Accounts.TOTP
  alias Ket.{Error, Repo, Tenancy}

  @recovery_count 10
  @enroll_ttl 900
  @salt "ket.totp.enroll.v1"
  @alphabet ~c"0123456789abcdefghjkmnpqrstvwxyz"

  defmodule RecoveryCode do
    @moduledoc false
    use Ecto.Schema
    @primary_key false
    schema "member_recovery_codes" do
      field :member_id, Ket.ID.Type, prefix: "mem", primary_key: true
      field :code_hash, :string, primary_key: true
      field :used_at, :utc_datetime_usec
      field :inserted_at, :utc_datetime_usec
    end
  end

  @doc "Whether the member has 2FA on."
  @spec enabled?(struct()) :: boolean()
  def enabled?(%{totp_secret: s}), do: is_binary(s)

  @doc "`%{enabled, enabled_at, recovery_codes_left, required_by}` for `/me`."
  @spec status(struct()) :: map()
  def status(member) do
    %{
      enabled: enabled?(member),
      enabled_at: member.totp_enabled_at,
      recovery_codes_left: if(enabled?(member), do: codes_left(member.id), else: 0),
      required_by: required_by(member.id)
    }
  end

  @doc "The slugs of the member's orgs that require 2FA."
  @spec required_by(String.t()) :: [String.t()]
  def required_by(member_id) do
    for {o, _role} <- Tenancy.member_orgs(member_id), require_2fa?(o), do: o.slug
  end

  @doc "Whether an org requires 2FA of its members."
  @spec require_2fa?(struct() | nil) :: boolean()
  def require_2fa?(%{settings: %{"security" => %{"require_2fa" => true}}}), do: true
  def require_2fa?(_org), do: false

  @doc """
  Starts enrolment: `{:ok, %{secret, uri, enrollment}}` (`secret` base32, `uri` the `otpauth://` URI for a QR
  code). `conflict` when 2FA is already on.
  """
  @spec setup(struct(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def setup(member, issuer \\ "Ket") do
    if enabled?(member) do
      {:error, Error.new(:conflict, "two-factor sign-in is already on; turn it off first")}
    else
      secret = TOTP.new_secret()
      token = Plug.Crypto.encrypt(key_base(), @salt, {member.id, secret}, max_age: @enroll_ttl)

      {:ok,
       %{
         secret: TOTP.encode(secret),
         uri: TOTP.uri(secret, member.email, issuer),
         enrollment: token
       }}
    end
  end

  @doc "Confirms enrolment with a code of the new key; `{:ok, recovery_codes}`."
  @spec enable(struct(), String.t(), String.t()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def enable(member, enrollment, code) when is_binary(enrollment) and is_binary(code) do
    with :ok <-
           if(enabled?(member),
             do: {:error, Error.new(:conflict, "two-factor sign-in is already on")},
             else: :ok
           ),
         {:ok, {id, secret}} when id == member.id <-
           Plug.Crypto.decrypt(key_base(), @salt, enrollment, max_age: @enroll_ttl),
         step when is_integer(step) <- TOTP.match(secret, code, TOTP.step()) || invalid_code(),
         {:ok, envelope, _kid} <- seal(member.id, secret) do
      Repo.transact(fn -> turn_on(member.id, envelope, step) end)
    else
      {:error, %Error{}} = e ->
        e

      _ ->
        {:error, Error.new(:invalid_input, "the enrolment expired or is not yours; start again")}
    end
  end

  def enable(_member, _enrollment, _code),
    do: {:error, Error.new(:invalid_input, "enrollment and code are required")}

  @doc """
  Checks a second factor: `%{"code" => totp}` or `%{"recovery_code" => code}`. `:ok`, `{:error, :missing}` (neither
  given) or `{:error, :invalid}` (wrong, reused or replayed).
  """
  @spec verify(struct(), map()) :: :ok | {:error, :missing | :invalid}
  def verify(member, %{"code" => code}) when is_binary(code) and code != "" do
    with {:ok, secret} <- secret(member),
         step when is_integer(step) <- TOTP.match(secret, code, TOTP.step()),
         true <- Tenancy.put_totp(member.id, {:step, step}) do
      :ok
    else
      _ -> {:error, :invalid}
    end
  end

  def verify(member, %{"recovery_code" => code}) when is_binary(code) and code != "" do
    case Repo.update_all(
           from(r in RecoveryCode,
             where:
               r.member_id == ^member.id and r.code_hash == ^hash_code(code) and is_nil(r.used_at)
           ),
           set: [used_at: DateTime.utc_now()]
         ) do
      {1, _} -> :ok
      _ -> {:error, :invalid}
    end
  end

  def verify(_member, _input), do: {:error, :missing}

  @doc "Turns 2FA off (the caller checked a current factor): the key and the recovery codes go."
  @spec disable(struct()) :: :ok
  def disable(member) do
    Repo.transact(fn ->
      Tenancy.put_totp(member.id, :disable)
      Repo.delete_all(from(r in RecoveryCode, where: r.member_id == ^member.id))
      {:ok, :ok}
    end)

    :ok
  end

  @doc "New recovery codes (the old ones stop working); `conflict` without 2FA."
  @spec regenerate(struct()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def regenerate(member) do
    if enabled?(member),
      do: Repo.transact(fn -> {:ok, replace_codes(member.id)} end),
      else: {:error, Error.new(:conflict, "two-factor sign-in is off")}
  end

  # inside the transaction: a concurrent enable lost the race when the key is already set
  defp turn_on(member_id, envelope, step) do
    if Tenancy.put_totp(member_id, {:enable, envelope, step}),
      do: {:ok, replace_codes(member_id)},
      else: {:error, Error.new(:conflict, "two-factor sign-in is already on")}
  end

  defp replace_codes(member_id) do
    Repo.delete_all(from(r in RecoveryCode, where: r.member_id == ^member_id))
    now = DateTime.utc_now()
    codes = for _ <- 1..@recovery_count, do: new_code()

    Repo.insert_all(
      RecoveryCode,
      for(c <- codes, do: %{member_id: member_id, code_hash: hash_code(c), inserted_at: now})
    )

    codes
  end

  defp codes_left(member_id),
    do:
      Repo.aggregate(
        from(r in RecoveryCode, where: r.member_id == ^member_id and is_nil(r.used_at)),
        :count
      )

  defp new_code do
    chars = for <<b <- :crypto.strong_rand_bytes(10)>>, do: Enum.at(@alphabet, rem(b, 32))
    {a, b} = Enum.split(chars, 5)
    to_string(a) <> "-" <> to_string(b)
  end

  # case, spaces and dashes do not matter when typing a code back
  defp hash_code(code) do
    norm = code |> String.downcase() |> String.replace(~r/[\s-]/, "")
    :crypto.hash(:sha256, norm) |> Base.encode16(case: :lower)
  end

  defp secret(%{id: id, totp_secret: env}) when is_binary(env),
    do: Ket.Vault.decrypt(env, aad(id))

  defp secret(_member), do: {:error, :none}

  defp seal(id, secret) do
    case Ket.Vault.encrypt(secret, aad(id)) do
      {:ok, _, _} = ok ->
        ok

      {:error, _} ->
        {:error, Error.new(:unavailable, "no encryption key configured (KET_ENCRYPTION_KEYS)")}
    end
  end

  defp aad(id), do: "ket-totp:" <> id

  defp invalid_code, do: {:error, Error.new(:invalid_totp, "the code is wrong or expired")}

  defp key_base,
    do:
      Application.get_env(:ket, :boot, [])[:secret_key_base] ||
        "ket-dev-totp-enrolment-key-base-not-for-production"
end
