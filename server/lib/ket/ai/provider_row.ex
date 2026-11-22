defmodule Ket.AI.ProviderRow do
  @moduledoc """
  A row of the provider registry (`ai_providers`, `prv_`, 04 §4.1, §17.1). `project_id` NULL = org-level (every
  project of the org), set = project-level (`env_id` NULL = every environment of the project). The compiled form the
  proxy uses is `Ket.AI.Provider`.
  """
  use Ket.ID.Schema, prefix: "prv"

  @type t :: %__MODULE__{}

  @api_types [:openrouter, :anthropic, :google, :openai, :custom]
  @slug ~r/\A[a-z0-9][a-z0-9_-]{0,31}\z/
  @settings %{
    "region" => :string,
    "api_version" => :string,
    "supports_responses" => :boolean,
    "supports_rerank" => :boolean,
    "supports_video" => :boolean,
    "supports_batch" => :boolean,
    "h2_ok" => :boolean,
    "zdr" => :boolean,
    "no_train" => :boolean,
    "supports_stream" => :boolean,
    "stream_batch_ms" => :integer,
    "probe_path" => :string,
    # prompt caching (04 §8, #77): per-model prices, explicit-marker models, Gemini explicit cache minimum
    "prices" => :prices,
    "prompt_cache_breakpoint_models" => :prefixes,
    "explicit_cache_models" => :prefixes,
    "cache_min_tokens" => :integer,
    # auto prompt_cache_key on openai/openrouter targets (default: openrouter and api.openai.com only)
    "prompt_cache_key" => :boolean,
    "image_route" => :string
  }
  # set by Ket from the request or the transport; a static provider header must not override them
  @reserved_headers ~w(host content-length transfer-encoding connection keep-alive upgrade te trailer
    proxy-authorization proxy-connection expect)

  schema "ai_providers" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :slug, :string
    field :name, :string
    field :base_url, :string
    field :api_type, Ecto.Enum, values: @api_types
    field :api_key_secret_id, Ket.ID.Type, prefix: "sec"
    field :script_id, Ket.ID.Type, prefix: "scr"
    field :headers, Ket.Types.JSON, default: %{}
    field :auth, Ecto.Enum, values: [:default, :none], default: :default
    field :settings, Ket.Types.JSON, default: %{}
    field :disabled_at, :utc_datetime_usec
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  @doc "The closed set of apiTypes (one adapter each; `custom` = conversion script)."
  def api_types, do: @api_types

  @doc "The settings keys and their JSON types."
  def settings_keys, do: @settings

  @doc false
  def changeset(row, attrs) do
    row
    |> cast(attrs, [
      :slug,
      :name,
      :base_url,
      :api_type,
      :api_key_secret_id,
      :script_id,
      :headers,
      :auth,
      :settings,
      :disabled_at
    ])
    |> validate_required([:slug, :name, :base_url, :api_type])
    |> validate_format(:slug, @slug,
      message: "must match [a-z0-9][a-z0-9_-]{0,31} (no /: it prefixes direct model names)"
    )
    |> validate_length(:name, max: 200)
    |> update_change(:base_url, &String.trim_trailing(&1, "/"))
    |> validate_change(:base_url, &base_url_errors/2)
    |> validate_change(:headers, &header_errors/2)
    |> validate_change(:settings, &settings_errors/2)
    |> validate_script()
    |> unique_constraint(:slug,
      name: :ai_providers_org_id_slug_index,
      message: "an org provider with this slug exists"
    )
    |> unique_constraint(:slug,
      name: :ai_providers_project_id_slug_index,
      message: "a provider of this project has this slug"
    )
  end

  # 04 §17.1 CHECKs: custom <=> script; org-level rows have no env and are never custom
  defp validate_script(cs) do
    custom? = get_field(cs, :api_type) == :custom
    script? = get_field(cs, :script_id) != nil
    org? = get_field(cs, :project_id) == nil

    cond do
      custom? and org? ->
        add_error(
          cs,
          :api_type,
          "an org provider cannot be custom: conversion scripts are project scripts"
        )

      org? and get_field(cs, :env_id) != nil ->
        add_error(cs, :env_id, "an org provider has no environment restriction")

      custom? and not script? ->
        add_error(cs, :script_id, "is required for apiType custom")

      script? and not custom? ->
        add_error(cs, :script_id, "is only for apiType custom")

      true ->
        cs
    end
  end

  defp base_url_errors(field, url) do
    case URI.new(url) do
      {:ok, %URI{scheme: s, host: h, userinfo: nil, query: nil, fragment: nil}}
      when s in ["http", "https"] and is_binary(h) and h != "" and byte_size(url) <= 2048 ->
        []

      {:ok, %URI{userinfo: u}} when is_binary(u) ->
        [{field, "must not carry credentials: use api_key"}]

      _ ->
        [
          {field,
           "must be an http(s) URL with a host, no query or fragment (replace any <placeholder>)"}
        ]
    end
  end

  defp header_errors(field, headers) when is_map(headers) and map_size(headers) <= 32 do
    Enum.flat_map(headers, fn {k, v} ->
      cond do
        not (is_binary(k) and Regex.match?(~r/\A[A-Za-z0-9!#$%&'*+.^_`|~-]{1,128}\z/, k)) ->
          [{field, "#{inspect(k)} is not a header name"}]

        String.downcase(k) in @reserved_headers ->
          [{field, "#{k} is set by Ket"}]

        not (is_binary(v) and byte_size(v) <= 4096 and
                 not String.contains?(v, ["\r", "\n", <<0>>])) ->
          [{field, "#{k}: a value is text up to 4096 bytes without line breaks"}]

        true ->
          []
      end
    end)
  end

  defp header_errors(field, _), do: [{field, "must be an object of at most 32 string headers"}]

  defp settings_errors(field, settings) when is_map(settings) do
    Enum.flat_map(settings, fn {k, v} ->
      case {Map.get(@settings, k), v} do
        {nil, _} -> [{field, "unknown setting #{inspect(k)}"}]
        # appended to base_url: a path only, else `@host` or `?` would send the key elsewhere
        {:string, v} when k == "probe_path" -> probe_path_errors(field, v)
        {:string, v} when k == "image_route" and v in ["images", "chat"] -> []
        {:string, _} when k == "image_route" -> [{field, "image_route is images or chat"}]
        {:string, v} when is_binary(v) and byte_size(v) <= 200 -> []
        {:boolean, v} when is_boolean(v) -> []
        {:integer, v} when k == "stream_batch_ms" and is_integer(v) and v in 1..250 -> []
        {:integer, v} when k == "cache_min_tokens" and is_integer(v) and v in 0..1_000_000 -> []
        {:prefixes, v} when is_list(v) -> prefix_errors(field, k, v)
        {:prices, v} when is_map(v) -> Ket.AI.Cost.price_errors(field, v)
        _ -> [{field, "invalid value of #{k}"}]
      end
    end)
  end

  defp settings_errors(field, _), do: [{field, "must be an object"}]

  defp probe_path_errors(field, v) do
    if is_binary(v) and byte_size(v) <= 200 and (v == "" or v =~ ~r/\A\/[^?#@\s]*\z/),
      do: [],
      else: [{field, "probe_path is empty or a path starting with / (no ?, #, @ or spaces)"}]
  end

  defp prefix_errors(field, k, list) do
    if length(list) <= 100 and Enum.all?(list, &(is_binary(&1) and byte_size(&1) in 1..200)),
      do: [],
      else: [{field, "#{k}: at most 100 model id prefixes"}]
  end
end
