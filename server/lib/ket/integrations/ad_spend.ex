defmodule Ket.Integrations.AdSpend do
  @moduledoc """
  The ad spend integration kinds (22 §9.2, R-41/R-41b): `google_ads`, `meta_ads` and `linkedin_ads`, capability
  `ad_spend`. An install holds the owner's own developer app and tokens (the vault); spend sources
  (`Ket.AdSpend`) pick an install and accounts, and each sync calls the kind's `fetch/3` for one account and date
  window. Kinds implement this behaviour next to `Ket.Integrations.Kind`:

    * `accounts/2`: the accounts the token reaches (`%{id, name, currency, timezone}`), also the kind's `test/2`;
    * `fetch/3`: one account's daily rows of `%{account, from, to, level, api_version, conversions}` as
      `{:ok, rows, stats}`: rows are string maps with `date`, `account_id`, `campaign_id`, `campaign_name`,
      `ad_group_id`, `ad_group_name`, `ad_id`, `currency`, `spend_micros`, `impressions`, `clicks`,
      `platform_conversions`, `platform_conversion_value_micros` (money in the account currency); a partial
      answer is an error, never a short row set (a restated window would lose rows);
    * optional `oauth_url/3`, `oauth_exchange/3` (the code flow with the owner's app, `oauth_start/4` and
      `oauth_finish/3`) and `refresh/2` (the daily token job: Meta's `fb_exchange_token` in the last 7 days of a
      long-lived token, LinkedIn's refresh-token expiry warning).

  HTTP goes through `Ket.Egress` (`request/6`): JSON, retries with backoff on 429 and 5xx (`Retry-After`
  honoured), error messages with the vendor's text. `config :ket, #{inspect(__MODULE__)}, base_urls: %{service =>
  url}, allow_hosts: [...], max_wait_ms: n, poll_ms: n` points the kinds at a fake (`Ket.Test.FakeAds`).
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.{Actor, Error, Repo, Webhooks}
  alias Ket.Integrations
  alias Ket.Integrations.Integration
  alias Ket.Integrations.Kinds.AdSpend.{Google, LinkedIn, Meta}

  @type install :: Ket.Integrations.Kind.install()

  @callback accounts(install(), keyword()) :: {:ok, [map()]} | {:error, String.t()}
  @callback fetch(install(), map(), keyword()) :: {:ok, [map()], map()} | {:error, String.t()}
  @callback oauth_url(install(), String.t(), String.t()) ::
              {:ok, String.t()} | {:error, String.t()}
  @callback oauth_exchange(install(), String.t(), String.t()) ::
              {:ok, map(), map()} | {:error, String.t()}
  @callback refresh(install(), keyword()) :: {:ok, map(), map()} | :skip | {:error, String.t()}
  @optional_callbacks oauth_url: 3, oauth_exchange: 3, refresh: 2

  @kinds %{"google_ads" => Google, "meta_ads" => Meta, "linkedin_ads" => LinkedIn}
  @capability "ad_spend"
  @state_salt "ket-integration-oauth"
  @state_ttl_s 900

  @base %{
    "google_ads" => "https://googleads.googleapis.com",
    "google_oauth" => "https://oauth2.googleapis.com",
    "google_dialog" => "https://accounts.google.com",
    "meta_ads" => "https://graph.facebook.com",
    "meta_dialog" => "https://www.facebook.com",
    "linkedin_ads" => "https://api.linkedin.com",
    "linkedin_oauth" => "https://www.linkedin.com"
  }

  @doc "The ad spend kinds (`google_ads`, `meta_ads`, `linkedin_ads`)."
  @spec kinds() :: [String.t()]
  def kinds, do: Map.keys(@kinds)

  @doc "The module of ad spend kind `kind`, or nil."
  @spec module(String.t()) :: module() | nil
  def module(kind), do: @kinds[kind]

  @doc "The capability an install must provide to feed a spend source."
  def capability, do: @capability

  # --- installs ---------------------------------------------------------------------------------------------------

  @doc """
  The install `ref` (id or name) a spend source in `target`'s environment uses, resolved (env override merged,
  secret refs opened): an ad spend kind that provides `ad_spend`, else `invalid_input`.
  """
  @spec resolve(Integrations.target(), String.t()) :: {:ok, install()} | {:error, Error.t()}
  def resolve(target, ref) do
    with {:ok, i} <- Integrations.get(target, ref),
         :ok <- ad_install(i),
         do: Integrations.resolved(i, Map.get(target, :env_id))
  end

  defp ad_install(%Integration{kind: kind, provides: provides}) do
    cond do
      not Map.has_key?(@kinds, kind) ->
        {:error,
         Error.new(:invalid_input, "#{kind} is not an ad spend kind", %{reason: "not_ad_spend"})}

      @capability not in provides ->
        {:error,
         Error.new(:invalid_input, "the install does not provide ad_spend", %{
           reason: "unsupported_capability"
         })}

      true ->
        :ok
    end
  end

  @doc "The accounts `inst` reaches (the kind's `accounts/2`), errors masked."
  @spec accounts(install(), keyword()) :: {:ok, [map()]} | {:error, String.t()}
  def accounts(inst, opts \\ []),
    do: Integrations.guarded(inst, fn -> @kinds[inst.kind].accounts(inst, opts) end)

  @doc "One account's spend rows for a window (the kind's `fetch/3`), errors masked."
  @spec fetch(install(), map(), keyword()) :: {:ok, [map()], map()} | {:error, String.t()}
  def fetch(inst, req, opts \\ []),
    do: Integrations.guarded(inst, fn -> @kinds[inst.kind].fetch(inst, req, opts) end)

  # --- OAuth with the owner's app -----------------------------------------------------------------------------------

  @doc """
  The authorization URL of install `ref` (a kind with `oauth_url/3`): the owner opens it, the vendor redirects to
  `redirect_uri` with `code` and `state`, and `oauth_finish/3` stores the tokens. `state` is signed (15 min).
  """
  @spec oauth_start(Integrations.target(), String.t(), String.t()) ::
          {:ok, map()} | {:error, Error.t()}
  def oauth_start(target, ref, redirect_uri) do
    with {:ok, i} <- Integrations.get(target, ref),
         {:ok, mod} <- oauth_module(i),
         {:ok, inst} <- Integrations.resolved(i, Map.get(target, :env_id) || i.env_id),
         state = sign_state(%{"i" => i.id, "r" => redirect_uri}),
         {:ok, url} <- kind_call(inst, fn -> mod.oauth_url(inst, redirect_uri, state) end) do
      {:ok, %{url: url, state: state, integration_id: i.id}}
    end
  end

  @doc """
  Exchanges the vendor's `code` for tokens and stores them on the install named in `state` (which must be visible
  from `target`): credentials merged, the token expiry in the install's cursor, status `ok`.
  """
  @spec oauth_finish(Integrations.target(), String.t(), String.t()) ::
          {:ok, map()} | {:error, Error.t()}
  def oauth_finish(target, state, code) do
    with {:ok, %{"i" => id, "r" => redirect}} <- verify_state(state),
         {:ok, i} <- Integrations.get(target, id),
         {:ok, mod} <- oauth_module(i),
         {:ok, inst} <- Integrations.resolved(i, Map.get(target, :env_id) || i.env_id),
         {:ok, {creds, meta}} <-
           kind_call(inst, fn -> pair(mod.oauth_exchange(inst, code, redirect)) end),
         {:ok, i} <- store_tokens(i, creds, meta) do
      {:ok, %{integration_id: i.id, token_expires_at: i.cursor["token_expires_at"]}}
    end
  end

  defp pair({:ok, creds, meta}), do: {:ok, {creds, meta}}
  defp pair(other), do: other

  defp oauth_module(%Integration{kind: kind}) do
    mod = @kinds[kind]

    if mod && exports?(mod, :oauth_url, 3),
      do: {:ok, mod},
      else:
        {:error,
         Error.new(:invalid_input, "#{kind} integrations have no OAuth flow", %{
           reason: "no_oauth"
         })}
  end

  defp exports?(mod, fun, arity),
    do: Code.ensure_loaded?(mod) and function_exported?(mod, fun, arity)

  defp kind_call(inst, fun) do
    case Integrations.guarded(inst, fun) do
      {:ok, v} -> {:ok, v}
      {:error, msg} -> {:error, Error.new(:connector_error, msg)}
    end
  end

  defp store_tokens(i, creds, meta) do
    target = %{org_id: i.org_id, project_id: i.project_id, env_id: i.env_id}

    with {:ok, i, _changes} <- Integrations.update(target, i.id, %{credentials: creds}) do
      Integrations.put_cursor(i, Map.merge(i.cursor || %{}, meta), :ok, nil)
    end
  end

  defp state_secret,
    do: Application.get_env(:ket, :boot, [])[:secret_key_base] || "ket-dev-oauth-state-secret"

  defp sign_state(claims), do: Plug.Crypto.sign(state_secret(), @state_salt, claims)

  defp verify_state(state) when is_binary(state) do
    case Plug.Crypto.verify(state_secret(), @state_salt, state, max_age: @state_ttl_s) do
      {:ok, %{} = claims} -> {:ok, claims}
      _ -> {:error, Error.new(:invalid_input, "the OAuth state is invalid or expired")}
    end
  end

  defp verify_state(_), do: {:error, Error.new(:invalid_input, "state is required")}

  # --- daily token refresh ------------------------------------------------------------------------------------------

  @doc """
  The daily token job (22 §9.2): every enabled ad spend install whose kind has `refresh/2` refreshes or warns.
  New credentials and the expiry are stored; a failure turns the install `degraded` and sends the org webhook
  event `ad_spend.token_refresh_failed`. Returns `%{refreshed, failed, skipped}`.
  """
  @spec refresh_tokens(DateTime.t()) :: map()
  def refresh_tokens(now \\ DateTime.utc_now()) do
    from(i in Integration,
      where: i.kind in ^kinds() and i.enabled and is_nil(i.deleted_at),
      order_by: i.id
    )
    |> Repo.all()
    |> Enum.reduce(%{refreshed: 0, failed: 0, skipped: 0}, fn i, acc ->
      key = refresh_one(i, now)
      Map.update!(acc, key, &(&1 + 1))
    end)
  end

  defp refresh_one(i, now) do
    mod = @kinds[i.kind]

    with true <- exports?(mod, :refresh, 2),
         {:ok, inst} <- Integrations.resolved(i, i.env_id) do
      refreshed(i, Integrations.guarded(inst, fn -> mod.refresh(inst, now: now) end))
    else
      _ -> :skipped
    end
  end

  defp refreshed(_i, :skip), do: :skipped

  defp refreshed(i, {:ok, creds, meta}) do
    store_tokens(i, creds, meta)
    :refreshed
  end

  defp refreshed(i, {:error, msg}) do
    refresh_failed(i, msg)
    :failed
  end

  defp refresh_failed(i, msg) do
    Logger.warning("ad spend integration #{i.id}: token refresh failed")
    {:ok, i} = Integrations.put_cursor(i, i.cursor || %{}, :degraded, msg)

    Webhooks.enqueue_org(
      "ad_spend.token_refresh_failed",
      i.org_id,
      %Actor{kind: :system, id: "system"},
      %{
        integration_id: i.id,
        name: i.name,
        kind: i.kind,
        project_id: i.project_id,
        env_id: i.env_id,
        token_expires_at: i.cursor["token_expires_at"],
        error: msg
      }
    )
  end

  # --- HTTP for the kinds -------------------------------------------------------------------------------------------

  @doc "The base URL of `service` (`google_ads`, `google_oauth`, `meta_ads`, `linkedin_ads`, ...)."
  @spec base(String.t()) :: String.t()
  def base(service), do: (config()[:base_urls] || %{})[service] || Map.fetch!(@base, service)

  @doc "Milliseconds between async report polls (default 2000)."
  def poll_ms, do: Keyword.get(config(), :poll_ms, 2000)

  @doc "Sleeps `ms`, at most `max_wait_ms` (default 60 s; tests set 0)."
  def wait(ms) when is_integer(ms) and ms > 0,
    do: Process.sleep(min(ms, Keyword.get(config(), :max_wait_ms, 60_000)))

  def wait(_ms), do: :ok

  defp config, do: Application.get_env(:ket, __MODULE__, [])

  @doc """
  One HTTP call with retries (3 tries on 429 and 5xx, backoff 1 s, 2 s or the `Retry-After`): `{:ok, %{status,
  headers, body}}` with `body` decoded when it is JSON (2xx only), or `{:error, message}` (a non-2xx answer with
  the vendor's message). Opts: `form:` (a map sent as `application/x-www-form-urlencoded`), `json:` (a JSON body),
  `query:` (a map appended to the URL), `tries:`, `body:` (a raw body, sent as is), `allow_hosts:` (the egress
  exemptions, default this module's config; `Ket.Integrations.Forms` passes its own), `allow_private:` (default false;
  for a host an admin entered), `accept:` (default JSON).
  """
  @spec request(String.t(), String.t(), [{String.t(), String.t()}], keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def request(method, url, headers, opts \\ []) do
    {body, headers} = body(opts, headers)
    headers = [{"accept", opts[:accept] || "application/json"} | headers]
    url = with_query(url, opts[:query])
    allow = Keyword.get(opts, :allow_hosts, Keyword.get(config(), :allow_hosts, []))
    guard = [allow_hosts: allow, allow_private: Keyword.get(opts, :allow_private, false)]
    attempt({method, url, headers, body, guard}, Keyword.get(opts, :tries, 3), 0)
  end

  defp body(opts, headers) do
    cond do
      opts[:json] != nil ->
        {Jason.encode!(opts[:json]), [{"content-type", "application/json"} | headers]}

      opts[:form] != nil ->
        {URI.encode_query(opts[:form]),
         [{"content-type", "application/x-www-form-urlencoded"} | headers]}

      opts[:body] != nil ->
        {opts[:body], headers}

      true ->
        {"", headers}
    end
  end

  defp with_query(url, nil), do: url
  defp with_query(url, q) when q == %{}, do: url

  defp with_query(url, q) do
    sep = if String.contains?(url, "?"), do: "&", else: "?"
    url <> sep <> URI.encode_query(q)
  end

  defp attempt({method, url, headers, body, guard} = req, tries, n) do
    egress = [timeout: 60_000, max_body: 64 * 1_048_576, overflow: :error] ++ guard

    res =
      Ket.Egress.request(method, url, headers, body, egress)

    case retry_wait(res, n, tries) do
      nil ->
        result(res)

      ms ->
        wait(ms)
        attempt(req, tries, n + 1)
    end
  end

  # ms to wait before retrying a 429, a 5xx or a dropped connection; nil when it is final
  defp retry_wait(_res, n, tries) when n + 1 >= tries, do: nil

  defp retry_wait({:ok, %{status: s} = r}, n, _tries) when s == 429 or s >= 500,
    do: retry_after(r.headers) || 1000 * Integer.pow(2, n)

  defp retry_wait({:error, reason}, n, _tries) when reason in [:timeout, :closed],
    do: 1000 * Integer.pow(2, n)

  defp retry_wait(_res, _n, _tries), do: nil

  defp result({:ok, %{status: s} = r}) when s in 200..299, do: {:ok, %{r | body: decode(r.body)}}
  defp result({:ok, %{status: s} = r}), do: {:error, "HTTP #{s}: #{message(r.body)}"}
  defp result({:error, reason}), do: {:error, "request failed: #{inspect(reason)}"}

  defp retry_after(headers) do
    with {_, v} <- List.keyfind(headers, "retry-after", 0),
         {s, _} <- Integer.parse(v) do
      s * 1000
    else
      _ -> nil
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, v} -> v
      {:error, _} -> body
    end
  end

  # the vendor's own message: Google `error.message`, Meta `error.message`, LinkedIn `message`, Dropbox Sign
  # `error.error_msg`, OpenSign `error`
  defp message(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => %{"message" => m}}} when is_binary(m) -> String.slice(m, 0, 300)
      {:ok, [%{"error" => %{"message" => m}} | _]} when is_binary(m) -> String.slice(m, 0, 300)
      {:ok, %{"message" => m}} when is_binary(m) -> String.slice(m, 0, 300)
      {:ok, %{"error_description" => m}} when is_binary(m) -> String.slice(m, 0, 300)
      {:ok, %{"description" => m}} when is_binary(m) -> String.slice(m, 0, 300)
      {:ok, %{"error" => %{"error_msg" => m}}} when is_binary(m) -> String.slice(m, 0, 300)
      {:ok, %{"error" => m}} when is_binary(m) -> String.slice(m, 0, 300)
      _ -> "unexpected response"
    end
  end

  @doc "The value of response header `name` (lowercase), or nil."
  @spec header(map(), String.t()) :: String.t() | nil
  def header(%{headers: headers}, name) do
    case List.keyfind(headers, name, 0) do
      {_, v} -> v
      nil -> nil
    end
  end

  # --- values -------------------------------------------------------------------------------------------------------

  @doc "Micros of a decimal amount (`\"12.34\"`, 12.34, 12); 0 for anything else."
  @spec micros(term()) :: integer()
  def micros(nil), do: 0
  def micros(n) when is_integer(n), do: n * 1_000_000
  def micros(f) when is_float(f), do: round(f * 1_000_000)

  def micros(s) when is_binary(s) do
    case Decimal.parse(String.trim(s)) do
      {d, ""} -> d |> Decimal.mult(1_000_000) |> Decimal.round(0) |> Decimal.to_integer()
      _ -> 0
    end
  end

  def micros(_), do: 0

  @doc "An integer from a number or a numeric string (Google sends int64 as strings); 0 otherwise."
  @spec int(term()) :: integer()
  def int(n) when is_integer(n), do: n
  def int(f) when is_float(f), do: round(f)

  def int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, _} -> n
      :error -> 0
    end
  end

  def int(_), do: 0

  @doc "A float from a number or a numeric string; 0.0 otherwise."
  @spec num(term()) :: float()
  def num(n) when is_number(n), do: n * 1.0

  def num(s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> f
      :error -> 0.0
    end
  end

  def num(_), do: 0.0

  @doc "Sums the rows of equal key (`date`, campaign, ad group, ad): spend, counts and conversions add up."
  @spec rollup([map()]) :: [map()]
  def rollup(rows) do
    rows
    |> Enum.group_by(&{&1["date"], &1["campaign_id"], &1["ad_group_id"], &1["ad_id"]})
    |> Enum.map(fn {_k, [first | _] = group} ->
      Enum.reduce(
        ~w(spend_micros impressions clicks platform_conversions platform_conversion_value_micros),
        first,
        fn f, acc -> Map.put(acc, f, group |> Enum.map(&(&1[f] || 0)) |> Enum.sum()) end
      )
    end)
    |> Enum.sort_by(
      &{Date.to_iso8601(&1["date"]), &1["campaign_id"], &1["ad_group_id"], &1["ad_id"]}
    )
  end
end
