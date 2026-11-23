defmodule Ket.Compliance.Subject do
  @moduledoc """
  The resolved identity set of a data subject in one environment (06 §5.6.2 `subject_set`): every `usr_` id,
  app user id, anonymous id and device id the person has there, from `Ket.Users.resolve_subject/3`.

  Hashes (06 §5.6.1, §5.6.5): `hash/3` is `HMAC-SHA256(pepper(env), prefix ‖ value)`, the pepper
  `HMAC-SHA256(secret_key_base, "ket:dsr:pepper:v1" ‖ env uuid)`, derived on every node and stored nowhere (as the
  PII key of `Ket.Ingest.EnvConfig`). Without `KET_SECRET_KEY_BASE` (dev, tests) a fixed dev base is used.
  """
  alias Ket.Error

  @enforce_keys [:env_id]
  defstruct env_id: nil, user_ids: [], app_user_ids: [], anonymous_ids: [], device_ids: []

  @type t :: %__MODULE__{
          env_id: String.t(),
          user_ids: [String.t()],
          app_user_ids: [String.t()],
          anonymous_ids: [String.t()],
          device_ids: [String.t()]
        }

  @kinds ~w(app_user_id anonymous_id user_id email)a
  @fields [:user_ids, :app_user_ids, :anonymous_ids, :device_ids]

  @doc "The subject kinds a request may name."
  def kinds, do: @kinds

  @doc "Resolves one identifier (`{kind, value}`) to the subject's full set in `env_id`."
  @spec resolve(String.t(), {atom(), String.t()}, keyword()) :: {:ok, t()} | {:error, Error.t()}
  def resolve(env_id, {kind, value}, opts \\ []) when kind in @kinds do
    opts =
      if kind == :email, do: Keyword.put(opts, :hashes, email_hashes(env_id, value)), else: opts

    with {:ok, set} <- Ket.Users.resolve_subject(env_id, {kind, value}, opts),
         do: {:ok, struct(__MODULE__, Map.put(set, :env_id, env_id))}
  end

  @doc """
  The ingest PII key of `env_id` (`Ket.Ingest.EnvConfig`): `pii`-policy properties are stored as
  `hex(HMAC-SHA256(key, value))`.
  """
  @spec pii_key(String.t()) :: binary()
  def pii_key(env_id) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    secret = Application.get_env(:ket, :boot, [])[:secret_key_base] || "ket-dev-pii"
    :crypto.mac(:hmac, :sha256, secret, ["ket:pii:v1", bin])
  end

  # an email stored under a `pii: hash` policy, as sent and lower-cased
  defp email_hashes(env_id, email) do
    key = pii_key(env_id)

    [email, String.downcase(email)]
    |> Enum.uniq()
    |> Enum.map(&(:hmac |> :crypto.mac(:sha256, key, &1) |> Base.encode16(case: :lower)))
  end

  @doc "Whether the set names nobody (no id of any kind)."
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{} = s), do: Enum.all?(@fields, &(Map.fetch!(s, &1) == []))

  @doc "The JSON form stored with the request (`resolved_set_key`)."
  @spec encode(t()) :: binary()
  def encode(%__MODULE__{} = s), do: s |> Map.from_struct() |> Jason.encode!()

  @doc "The set of an `encode/1` JSON."
  @spec decode(binary()) :: {:ok, t()} | {:error, Error.t()}
  def decode(json) do
    case Jason.decode(json) do
      {:ok, %{"env_id" => env} = m} ->
        {:ok,
         %__MODULE__{
           env_id: env,
           user_ids: list(m["user_ids"]),
           app_user_ids: list(m["app_user_ids"]),
           anonymous_ids: list(m["anonymous_ids"]),
           device_ids: list(m["device_ids"])
         }}

      _ ->
        {:error, Error.new(:invalid_input, "malformed subject set")}
    end
  end

  defp list(l) when is_list(l), do: Enum.filter(l, &is_binary/1)
  defp list(_), do: []

  @doc "Merges sets of one env (a delete batch): every id of any of them."
  @spec union([t()]) :: t()
  def union([first | _] = sets) do
    Enum.reduce(@fields, %__MODULE__{env_id: first.env_id}, fn f, acc ->
      Map.put(acc, f, sets |> Enum.flat_map(&Map.fetch!(&1, f)) |> Enum.uniq() |> Enum.sort())
    end)
  end

  @doc "`HMAC(pepper(env_id), prefix ‖ value)`: `anon:` / `app:` for edge suppression, the kind for requests."
  @spec hash(String.t(), String.t(), String.t()) :: binary()
  def hash(env_id, prefix, value),
    do: :crypto.mac(:hmac, :sha256, pepper(env_id), [prefix, value])

  @doc "The edge suppression hashes of every anonymous and app user id of the set."
  @spec edge_hashes(t()) :: [binary()]
  def edge_hashes(%__MODULE__{} = s),
    do:
      Enum.map(s.anonymous_ids, &hash(s.env_id, "anon:", &1)) ++
        Enum.map(s.app_user_ids, &hash(s.env_id, "app:", &1))

  @doc "The env's pepper (`Ket.Compliance.Suppression` keeps it in its snapshot)."
  @spec pepper(String.t()) :: binary()
  def pepper(env_id) do
    base = Application.get_env(:ket, :boot, [])[:secret_key_base] || "ket-dev-dsr-pepper"
    {:ok, env} = Ket.ID.decode(env_id, "env")
    :crypto.mac(:hmac, :sha256, base, ["ket:dsr:pepper:v1", env])
  end
end
