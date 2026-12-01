defmodule Ket.AI.ProviderRow do
  @moduledoc """
  A row of the provider registry (`ai_providers`, `prv_`, 04 §4.1, §17.1). `project_id` NULL = org-level (every
  project of the org), set = project-level (`env_id` NULL = every environment of the project). The compiled form the
  proxy uses is `Ket.AI.Provider`.
  """
  use Ket.ID.Schema, prefix: "prv"

  alias Ket.AI.{Cost, ParamCorrections}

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
    "image_route" => :string,
    # openai: which chat API goes upstream (auto: Responses for tools + reasoning on api.openai.com)
    "upstream_api" => :string,
    # openai request params (04 §5.3, `Ket.AI.ParamCorrections`): the output-cap field, params never sent, and the
    # self-heal toggles (retry a rejected param once; save what it learned)
    "max_tokens_param" => :string,
    "drop_params" => :params,
    "auto_correct_params" => :boolean,
    "save_auto_corrections" => :boolean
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
    # written by the self-heal and its undo only (`Ket.AI.ParamCorrections`), never by changeset/2
    field :param_corrections, Ket.Types.JSON, default: %{}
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
    env? = get_field(cs, :env_id) != nil

    case script_error(custom?, script?, org?, env?) do
      nil -> cs
      {field, message} -> add_error(cs, field, message)
    end
  end

  # (custom?, script?, org?, env?), first match wins
  defp script_error(true, _, true, _),
    do: {:api_type, "an org provider cannot be custom: conversion scripts are project scripts"}

  defp script_error(_, _, true, true),
    do: {:env_id, "an org provider has no environment restriction"}

  defp script_error(true, false, _, _), do: {:script_id, "is required for apiType custom"}
  defp script_error(false, true, _, _), do: {:script_id, "is only for apiType custom"}
  defp script_error(_, _, _, _), do: nil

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

  defp settings_errors(field, settings) when is_map(settings),
    do:
      Enum.flat_map(settings, fn {k, v} -> setting_errors(field, k, Map.get(@settings, k), v) end)

  defp settings_errors(field, _), do: [{field, "must be an object"}]

  # (field, key, declared type, value)
  defp setting_errors(field, k, nil, _), do: [{field, "unknown setting #{inspect(k)}"}]
  # appended to base_url: a path only, else `@host` or `?` would send the key elsewhere
  defp setting_errors(field, "probe_path", :string, v), do: probe_path_errors(field, v)
  defp setting_errors(_field, "image_route", :string, v) when v in ["images", "chat"], do: []

  defp setting_errors(field, "image_route", :string, _),
    do: [{field, "image_route is images or chat"}]

  defp setting_errors(_field, "upstream_api", :string, v) when v in ["auto", "chat", "responses"],
    do: []

  defp setting_errors(field, "upstream_api", :string, _),
    do: [{field, "upstream_api is auto, chat or responses"}]

  defp setting_errors(_field, "max_tokens_param", :string, v)
       when v in ["auto", "max_tokens", "max_completion_tokens"],
       do: []

  defp setting_errors(field, "max_tokens_param", :string, _),
    do: [{field, "max_tokens_param is auto, max_tokens or max_completion_tokens"}]

  defp setting_errors(field, "drop_params", :params, v) do
    if is_list(v) and Enum.all?(v, &(&1 in ParamCorrections.droppable())),
      do: [],
      else: [{field, "drop_params lists: #{Enum.join(ParamCorrections.droppable(), ", ")}"}]
  end

  defp setting_errors(_field, _k, :string, v) when is_binary(v) and byte_size(v) <= 200, do: []
  defp setting_errors(_field, _k, :boolean, v) when is_boolean(v), do: []

  defp setting_errors(_field, "stream_batch_ms", :integer, v) when is_integer(v) and v in 1..250,
    do: []

  defp setting_errors(_field, "cache_min_tokens", :integer, v)
       when is_integer(v) and v in 0..1_000_000,
       do: []

  defp setting_errors(field, k, :prefixes, v) when is_list(v), do: prefix_errors(field, k, v)
  defp setting_errors(field, _k, :prices, v) when is_map(v), do: Cost.price_errors(field, v)
  defp setting_errors(field, k, _type, _v), do: [{field, "invalid value of #{k}"}]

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
