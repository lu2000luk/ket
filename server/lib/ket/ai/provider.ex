defmodule Ket.AI.Provider do
  @moduledoc """
  A provider compiled for one environment (04 §4.3): the `ai_providers` row plus the decrypted `apiKey` of that
  environment (a `Ket.AI.Redacted`, never logged). Built by `Ket.AI.Providers.effective/1`; the adapters (#73) take
  it as input.

  `usable` is false when the provider cannot serve the environment: disabled, or its key secret has no value there
  (`unusable_reason`). Not an error until a target or a direct model name uses it.
  """
  alias Ket.AI.Redacted

  @enforce_keys [:id, :org_id, :owner, :slug, :api_type, :base_url]
  defstruct [
    :id,
    :org_id,
    :project_id,
    :env_id,
    :owner,
    :slug,
    :name,
    :base_url,
    :api_type,
    :script_id,
    :api_key,
    :key_fingerprint,
    :unusable_reason,
    headers: %{},
    auth: :default,
    settings: %{},
    param_corrections: %{},
    usable: true
  ]

  @type t :: %__MODULE__{
          id: String.t(),
          org_id: String.t(),
          project_id: String.t() | nil,
          env_id: String.t() | nil,
          owner: :org | :project,
          slug: String.t(),
          name: String.t(),
          base_url: String.t(),
          api_type: :openrouter | :anthropic | :google | :openai | :custom,
          script_id: String.t() | nil,
          api_key: Redacted.t() | nil,
          key_fingerprint: String.t() | nil,
          headers: %{String.t() => String.t()},
          auth: :default | :none,
          settings: map(),
          param_corrections: map(),
          usable: boolean(),
          unusable_reason: String.t() | nil
        }

  @default_anthropic_version "2023-06-01"

  @doc """
  The upstream request headers for `provider` (04 §4.1): the apiType's default auth header (unless `auth: :none` or
  there is no key), then the static `headers` with `{{apiKey}}` replaced by the key. Header names are lowercased;
  a static header replaces a default one of the same name.
  """
  @spec headers(t()) :: [{String.t(), String.t()}]
  def headers(%__MODULE__{} = p) do
    key = Redacted.value(p.api_key)
    defaults = if p.auth == :none, do: version_header(p), else: default_auth(p, key)
    static = Enum.map(p.headers, fn {k, v} -> {String.downcase(k), substitute(v, key)} end)
    names = MapSet.new(static, &elem(&1, 0))
    Enum.reject(defaults, fn {k, _} -> MapSet.member?(names, k) end) ++ static
  end

  defp default_auth(p, nil), do: version_header(p)

  defp default_auth(%{api_type: t}, key) when t in [:openai, :openrouter],
    do: [{"authorization", "Bearer " <> key}]

  defp default_auth(%{api_type: :anthropic} = p, key),
    do: [{"x-api-key", key} | version_header(p)]

  defp default_auth(%{api_type: :google}, key), do: [{"x-goog-api-key", key}]
  # a custom provider's script (or its `headers`) owns auth
  defp default_auth(%{api_type: :custom}, _key), do: []

  defp version_header(%{api_type: :anthropic, settings: s}),
    do: [{"anthropic-version", Map.get(s, "api_version") || @default_anthropic_version}]

  defp version_header(_), do: []

  defp substitute(value, key), do: String.replace(value, "{{apiKey}}", key || "")

  @doc """
  The cheap authenticated GET used by `ai_providers.test` and half-open probes (04 §4.2 `health_probe/1`), relative
  to `base_url`; `settings.probe_path` overrides it. openai: `/models`; openrouter: `/key` (the models list is
  public, so it would not check the key); anthropic: `/v1/models`; google: `/v1beta/models`; custom: the base URL.
  """
  @spec probe_path(t()) :: String.t()
  def probe_path(%__MODULE__{settings: %{"probe_path" => path}}) when is_binary(path), do: path
  def probe_path(%__MODULE__{api_type: :openai}), do: "/models"
  def probe_path(%__MODULE__{api_type: :openrouter}), do: "/key"
  def probe_path(%__MODULE__{api_type: :anthropic}), do: "/v1/models"
  def probe_path(%__MODULE__{api_type: :google}), do: "/v1beta/models"
  def probe_path(%__MODULE__{api_type: :custom}), do: ""
end
