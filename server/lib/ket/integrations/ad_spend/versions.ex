defmodule Ket.Integrations.AdSpend.Versions do
  @moduledoc """
  The API versions of the ad spend kinds as data (22 §9.9, R-41b): per kind the `supported` versions, the
  `default` a new source pins, and the known `sunsets`. A source keeps its `api_version`; 30 days before its sunset
  it turns `degraded` and `ad_spend.api_version_sunsetting` fires (`Ket.AdSpend.check_versions/1`), and a version
  no longer `supported` (a Ket release dropped it) is repinned to the default by the daily job, recorded as a
  `repin` run of the source.

  Values from the PostHog source pins of 2026-12-04 (**[verify]** against each vendor's schedule before a
  release). LinkedIn's monthly `LinkedIn-Version` values end about a year after release: their sunset is the first
  of the same month a year later unless listed. `config :ket, #{inspect(__MODULE__)}, %{kind => %{...}}` replaces a
  kind's entry (tests pin fixture sunsets).
  """

  @versions %{
    "google_ads" => %{
      supported: ["v23", "v24", "v25"],
      default: "v25",
      sunsets: %{"v23" => ~D[2027-02-01]}
    },
    "meta_ads" => %{
      supported: ["v25.0", "v26.0"],
      default: "v26.0",
      sunsets: %{"v25.0" => ~D[2028-07-29]}
    },
    "linkedin_ads" => %{
      supported: ["202606", "202607", "202608", "202609", "202610"],
      default: "202610",
      sunsets: %{}
    }
  }

  @warn_days 30

  @doc "Days before a sunset that a source turns degraded."
  @spec warn_days() :: pos_integer()
  def warn_days, do: @warn_days

  @doc "The kinds with pinned versions."
  @spec kinds() :: [String.t()]
  def kinds, do: Map.keys(all())

  @doc "Every kind's entry (`supported`, `default`, `sunsets`)."
  @spec all() :: %{String.t() => map()}
  def all, do: Map.merge(@versions, Application.get_env(:ket, __MODULE__, %{}))

  @doc "One kind's entry, or nil."
  @spec get(String.t()) :: map() | nil
  def get(kind), do: all()[kind]

  @doc "The version a new source of `kind` pins."
  @spec default(String.t()) :: String.t() | nil
  def default(kind), do: get(kind)[:default]

  @doc "Whether `version` is supported for `kind`."
  @spec supported?(String.t(), String.t() | nil) :: boolean()
  def supported?(kind, version), do: version in (get(kind)[:supported] || [])

  @doc "The sunset date of `version` (listed, or a LinkedIn month plus a year), or nil when none is known."
  @spec sunset(String.t(), String.t() | nil) :: Date.t() | nil
  def sunset(kind, version) do
    case get(kind) do
      nil -> nil
      e -> Map.get(e.sunsets, version) || derived(kind, version)
    end
  end

  defp derived("linkedin_ads", <<y::binary-size(4), m::binary-size(2)>>) do
    with {year, ""} <- Integer.parse(y),
         {month, ""} <- Integer.parse(m),
         {:ok, d} <- Date.new(year + 1, month, 1) do
      d
    else
      _ -> nil
    end
  end

  defp derived(_kind, _version), do: nil

  @doc "Whether `version` ends within #{@warn_days} days of `today` (or has ended)."
  @spec sunsetting?(String.t(), String.t() | nil, Date.t()) :: boolean()
  def sunsetting?(kind, version, today) do
    case sunset(kind, version) do
      nil -> false
      d -> Date.diff(d, today) <= @warn_days
    end
  end

  @doc "The JSON shape of one kind's versions: each supported version with its sunset, and the default."
  @spec describe(String.t()) :: map() | nil
  def describe(kind) do
    case get(kind) do
      nil ->
        nil

      e ->
        %{
          kind: kind,
          default: e.default,
          versions: for(v <- e.supported, do: %{version: v, sunset: sunset(kind, v)})
        }
    end
  end
end
