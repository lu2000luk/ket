defmodule Ket.Cloudflare.TokenCheck do
  @moduledoc """
  `cloudflare.token_check` (28 §8.3): whether a Cloudflare API token works, what it reaches and which features its
  permissions cover.

  1. The Global API Key is refused before any call: it can do everything and cannot be scoped.
  2. A user token is verified at `/user/tokens/verify`; an account-owned token (`cfat_…`, or one the first call
     refuses) at `/accounts/{id}/tokens/verify`, with the account it lists or `account_id`.
  3. One harmless read per feature and account: destinations, scripts, Logpush jobs of the account and of one of its
     zones, and a GraphQL query over the last five minutes. `can` is true when every account allows it, false when
     one refuses, null when the read failed for another reason or there is nothing to read.

  Ket never tests a write by writing: `*_write` is false when even the read is refused, else null. The token is
  never part of the result or of an error.
  """
  alias Ket.Cloudflare
  alias Ket.Cloudflare.Client
  alias Ket.Error

  @permissions %{
    destinations_read: "Account · Workers Observability · Read",
    destinations_write: "Account · Workers Observability · Edit",
    scripts_read: "Account · Workers Scripts · Read",
    scripts_write: "Account · Workers Scripts · Edit",
    logpush_read: "Account · Logs · Read",
    logpush_write: "Account · Logs · Edit",
    zone_logpush_read: "Zone · Logs · Read",
    zone_logpush_write: "Zone · Logs · Edit",
    analytics_read: "Account · Account Analytics · Read"
  }

  @analytics """
  query KetProbe($account: String!, $since: Time!, $until: Time!) {
    viewer {
      accounts(filter: {accountTag: $account}) {
        workersInvocationsAdaptive(limit: 1, filter: {datetime_geq: $since, datetime_leq: $until}) {
          sum { requests }
        }
      }
    }
  }
  """

  @doc "The Cloudflare permission of each `can` feature, as Cloudflare's token page names it."
  @spec permissions() :: %{atom() => String.t()}
  def permissions, do: @permissions

  @doc "Checks `token`; `opts`: `account_id` (for an account-owned token that cannot list its account)."
  @spec run(String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def run(token, opts \\ []) do
    with {:ok, token} <- clean(token),
         {:ok, v} <- verify(token, opts[:account_id]),
         {:ok, accounts, cut?} <- accounts(token, v, opts[:account_id]) do
      {zones, zones_cut?} = zones(token)
      can = probe(token, accounts, zones)

      {:ok,
       %{
         kind: v.kind,
         expires_at: v.expires_at,
         accounts: accounts,
         zones: zones,
         truncated: cut? or zones_cut?,
         can: can,
         missing:
           for(
             {f, false} <- Enum.sort(can),
             do: %{feature: to_string(f), permission: @permissions[f]}
           )
       }}
    end
  end

  @doc "The token without the blanks and `Bearer ` prefix a paste brings; refuses the Global API Key."
  @spec clean(term()) :: {:ok, String.t()} | {:error, Error.t()}
  def clean(token) when is_binary(token) do
    token = token |> String.trim() |> String.replace(~r/\ABearer\s+/i, "")

    cond do
      Client.global_key?(token) ->
        invalid(
          "global_api_key",
          "This is Cloudflare's Global API Key, which can do everything in every account and cannot be limited. " <>
            "Ket takes scoped API tokens only: create one at Cloudflare under My Profile > API Tokens."
        )

      token == "" or token =~ ~r/[^\x21-\x7E]/ ->
        invalid(
          "token_malformed",
          "A Cloudflare API token is one word without spaces. Copy it again."
        )

      true ->
        {:ok, token}
    end
  end

  def clean(_token), do: clean("")

  @doc "The token's state at Cloudflare: its `kind` (user or account) and `expires_at`, or why it does not work."
  @spec verify(String.t(), String.t() | nil) :: {:ok, map()} | {:error, Error.t()}
  def verify("cfat_" <> _ = token, account_id), do: verify_account(token, account_id)

  def verify(token, account_id) do
    case Client.request(token, "GET", ["user", "tokens", "verify"]) do
      {:ok, result, _} ->
        active(result, "user")

      # account-owned tokens made before the prefixes look like user tokens
      {:error, %Error{details: %{reason: r}} = e} when r in ["token_rejected", "not_authorized"] ->
        case verify_account(token, account_id) do
          {:ok, _} = ok -> ok
          _ -> {:error, e}
        end

      error ->
        error
    end
  end

  defp verify_account(token, nil) do
    case Client.list(token, ["accounts"]) do
      {:ok, [%{"id" => id} | _], _} ->
        verify_account(token, id)

      {:error, %Error{details: %{reason: "token_rejected"}}} = e ->
        e

      {:error, %Error{code: code}} = e when code in [:rate_limited, :upstream_error] ->
        e

      _ ->
        invalid(
          "account_id_required",
          "This account-owned token cannot list its account. Enter the account id too (Cloudflare shows it on the " <>
            "account's overview page)."
        )
    end
  end

  defp verify_account(token, account_id) do
    with {:ok, result, _} <-
           Client.request(token, "GET", ["accounts", account_id, "tokens", "verify"]),
         do: active(result, "account")
  end

  defp active(%{"status" => "active"} = r, kind),
    do: {:ok, %{kind: kind, expires_at: r["expires_on"]}}

  defp active(r, _kind) do
    status = if is_map(r) and is_binary(r["status"]), do: r["status"], else: "unknown"

    invalid(
      "token_#{if status in ~w(disabled expired), do: status, else: "inactive"}",
      "Cloudflare says this token is #{String.slice(status, 0, 20)}. Create a new API token, or turn this one on."
    )
  end

  defp accounts(token, v, account_id) do
    case Client.list(token, ["accounts"]) do
      {:ok, rows, cut?} ->
        rows = for %{"id" => id} = a <- rows, do: %{id: id, name: a["name"]}

        cond do
          account_id && not Enum.any?(rows, &(&1.id == account_id)) ->
            given(token, v, account_id, rows, cut?)

          rows == [] ->
            invalid(
              "no_account",
              "This token reaches no account. Edit it at Cloudflare and add the account under Account Resources."
            )

          true ->
            {:ok, rows, cut?}
        end

      {:error, %Error{code: :forbidden}} when is_binary(account_id) ->
        given(token, v, account_id, [], false)

      error ->
        error
    end
  end

  # an account the list does not show is taken only when the token verified against it
  defp given(_token, %{kind: "account"}, account_id, rows, cut?),
    do: {:ok, rows ++ [%{id: account_id, name: nil}], cut?}

  defp given(_token, _v, account_id, _rows, _cut?),
    do: invalid("account_not_visible", "This token does not reach account #{account_id}.")

  defp zones(token) do
    case Client.list(token, ["zones"]) do
      {:ok, rows, cut?} ->
        {for(
           %{"id" => id} = z <- rows,
           do: %{id: id, name: z["name"], account_id: get_in(z, ["account", "id"])}
         ), cut?}

      {:error, _} ->
        {[], false}
    end
  end

  # --- probes -------------------------------------------------------------------------------------------------------

  defp probe(token, accounts, zones) do
    results =
      accounts
      |> Enum.take(Cloudflare.max_accounts())
      |> Task.async_stream(&probe_account(token, &1, zones),
        max_concurrency: 4,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, r} -> r end)

    read =
      Map.new(~w(destinations scripts logpush analytics zone_logpush)a, &{&1, all(results, &1)})

    %{
      destinations_read: read.destinations,
      destinations_write: write(read.destinations),
      scripts_read: read.scripts,
      scripts_write: write(read.scripts),
      logpush_read: read.logpush,
      logpush_write: write(read.logpush),
      zone_logpush_read: read.zone_logpush,
      zone_logpush_write: write(read.zone_logpush),
      analytics_read: read.analytics
    }
  end

  defp all(results, key) do
    values = Enum.map(results, & &1[key])

    cond do
      false in values -> false
      true in values and nil not in values -> true
      true -> nil
    end
  end

  # a write is never tried: a refused read refuses the write too, more is not known
  defp write(false), do: false
  defp write(_read), do: nil

  defp probe_account(token, %{id: id}, zones) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    vars = %{account: id, since: DateTime.add(now, -300), until: now}
    zone = Enum.find(zones, &(&1.account_id == id))

    %{
      destinations:
        get(token, ["accounts", id, "workers", "observability", "destinations"], perPage: 5),
      scripts: get(token, ["accounts", id, "workers", "scripts"]),
      logpush: get(token, ["accounts", id, "logpush", "jobs"]),
      zone_logpush: zone && get(token, ["zones", zone.id, "logpush", "jobs"]),
      analytics: allowed(Client.graphql(token, @analytics, vars))
    }
  end

  defp get(token, path, query \\ nil),
    do: allowed(Client.request(token, "GET", path, if(query, do: [query: query], else: [])))

  defp allowed({:ok, _, _}), do: true
  defp allowed({:error, %Error{code: :forbidden}}), do: false
  defp allowed({:error, _}), do: nil

  defp invalid(reason, message),
    do: {:error, Error.new(:invalid_input, message, %{reason: reason})}
end
