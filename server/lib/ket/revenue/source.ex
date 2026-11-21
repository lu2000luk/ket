defmodule Ket.Revenue.Source do
  @moduledoc """
  A revenue source (`revenue_sources`, `rev_` id, 01 §4.2): one provider account feeding one environment. Its
  webhook URL is `POST /i/v1/hooks/<rev_id>`.

  | provider | secret | api_key | credentials | config |
  |---|---|---|---|---|
  | `stripe` | the endpoint's `whsec_` signing secret (required) | optional restricted key (`rk_`, or `sk_`) for the backfill and dispute lookups | — | `user_metadata_key` (default `ket_user_id`) |
  | `app_store` | — | — | — | `bundle_id` (required), `environment` (`Production` default, or `Sandbox`), `products` (`{product_id => ISO 8601 period}`) |
  | `play` | — | — | the service account JSON key for the Play Developer API | `package_name`, `audience` (required: the push subscription's OIDC audience), `service_account_email` (required: the push identity), `plans` (`{"<product>:<base plan>" or "<base plan>" => ISO 8601 period}`), `accept_test_purchases` |

  Secrets are never rendered; `secret`, `api_key` and `credentials` are redacted from inspect and audit.
  """
  use Ket.ID.Schema, prefix: "rev"

  @type t :: %__MODULE__{}

  @providers [:stripe, :app_store, :play]
  @periods ~r/\AP[1-9][0-9]?[DWMY]\z/

  def providers, do: @providers

  @derive {Inspect, except: [:secret, :previous_secret, :api_key, :credentials]}
  schema "revenue_sources" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :provider, Ecto.Enum, values: @providers
    field :name, :string
    field :description, :string
    field :enabled, :boolean, default: true
    field :secret, :string, redact: true
    field :previous_secret, :string, redact: true
    field :previous_expires_at, :utc_datetime_usec
    field :api_key, :string, redact: true
    field :credentials, :string, redact: true
    field :config, Ket.Types.JSON, default: %{}
    field :backfill_status, :string
    field :backfill_error, :string
    field :backfill_finished_at, :utc_datetime_usec
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  @doc false
  # the provider is fixed at create: its secrets and config would not fit another one
  def changeset(s, attrs, :create), do: s |> cast(attrs, [:provider]) |> changeset(attrs, :update)

  def changeset(s, attrs, :update) do
    cs = cast(s, attrs, [:name, :description, :enabled, :api_key, :credentials, :config])
    provider = get_field(cs, :provider)

    cs
    |> validate_required([:name, :provider, :config])
    |> validate_format(:name, ~r/\A[A-Za-z0-9_.-]{1,100}\z/,
      message: "must be 1-100 of A-Z a-z 0-9 _ . -"
    )
    |> validate_length(:description, max: 1000)
    |> validate_format(:api_key, ~r/\A(rk|sk)_(live|test)_[A-Za-z0-9]{10,250}\z/,
      message: "must be a Stripe restricted (rk_) or secret (sk_) key"
    )
    |> validate_change(:credentials, &credentials/2)
    |> validate_change(:config, fn :config, c -> config(provider, c) end)
    |> validate_provider_fields()
    |> unique_constraint(:name, name: :revenue_sources_env_id_name_index)
  end

  defp validate_provider_fields(%{valid?: false} = cs), do: cs

  defp validate_provider_fields(cs) do
    s = apply_changes(cs)

    cond do
      s.provider != :stripe and s.api_key != nil ->
        add_error(cs, :api_key, "only Stripe sources take an api_key")

      s.provider != :play and s.credentials != nil ->
        add_error(cs, :credentials, "only Play sources take credentials")

      true ->
        cs
    end
  end

  defp credentials(:credentials, json) do
    case Jason.decode(json) do
      {:ok, %{"client_email" => e, "private_key" => "-----BEGIN" <> _}} when is_binary(e) -> []
      _ -> [credentials: "must be a Google service account JSON key"]
    end
  end

  # config is untrusted input: known keys with bounded values only
  defp config(_provider, c) when not is_map(c), do: [config: "must be an object"]

  defp config(:stripe, c),
    do:
      allow(c, ~w(user_metadata_key)) ++
        str(c, "user_metadata_key", ~r/\A[A-Za-z0-9_\-]{1,40}\z/)

  defp config(:app_store, c) do
    allow(c, ~w(bundle_id environment products)) ++
      need(c, "bundle_id") ++
      str(c, "bundle_id", ~r/\A[A-Za-z0-9.\-]{1,155}\z/) ++
      enum(c, "environment", ~w(Production Sandbox)) ++ periods(c, "products")
  end

  defp config(:play, c) do
    allow(c, ~w(package_name audience service_account_email plans accept_test_purchases)) ++
      need(c, "package_name") ++
      need(c, "audience") ++
      need(c, "service_account_email") ++
      str(c, "package_name", ~r/\A[A-Za-z0-9._]{1,150}\z/) ++
      str(c, "audience", ~r/\A[!-~]{1,500}\z/) ++
      str(c, "service_account_email", ~r/\A[^@\s]{1,200}@[^@\s]{1,200}\z/) ++
      bool(c, "accept_test_purchases") ++ periods(c, "plans")
  end

  defp config(_, _), do: []

  defp allow(c, keys) do
    case Map.keys(c) -- keys do
      [] -> []
      extra -> [config: "unknown keys: #{Enum.map_join(extra, ", ", &to_string/1)}"]
    end
  end

  defp need(c, k), do: if(is_binary(c[k]), do: [], else: [config: "#{k} is required"])

  defp str(c, k, re) do
    case c[k] do
      nil -> []
      v when is_binary(v) -> if v =~ re, do: [], else: [config: "invalid #{k}"]
      _ -> [config: "#{k} must be a string"]
    end
  end

  defp enum(c, k, values) do
    if c[k] in [nil | values],
      do: [],
      else: [config: "#{k} must be one of #{Enum.join(values, ", ")}"]
  end

  defp bool(c, k),
    do: if(c[k] in [nil, true, false], do: [], else: [config: "#{k} must be a boolean"])

  defp periods(c, k) do
    case c[k] do
      nil ->
        []

      %{} = m when map_size(m) <= 500 ->
        if Enum.all?(m, &period?/1),
          do: [],
          else: [config: "#{k} maps ids to ISO 8601 periods (P1W, P1M, P3M, P1Y, ...)"]

      _ ->
        [config: "#{k} must be an object of at most 500 entries"]
    end
  end

  defp period?({id, p}), do: byte_size(id) <= 200 and is_binary(p) and p =~ @periods
end
