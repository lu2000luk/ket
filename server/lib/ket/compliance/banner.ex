defmodule Ket.Compliance.Banner do
  @moduledoc """
  The cookie banner's per-env config (06 §5.3.5) and the SDK bootstrap answer (`GET /f/v1/bootstrap`, 06 §5.3.1).

  Stored in `environments.settings["consent"]["banner"]` (written by `consent_configs.update`, cached with the
  consent config by `Ket.Compliance.Consent.config/1`):

    * `layout`: `bar` (default), `box` or `modal`;
    * `purposes`: the purposes the second layer lists (default analytics, marketing, personalization);
    * `texts`: locale (`en`, `pt-BR`) → text key → string, overriding the component's built-in English; keys
      `title description accept_all reject_all customize save close settings` and per purpose `<purpose>` (the
      label) and `<purpose>_description`;
    * `default_locale` (default `en`);
    * `links`: `privacy_policy`, `cookie_policy`, `imprint` (http(s) URLs);
    * `show_only_opt_in`: show the banner only where the applied mode is `opt_in` (default false: everywhere,
      as a notice with a "Reject all" under `opt_out`);
    * `policy_version`: the customer's privacy-policy version; a stored decision for another version re-prompts;
    * `reprompt_days`: a stored decision older than this re-prompts (default 365, 06 §5.3.5).

  `version` (the `banner_version` every `$consent` records) is derived from the stored config, so any change of
  texts or purposes is a new version without a manual bump.
  """

  alias Ket.Compliance.Consent
  alias Ket.Error

  @purposes ~w(analytics marketing personalization replay ai_logging)
  @layouts ~w(bar box modal)
  @links ~w(privacy_policy cookie_policy imprint)
  @text_keys ~w(title description accept_all reject_all customize save close settings) ++
               Enum.flat_map(@purposes, &[&1, &1 <> "_description"])
  @locale ~r/\A[a-z]{2,3}(-[A-Za-z0-9]{2,8}){0,2}\z/
  @max_locales 50
  @max_text 2000
  @max_url 2048

  @type t :: %{
          layout: String.t(),
          purposes: [String.t()],
          texts: %{String.t() => %{String.t() => String.t()}},
          default_locale: String.t(),
          links: %{String.t() => String.t()},
          show_only_opt_in: boolean(),
          policy_version: String.t() | nil,
          reprompt_days: pos_integer(),
          version: String.t()
        }

  @doc "The purpose names, in bit order (06 §5.3.1)."
  def purposes, do: @purposes

  @doc "The text keys a locale may set."
  def text_keys, do: @text_keys

  @doc "The config of an env without one."
  @spec default() :: t()
  def default, do: from_stored(nil)

  @doc "The effective config from the stored `banner` map (unknown or invalid values fall back to the defaults)."
  @spec from_stored(map() | nil) :: t()
  def from_stored(stored) do
    b = if is_map(stored), do: stored, else: %{}

    case validate(b) do
      {:ok, clean} -> effective(clean, b)
      {:error, _} -> effective(%{}, b)
    end
  end

  defp effective(clean, raw) do
    %{
      layout: clean["layout"] || "bar",
      purposes: clean["purposes"] || ~w(analytics marketing personalization),
      texts: clean["texts"] || %{},
      default_locale: clean["default_locale"] || "en",
      links: clean["links"] || %{},
      show_only_opt_in: clean["show_only_opt_in"] == true,
      policy_version: clean["policy_version"],
      reprompt_days: clean["reprompt_days"] || 365,
      version: version(raw)
    }
  end

  @doc "The short stable hash of a stored banner map: the `banner_version` of its decisions."
  @spec version(map()) :: String.t()
  def version(stored) do
    :crypto.hash(:sha256, :erlang.term_to_binary(canonical(stored)))
    |> binary_part(0, 6)
    |> Base.encode16(case: :lower)
  end

  defp canonical(%{} = m), do: m |> Enum.map(fn {k, v} -> {k, canonical(v)} end) |> Enum.sort()
  defp canonical(l) when is_list(l), do: Enum.map(l, &canonical/1)
  defp canonical(v), do: v

  @doc """
  Checks a banner map from `consent_configs.update` (string keys, every field optional) and returns it with only
  the known fields. Errors are `invalid_input` with one `%{path, message}` per bad field.
  """
  @spec validate(map()) :: {:ok, map()} | {:error, Error.t()}
  def validate(b) when is_map(b) do
    {clean, errors} =
      Enum.reduce(b, {%{}, []}, fn {k, v}, {acc, errs} ->
        case field(to_string(k), v) do
          {:ok, key, value} -> {Map.put(acc, key, value), errs}
          {:error, path, msg} -> {acc, [%{path: "/banner/" <> path, message: msg} | errs]}
        end
      end)

    if errors == [],
      do: {:ok, clean},
      else:
        {:error,
         Error.new(:invalid_input, "invalid banner config", %{errors: Enum.reverse(errors)})}
  end

  def validate(_), do: {:error, Error.new(:invalid_input, "banner must be an object")}

  defp field("layout", v) when v in @layouts, do: {:ok, "layout", v}
  defp field("layout", _), do: {:error, "layout", "one of #{Enum.join(@layouts, ", ")}"}

  defp field("purposes", v) when is_list(v) and v != [] do
    if Enum.all?(v, &(&1 in @purposes)),
      do: {:ok, "purposes", Enum.filter(@purposes, &(&1 in v))},
      else: {:error, "purposes", "known purposes only: #{Enum.join(@purposes, ", ")}"}
  end

  defp field("purposes", _), do: {:error, "purposes", "a non-empty list of purposes"}

  defp field("texts", %{} = v) when map_size(v) <= @max_locales do
    bad =
      Enum.find(v, fn {loc, t} ->
        not (is_binary(loc) and loc =~ @locale and is_map(t) and texts?(t))
      end)

    case bad do
      nil -> {:ok, "texts", v}
      {loc, _} -> {:error, "texts/#{loc}", "a locale tag mapping known text keys to strings"}
    end
  end

  defp field("texts", _), do: {:error, "texts", "at most #{@max_locales} locales"}

  defp field("default_locale", v) when is_binary(v) do
    if v =~ @locale,
      do: {:ok, "default_locale", v},
      else: {:error, "default_locale", "a locale tag"}
  end

  defp field("links", %{} = v) do
    case Enum.find(v, fn {k, u} -> k not in @links or not url?(u) end) do
      nil -> {:ok, "links", v}
      {k, _} -> {:error, "links/#{k}", "known links (#{Enum.join(@links, ", ")}) to http(s) URLs"}
    end
  end

  defp field("show_only_opt_in", v) when is_boolean(v), do: {:ok, "show_only_opt_in", v}

  defp field("policy_version", v) when is_binary(v) and byte_size(v) in 1..64,
    do: {:ok, "policy_version", v}

  defp field("policy_version", nil), do: {:ok, "policy_version", nil}

  defp field("reprompt_days", v) when is_integer(v) and v in 1..3650,
    do: {:ok, "reprompt_days", v}

  defp field(k, _)
       when k in ~w(links show_only_opt_in policy_version reprompt_days default_locale),
       do: {:error, k, "invalid value"}

  defp field(k, _), do: {:error, k, "unknown field"}

  defp texts?(t) do
    map_size(t) <= length(@text_keys) and
      Enum.all?(t, fn {k, s} -> k in @text_keys and is_binary(s) and byte_size(s) <= @max_text end)
  end

  defp url?(u) when is_binary(u) and byte_size(u) <= @max_url do
    case URI.parse(u) do
      %URI{scheme: s, host: h} when s in ["http", "https"] and is_binary(h) and h != "" -> true
      _ -> false
    end
  end

  defp url?(_), do: false

  @doc """
  The bootstrap answer for a client: the region, the mode that applies to it, whether the request sent GPC, and the
  banner config with `show` (false only under `show_only_opt_in` outside `opt_in`). `meta`: `region` (nil:
  unknown) and `gpc`. The mode is a client's (`key_kind: :pk`) even for a server key building an SSR bootstrap.
  """
  @spec bootstrap(map(), map()) :: map()
  def bootstrap(config, meta) do
    mode = Consent.mode(config, %{key_kind: :pk, region: meta[:region]})
    banner = Map.get(config, :banner) || default()

    %{
      consent_region: meta[:region],
      consent_mode: Atom.to_string(mode),
      gpc: meta[:gpc] == true,
      banner: Map.put(banner, :show, mode == :opt_in or not banner.show_only_opt_in)
    }
  end
end
