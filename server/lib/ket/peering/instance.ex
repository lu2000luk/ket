defmodule Ket.Peering.Instance do
  @moduledoc """
  Who this Ket instance is to its peers (21 §8.4) and whether it takes pairing requests (§8.3).

  The instance id is a random UUID in the `instance_settings` row `instance_id`, made on first use. The name is
  `KET_INSTANCE_NAME` or the host of the public URL. `requests/0`: `off` (default), `window` (opened for
  `KET_PEERING_WINDOW_S`, the end stored in the row `peering_window_until`) or `on`.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Config, Repo}

  @key {__MODULE__, :id}
  @protocol 1
  # the current and the previous major (21 §8.4); 1 is the first
  @min_protocol 1

  @doc "The peering protocol majors this instance speaks: `{oldest, current}`."
  def protocols, do: {@min_protocol, @protocol}

  @doc "The Ket version."
  def version, do: to_string(Application.spec(:ket, :vsn) || "0.0.0")

  @doc "This instance's id."
  @spec id() :: String.t()
  def id do
    case :persistent_term.get(@key, nil) do
      nil ->
        id = stored_id()
        # inside a transaction the row may still roll back
        if not Repo.in_transaction?(), do: :persistent_term.put(@key, id)
        id

      id ->
        id
    end
  end

  @doc false
  def forget, do: :persistent_term.erase(@key)

  defp stored_id do
    case get("instance_id") do
      nil ->
        Repo.insert_all("instance_settings", [%{key: "instance_id", value: Ecto.UUID.generate()}],
          on_conflict: :nothing,
          conflict_target: :key
        )

        get("instance_id")

      id ->
        id
    end
  end

  defp get(key),
    do: Repo.one(from(s in "instance_settings", where: s.key == ^key, select: s.value))

  @doc "The name shown to peers."
  @spec name() :: String.t()
  def name do
    case setting(:instance_name) do
      name when is_binary(name) and name != "" -> name
      _ -> (public_url() && URI.parse(public_url()).host) || "Ket"
    end
  end

  @doc "The instance's public URL, nil when unset."
  def public_url, do: setting(:public_url)

  @doc "A `KET_PEERING_*` or other boot setting."
  def setting(key),
    do: Keyword.get(Application.get_env(:ket, :boot, []), key, Config.default(key))

  @doc "Whether pairing requests are accepted: `:off | :window | :on` and the window's end."
  @spec requests() :: {:off | :window | :on, DateTime.t() | nil}
  def requests do
    case setting(:peering_requests) do
      true -> {:on, nil}
      _ -> window()
    end
  end

  defp window do
    with text when is_binary(text) <- get("peering_window_until"),
         {:ok, until, _} <- DateTime.from_iso8601(text),
         true <- DateTime.after?(until, DateTime.utc_now()) do
      {:window, until}
    else
      _ -> {:off, nil}
    end
  end

  @doc "Sets `requests/0`; `:window` opens it now for the configured time. The message when the env var decides."
  @spec set_requests(:off | :window | :on) :: {:ok, map()} | {:error, String.t()}
  def set_requests(mode) do
    with {:ok, diff} <- Config.Instance.update(%{peering_requests: mode == :on}) do
      Repo.delete_all(from(s in "instance_settings", where: s.key == "peering_window_until"))

      if mode == :window do
        until = DateTime.add(DateTime.utc_now(), setting(:peering_window_s), :second)

        Repo.insert_all("instance_settings", [
          %{key: "peering_window_until", value: DateTime.to_iso8601(until)}
        ])
      end

      {:ok, diff}
    end
  end
end
