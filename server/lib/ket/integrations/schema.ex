defmodule Ket.Integrations.Schema do
  @moduledoc """
  The JSON Schema subset kinds describe their settings with (`Ket.Integrations.Kind.config_schema/0`), and its
  validator. A schema is an object: `properties` (name → property), `required` and `x-groups` (optional, display
  only). Properties: `type` `string` (`enum`, `minLength`, `maxLength`, `pattern`, `format` `uri` | `email`),
  `integer` / `number` (`minimum`, `maximum`), `boolean`, `array` (`items` of one of these, `minItems`,
  `maxItems`) or `object` (`additionalProperties` a string property: headers and other string maps; `maxProperties`,
  default 64), plus `title`, `description`, `default`, `examples`, `writeOnly` (a credential) and `x-open` (display
  only: an optional setting the create form shows at once). Unknown keys are refused.
  """

  @max_object 64

  @doc "The names of the credential (`writeOnly`) properties."
  @spec secret_keys(map()) :: [String.t()]
  def secret_keys(schema),
    do: for({k, %{"writeOnly" => true}} <- schema["properties"] || %{}, do: k)

  @doc "The names of the non-secret properties."
  @spec config_keys(map()) :: [String.t()]
  def config_keys(schema), do: Map.keys(schema["properties"] || %{}) -- secret_keys(schema)

  @doc """
  Checks `config` and `credentials` against `schema`: each key on its side (a credential in `config` or the reverse
  is an error, so secrets never land in plaintext), its value, and the `required` keys over both. `partial: true`
  skips `required` (an env override holds only what differs). `:ok` or `{:error, [%{path, message}]}`.
  """
  @spec validate(map(), map(), map(), keyword()) :: :ok | {:error, [map()]}
  def validate(schema, config, credentials, opts \\ []) do
    props = schema["properties"] || %{}
    secrets = secret_keys(schema)

    errors =
      side(config, props, secrets, "config", false) ++
        side(credentials, props, secrets, "credentials", true) ++
        if(opts[:partial], do: [], else: missing(schema, config, credentials))

    if errors == [], do: :ok, else: {:error, errors}
  end

  defp side(values, props, secrets, path, secret?) do
    Enum.flat_map(values, fn {k, v} ->
      p = "#{path}.#{k}"
      secret_key? = k in secrets

      cond do
        not Map.has_key?(props, k) -> [err(p, "unknown setting")]
        secret_key? and not secret? -> [err(p, "is a credential; send it in credentials")]
        secret? and not secret_key? -> [err(p, "is not a credential; send it in config")]
        # nil clears an optional value
        is_nil(v) -> []
        true -> value(props[k], v, p)
      end
    end)
  end

  defp missing(schema, config, credentials) do
    for k <- schema["required"] || [],
        blank?(Map.get(config, k)) and blank?(Map.get(credentials, k)),
        do: err(k, "is required")
  end

  defp blank?(v), do: v in [nil, "", []]

  @doc false
  # one value against one property schema
  def value(%{"type" => "string"} = s, v, p) when is_binary(v), do: string(s, v, p)
  def value(%{"type" => "boolean"}, v, _p) when is_boolean(v), do: []

  def value(%{"type" => "integer"} = s, v, p) when is_integer(v), do: number(s, v, p)

  def value(%{"type" => "number"} = s, v, p) when is_number(v), do: number(s, v, p)

  def value(%{"type" => "array"} = s, v, p) when is_list(v) do
    count(s, length(v), p) ++
      (v
       |> Enum.with_index()
       |> Enum.flat_map(fn {x, i} -> value(s["items"], x, "#{p}[#{i}]") end))
  end

  def value(%{"type" => "object", "properties" => props} = s, v, p) when is_map(v) do
    missing = for k <- s["required"] || [], blank?(v[k]), do: err("#{p}.#{k}", "is required")

    missing ++
      Enum.flat_map(v, fn {k, x} ->
        cond do
          not is_map_key(props, k) -> [err("#{p}.#{k}", "unknown setting")]
          is_nil(x) -> []
          true -> value(props[k], x, "#{p}.#{k}")
        end
      end)
  end

  def value(%{"type" => "object"} = s, v, p) when is_map(v) do
    max = s["maxProperties"] || @max_object

    if map_size(v) > max,
      do: [err(p, "at most #{max} entries")],
      else: Enum.flat_map(v, fn {k, x} -> value(s["additionalProperties"], x, "#{p}.#{k}") end)
  end

  def value(%{"type" => t}, _v, p), do: [err(p, "must be #{article(t)}")]
  def value(_s, _v, _p), do: []

  defp article("integer"), do: "an integer"
  defp article("object"), do: "an object"
  defp article("array"), do: "an array"
  defp article(t), do: "a #{t}"

  # a secret ref stands for any string value; the resolved value is not checked here
  defp string(_s, "https://ket-secret.invalid/" <> _, _p), do: []

  defp string(s, v, p) do
    checks = [
      enum(s["enum"], v),
      pattern(s["pattern"], v),
      format(s["format"], v) | lengths(s, String.length(v))
    ]

    for m <- checks, is_binary(m), do: err(p, m)
  end

  defp enum(nil, _v), do: nil

  defp enum(values, v),
    do: if(v in values, do: nil, else: "must be one of #{Enum.join(values, ", ")}")

  defp pattern(nil, _v), do: nil

  # sobelow_skip ["DOS.Regex"]
  # the pattern comes from a kind's compiled schema (Ket code), not from the request
  defp pattern(re, v),
    do: if(Regex.match?(Regex.compile!(re), v), do: nil, else: "has the wrong format")

  defp lengths(s, len),
    do: [
      s["minLength"] && len < s["minLength"] && "at least #{s["minLength"]} characters",
      s["maxLength"] && len > s["maxLength"] && "at most #{s["maxLength"]} characters"
    ]

  defp format("uri", v) do
    case URI.parse(v) do
      %URI{scheme: s, host: h} when s in ["http", "https"] and is_binary(h) and h != "" -> nil
      _ -> "must be an http(s) URL"
    end
  end

  defp format("email", v),
    do: if(Regex.match?(~r/\A[^@\s]+@[^@\s]+\z/, v), do: nil, else: "must be an email address")

  defp format(_f, _v), do: nil

  defp number(s, v, p) do
    cond do
      s["minimum"] && v < s["minimum"] -> [err(p, "must be at least #{s["minimum"]}")]
      s["maximum"] && v > s["maximum"] -> [err(p, "must be at most #{s["maximum"]}")]
      true -> []
    end
  end

  defp count(s, n, p) do
    cond do
      s["minItems"] && n < s["minItems"] -> [err(p, "needs at least #{s["minItems"]} items")]
      s["maxItems"] && n > s["maxItems"] -> [err(p, "takes at most #{s["maxItems"]} items")]
      true -> []
    end
  end

  defp err(path, message), do: %{path: path, message: message}
end
