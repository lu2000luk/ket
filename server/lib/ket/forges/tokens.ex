defmodule Ket.Forges.Tokens do
  @moduledoc """
  Short-lived forge tokens (GitHub App installation tokens, 1 h): sealed with `Ket.Vault` in the install's cursor
  (`app_token`, `app_token_expires_at`), so every node shares one token and a restart does not mint a new one. A
  token with less than 10 minutes left is replaced (at 50 min of 60). Tokens stay opaque: GitHub may change their
  format.
  """
  alias Ket.Integrations
  alias Ket.Integrations.Integration
  alias Ket.{Repo, Vault}

  @refresh_s 600

  @doc """
  The cached token of `inst`, or a new one from `mint` (`{:ok, token, expires_at}`), stored for the next caller.
  An unsaved install (`id` nil, `integrations.test` of new settings) is never cached.
  """
  @spec fetch(map(), (-> {:ok, String.t(), DateTime.t()} | {:error, String.t()}), DateTime.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def fetch(inst, mint, now \\ DateTime.utc_now()) do
    # the resolved install's cursor is a snapshot: a token minted later in the same sync is only in the row
    with :miss <- cached(inst, now),
         :miss <- cached(stored(inst), now) do
      mint.() |> store(inst)
    end
  end

  defp stored(%{id: id} = inst) when is_binary(id) do
    case Repo.get(Integration, id) do
      %Integration{cursor: c} -> %{inst | cursor: c}
      nil -> inst
    end
  end

  defp stored(inst), do: inst

  defp cached(%{id: id, cursor: c}, now) when is_binary(id) and is_map(c) do
    with sealed when is_binary(sealed) <- c["app_token"],
         {:ok, exp, _} <- DateTime.from_iso8601(c["app_token_expires_at"] || ""),
         true <- DateTime.diff(exp, now) > @refresh_s,
         {:ok, ct} <- Base.decode64(sealed),
         {:ok, t} <- Vault.decrypt(ct, aad(id)) do
      {:ok, t}
    else
      _ -> :miss
    end
  end

  defp cached(_inst, _now), do: :miss

  defp store({:ok, t, exp}, %{id: id}) when is_binary(id) do
    with %Integration{} = i <- Repo.get(Integration, id),
         {:ok, ct, _kid} <- Vault.encrypt(t, aad(id)) do
      cursor =
        Map.merge(i.cursor || %{}, %{
          "app_token" => Base.encode64(ct),
          "app_token_expires_at" => DateTime.to_iso8601(exp)
        })

      Integrations.put_cursor(i, cursor, i.status, i.last_error)
    end

    {:ok, t}
  end

  defp store({:ok, t, _exp}, _inst), do: {:ok, t}
  defp store(error, _inst), do: error

  @doc "Remembers `installation_id` (from the `installation` webhook) on install `id`."
  @spec put_installation(String.t(), String.t()) :: :ok
  def put_installation(id, installation_id) do
    with %Integration{} = i <- Repo.get(Integration, id),
         false <- i.cursor["installation_id"] == installation_id do
      Integrations.put_cursor(
        i,
        Map.put(i.cursor || %{}, "installation_id", installation_id),
        i.status,
        i.last_error
      )
    end

    :ok
  end

  defp aad(id), do: "forge-token:" <> id
end
