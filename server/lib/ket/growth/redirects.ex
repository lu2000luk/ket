defmodule Ket.Growth.Redirects do
  @moduledoc """
  The redirect of a tracked link (`/l/<slug>`) or a referral code (`/r/<code>`), shared by Ket's own edge
  (`KetWeb.Edge.Redirect`) and the `redirects.resolve` Op a self-hosted redirector calls (05 §14.2):
  `resolve/2` finds the live target and its click event, `click/2` records the click for a cookieless daily
  visitor id (`Ket.Compliance.Cookieless`: IP, user agent and host, never stored raw).

  An environment may host the redirector itself: `settings.links_base_url` / `settings.referrals_base_url` (the
  `links.settings_update` Op) make `short_url/3` show `<base>/<slug>` and `<base>/<code>` instead of Ket's URL.

  `click/2` applies the env's click filters (`Ket.Growth.ClickFilters`, setting `link_filters`) unless the link
  turned them off: a filtered visit still redirects, and is recorded as `$link_click_filtered` /
  `$referral_click_filtered` with `filter_type`, `filter_value` and `filter_preset` instead of the click. The compiled
  filters are cached per env and node with the redirects (`Ket.Growth.cached/3`, dropped by `forget(env_id)`).
  """
  alias Ket.Compliance.Cookieless
  alias Ket.Error
  alias Ket.Growth
  alias Ket.Growth.{ClickFilters, Links, Referrals}

  @type kind :: :link | :referral
  @type hit :: %{
          kind: kind(),
          location: String.t(),
          env_id: String.t(),
          event: String.t(),
          properties: map(),
          click_filters: boolean()
        }

  @bases %{link: "links_base_url", referral: "referrals_base_url"}
  @filter_keys Map.new(
                 ~w(ua_block ua_allow ip_block ip_allow presets_block presets_allow)a,
                 &{Atom.to_string(&1), &1}
               )

  @doc "The live target of a link slug or referral code: `{:ok, hit}`, or `:error` (unknown, paused, archived, expired)."
  @spec resolve(kind(), String.t()) :: {:ok, hit()} | :error
  def resolve(:link, slug) do
    with {:ok, l} <- Links.resolve(slug) do
      utm = Map.new(l.utm, fn {k, v} -> {"utm_" <> k, v} end)

      {:ok,
       %{
         kind: :link,
         location: l.location,
         env_id: l.env_id,
         event: "$link_click",
         properties: Map.merge(utm, %{"link" => l.link, "slug" => l.slug}),
         click_filters: Map.get(l, :click_filters, true)
       }}
    end
  end

  def resolve(:referral, code) do
    with {:ok, r} <- Referrals.resolve(code) do
      {:ok,
       %{
         kind: :referral,
         location: r.location,
         env_id: r.env_id,
         event: "$referral_click",
         properties: %{
           "code" => String.upcase(code),
           "program" => r.program,
           "referrer_usr" => r.referrer
         },
         click_filters: true
       }}
    end
  end

  @doc """
  Records `hit`'s click (`$link_click` / `$referral_click`, with `$referrer` when given) for the visitor
  `%{ip, user_agent, host, referrer}` (all but `ip` may be nil or empty): `:ok`, or `{:filtered, rule}` when a click
  filter matched (then `<event>_filtered` is recorded instead). Never raises: a lost click must not fail a redirect.
  """
  @spec click(hit(), map()) :: :ok | {:filtered, ClickFilters.rule()} | {:error, term()}
  def click(hit, visitor) do
    ip = visitor.ip
    verdict = verdict(hit, visitor.user_agent, ip)

    with {:ok, anon} <-
           Cookieless.anonymous_id(hit.env_id, ip, visitor.user_agent || "", visitor.host || "") do
      r = visitor[:referrer]
      props = if r in [nil, ""], do: hit.properties, else: Map.put(hit.properties, "$referrer", r)

      {event, props, result} =
        case verdict do
          {:filtered, rule} ->
            {hit.event <> "_filtered", Map.merge(props, filter_props(rule)), verdict}

          _ ->
            {hit.event, props, :ok}
        end

      ev = %{"event" => event, "anonymous_id" => anon, "properties" => props}
      with :ok <- Growth.emit(hit.env_id, ev, ip: ip), do: result
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp verdict(%{click_filters: false}, _ua, _ip), do: {:count, nil}
  defp verdict(hit, ua, ip), do: ClickFilters.check(filters(hit.env_id), ua, ip)

  defp filter_props(rule) do
    %{"filter_type" => rule.type, "filter_value" => rule.value, "filter_preset" => rule.preset}
    |> Map.reject(fn {_, v} -> v in [nil, ""] end)
  end

  @doc "The env's compiled click filters, cached per node (`Ket.Growth.forget(env_id)` drops them on every node)."
  @spec filters(String.t()) :: ClickFilters.compiled()
  def filters(env_id) do
    Growth.cached({:filters, env_id}, fn _ -> env_id end, fn ->
      case Ket.Tenancy.get_environment(env_id) do
        nil -> :none
        env -> env.settings |> ClickFilters.get() |> ClickFilters.compile()
      end
    end)
  end

  @doc """
  The public URL of a link slug (`:link`) or referral code (`:referral`) in an env with `settings`: `<base>/<key>`
  when the env hosts its own redirector, else `<KET_PUBLIC_URL>/l/<slug>` or `/r/<code>`.
  """
  @spec short_url(map() | nil, kind(), String.t()) :: String.t()
  def short_url(settings, kind, key) do
    case (settings || %{})[@bases[kind]] do
      base when is_binary(base) and base != "" -> base <> "/" <> key
      _ -> Referrals.url(if(kind == :link, do: "/l/", else: "/r/") <> key)
    end
  end

  @doc """
  The env's redirector bases (nil = Ket's own `/l` and `/r`) and click filters as the `links.settings_*` Ops show
  them.
  """
  @spec settings(map() | nil) :: %{
          links_base_url: String.t() | nil,
          referrals_base_url: String.t() | nil,
          filters: map()
        }
  def settings(settings) do
    s = settings || %{}

    %{
      links_base_url: s["links_base_url"],
      referrals_base_url: s["referrals_base_url"],
      filters: Map.new(ClickFilters.get(s), fn {k, v} -> {Map.fetch!(@filter_keys, k), v} end)
    }
  end

  @doc """
  Validates a redirector base: an absolute http(s) URL without query or fragment, at most 512 bytes, trailing `/`
  dropped; nil or "" clears it.
  """
  @spec base(term()) :: {:ok, String.t() | nil} | {:error, Error.t()}
  def base(v) when v in [nil, ""], do: {:ok, nil}

  def base(v) when is_binary(v) and byte_size(v) <= 512 do
    case URI.new(v) do
      {:ok, %URI{scheme: s, host: h, query: nil, fragment: nil, userinfo: nil}}
      when s in ["http", "https"] and is_binary(h) and h != "" ->
        {:ok, String.trim_trailing(v, "/")}

      _ ->
        bad_base()
    end
  end

  def base(_), do: bad_base()

  defp bad_base,
    do:
      {:error,
       Error.new(:invalid_input, "a base URL is an http(s) URL without query or fragment")}
end
