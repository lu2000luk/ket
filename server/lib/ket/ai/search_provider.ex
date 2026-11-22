defmodule Ket.AI.SearchProvider do
  @moduledoc """
  A search provider of the `web` plugin (`ai_search_providers`, 04 §25.2): project-level, keyed by `slug`. `kind`
  picks the wire shape (`exa`, `tavily`, `brave`, `serper`, `searxng`), `base_url` the server (defaults per kind),
  `api_key_secret_id` the project secret holding the key per environment (none for a keyless SearXNG),
  `price_micros` what one search costs (billed per request), `settings.max_results` the default result count.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @kinds [:exa, :tavily, :brave, :serper, :searxng]
  @defaults %{
    exa: "https://api.exa.ai",
    tavily: "https://api.tavily.com",
    brave: "https://api.search.brave.com",
    serper: "https://google.serper.dev"
  }
  @slug ~r/\A[a-z0-9][a-z0-9_-]{0,31}\z/

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]
  schema "ai_search_providers" do
    field :project_id, Ket.ID.Type, prefix: "prj", primary_key: true
    field :slug, :string, primary_key: true
    field :kind, Ecto.Enum, values: @kinds
    field :base_url, :string
    field :api_key_secret_id, Ket.ID.Type, prefix: "sec"
    field :price_micros, :integer, default: 0
    field :settings, Ket.Types.JSON, default: %{}
    field :disabled_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The kinds (wire shapes) a search provider may have."
  def kinds, do: @kinds

  @doc "The default base URL of a kind (nil for searxng, which is always self-hosted)."
  def default_url(kind), do: Map.get(@defaults, kind)

  @doc false
  def changeset(row, attrs) do
    row
    |> cast(attrs, [
      :slug,
      :kind,
      :base_url,
      :api_key_secret_id,
      :price_micros,
      :settings,
      :disabled_at
    ])
    |> then(fn cs ->
      kind = get_field(cs, :kind)

      cond do
        get_field(cs, :base_url) == nil ->
          put_change(cs, :base_url, default_url(kind))

        # a kind change moves a row still on the old kind's default URL to the new kind's
        get_change(cs, :kind) != nil and not Map.has_key?(cs.changes, :base_url) and
            cs.data.base_url == default_url(cs.data.kind) ->
          put_change(cs, :base_url, default_url(kind))

        true ->
          cs
      end
    end)
    |> validate_required([:slug, :kind, :base_url])
    |> validate_format(:slug, @slug, message: "must match [a-z0-9][a-z0-9_-]{0,31}")
    |> update_change(:base_url, &String.trim_trailing(&1, "/"))
    |> validate_change(:base_url, &url_errors/2)
    |> validate_number(:price_micros,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 100_000_000
    )
    |> validate_change(:settings, &settings_errors/2)
    |> unique_constraint(:slug,
      name: :ai_search_providers_pkey,
      message: "a search provider of this project has this slug"
    )
    |> unique_constraint(:slug,
      name: :ai_search_providers_project_id_slug_index,
      message: "a search provider of this project has this slug"
    )
  end

  defp url_errors(field, url) do
    case URI.new(url) do
      {:ok, %URI{scheme: s, host: h, userinfo: nil, query: nil, fragment: nil}}
      when s in ["http", "https"] and is_binary(h) and h != "" and byte_size(url) <= 2048 ->
        []

      _ ->
        [{field, "must be an http(s) URL with a host, no credentials, query or fragment"}]
    end
  end

  defp settings_errors(field, %{} = s) do
    Enum.flat_map(s, fn
      {"max_results", n} when is_integer(n) and n in 1..20 -> []
      {"max_results", _} -> [{field, "max_results is an integer from 1 to 20"}]
      {k, _} -> [{field, "unknown setting #{inspect(k)}"}]
    end)
  end

  defp settings_errors(field, _), do: [{field, "must be an object"}]
end
