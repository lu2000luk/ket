defmodule Ket.AI.VirtualKey do
  @moduledoc """
  The AI settings of a virtual key (`ai_virtual_key_settings`, 04 §10.4); the key itself is an `api_keys` row of
  kind `vk` (`ket_vk_`, 01 §4.3).

    * `allowed_aliases`: the model names the key may request (alias slugs; a `<provider>/<model>` name listed here is
      allowed too). `allow_raw_models`: also every `<provider>/<model>` with direct access on (§2.2).
    * `budget_id`: a budget enforced on this key's requests on top of the env's applicable budgets.
    * `rate_limits`: `{rpm, tpm, concurrency}` of this key alone.
    * `allowed_origins`: browser origins (`https://app.example.com`, `*` = any) allowed to call with the key; CORS
      answers them. A browser request from any other origin is `403`.
    * `require_user_token` (default: on when origins are set): a valid `ket-user-token` must prove the end user;
      its `sub` becomes the request's user. `bound_user_id`: every request is this app user.
    * `callback_hosts`: hosts the key may name in a `callback_url` (04 §24.8; exact host or `*.example.com`).
    * `store_conversations`: overrides the env's "Store conversations" for this key's requests (nil inherits, 04 §9).
  """
  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @primary_key {:key_id, Ket.ID.Type, prefix: "key", autogenerate: false}
  schema "ai_virtual_key_settings" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :allowed_aliases, Ket.Types.JSON, default: []
    field :allow_raw_models, :boolean, default: false
    field :budget_id, Ket.ID.Type, prefix: "bdg"
    field :allowed_origins, Ket.Types.JSON, default: []
    field :require_user_token, :boolean, default: false
    field :bound_user_id, :string
    field :rate_limits, Ket.Types.JSON, default: %{}
    field :callback_hosts, Ket.Types.JSON, default: []
    field :store_conversations, :boolean
    field :updated_at, :utc_datetime_usec
  end

  @doc false
  def changeset(vk, attrs) do
    vk
    |> cast(attrs, [
      :allowed_aliases,
      :allow_raw_models,
      :budget_id,
      :allowed_origins,
      :require_user_token,
      :bound_user_id,
      :rate_limits,
      :callback_hosts,
      :store_conversations
    ])
    |> validate_strings(:allowed_aliases, 100, 256, &model?/1)
    |> validate_strings(:allowed_origins, 50, 256, &origin?/1)
    |> validate_strings(:callback_hosts, 50, 253, &host?/1)
    |> validate_length(:bound_user_id, min: 1, max: 200, count: :bytes)
    |> validate_rate_limits()
    |> validate_required([:require_user_token])
  end

  defp validate_strings(cs, field, max, max_len, ok?) do
    case get_field(cs, field) do
      l when is_list(l) and length(l) <= max ->
        if Enum.all?(l, &(is_binary(&1) and byte_size(&1) in 1..max_len and ok?.(&1))),
          do: put_change(cs, field, Enum.uniq(l)),
          else: add_error(cs, field, "has an invalid entry")

      _ ->
        add_error(cs, field, "must be a list of at most #{max} strings")
    end
  end

  defp model?(m), do: String.valid?(m) and not String.match?(m, ~r/[\x00-\x20\x7f]/)

  defp origin?("*"), do: true

  defp origin?(o) do
    case URI.parse(o) do
      %URI{scheme: s, host: h, path: nil, query: nil, userinfo: nil}
      when s in ["http", "https"] and is_binary(h) and h != "" ->
        true

      _ ->
        false
    end
  end

  defp host?("*." <> rest), do: host?(rest)
  defp host?(h), do: String.match?(h, ~r/\A[a-z0-9]([a-z0-9-]{0,62}\.)*[a-z0-9-]{1,63}\z/)

  defp validate_rate_limits(cs) do
    case get_field(cs, :rate_limits) do
      m when is_map(m) ->
        m = Map.new(m, fn {k, v} -> {to_string(k), v} end)

        if Enum.all?(m, &rate_limit?/1),
          do: put_change(cs, :rate_limits, Map.reject(m, &match?({_, nil}, &1))),
          else: add_error(cs, :rate_limits, "takes rpm, tpm and concurrency, positive integers")

      _ ->
        add_error(cs, :rate_limits, "must be an object")
    end
  end

  defp rate_limit?({k, v}),
    do: k in ["rpm", "tpm", "concurrency"] and (is_nil(v) or (is_integer(v) and v > 0))
end
