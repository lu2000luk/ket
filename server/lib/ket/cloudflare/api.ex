defmodule Ket.Cloudflare.Api do
  @moduledoc """
  Calls to Cloudflare with an install's token, for what Ket writes there (28 §8.4): the account a call means, the
  permission a refusal names, no key in an error, and one write at a time per install over the cluster (`locked/2`).
  """
  alias Ket.Cloudflare.{Client, TokenCheck}
  alias Ket.{Error, Integrations}
  alias Ket.Integrations.Integration

  @type t :: %{token: String.t(), install_id: String.t(), accounts: [String.t()]}

  @doc "The token of an install; `unavailable` when it is turned off."
  @spec open(Integration.t()) :: {:ok, t()} | {:error, Error.t()}
  def open(%Integration{} = i) do
    case Integrations.resolved(i, i.env_id) do
      {:ok, install} ->
        {:ok, resolved(install)}

      {:error, %Error{details: %{reason: "disabled"}} = e} ->
        {:error,
         %{
           e
           | message:
               "The Cloudflare connection #{i.name} is turned off. Turn it on with integrations.enable, then try again."
         }}

      error ->
        error
    end
  end

  @doc "The same of an install whose credentials are open already (a kind callback's)."
  @spec resolved(map()) :: t()
  def resolved(install),
    do: %{
      token: install.credentials["token"] || "",
      install_id: install.id,
      accounts: install.config["account_ids"] || []
    }

  @doc "The account a call means: the given one when the install uses it, else the install's only account."
  @spec account(t(), String.t() | nil) :: {:ok, String.t()} | {:error, Error.t()}
  def account(%{accounts: ids}, id) do
    cond do
      id in ids ->
        {:ok, id}

      id == nil and length(ids) == 1 ->
        {:ok, hd(ids)}

      id == nil ->
        invalid(
          "account_needed",
          "This connection uses #{length(ids)} accounts, so say which one: account_id is one of #{Enum.join(ids, ", ")}."
        )

      true ->
        invalid(
          "unknown_account",
          "This connection does not use account #{id}. Its accounts: #{Enum.join(ids, ", ")}. Add one with " <>
            "cloudflare.connect (id, account_ids)."
        )
    end
  end

  @doc "`Client.request/4`; `feature` is the key of `TokenCheck.permissions/0` the call needs."
  @spec request(t(), String.t(), [String.t()], atom(), keyword()) ::
          {:ok, term(), Client.meta()} | {:error, Error.t()}
  def request(api, method, path, feature, opts \\ []),
    do: api.token |> Client.request(method, path, permitted(feature, opts)) |> clean()

  @doc "`Client.list/3`, the same way."
  @spec list(t(), [String.t()], atom(), keyword()) ::
          {:ok, [map()], boolean()} | {:error, Error.t()}
  def list(api, path, feature, opts \\ []),
    do: api.token |> Client.list(path, permitted(feature, opts)) |> clean()

  defp permitted(feature, opts),
    do: Keyword.put(opts, :permission, Map.fetch!(TokenCheck.permissions(), feature))

  @doc "Runs `fun` while no other node or process writes with this install."
  @spec locked(t(), (-> result)) :: result when result: term()
  def locked(api, fun), do: :global.trans({{Ket.Cloudflare, api.install_id}, self()}, fun)

  # Cloudflare may quote a header, and with it the key
  defp clean({:error, %Error{} = e}), do: {:error, %{e | message: mask(e.message)}}
  defp clean(ok), do: ok

  @doc "`text` without Ket keys."
  @spec mask(String.t()) :: String.t()
  def mask(text), do: String.replace(text, ~r/ket_sk_[A-Za-z0-9_-]+/, "[key]")

  @doc "Whether Cloudflare said that the thing does not exist."
  def gone?(%Error{details: %{status: 404}}), do: true
  def gone?(_), do: false

  @doc "Whether a failed call may have been carried out all the same: no answer, or a 5xx."
  @spec unsure?(Error.t()) :: boolean()
  def unsure?(%Error{details: %{reason: reason} = details}),
    do:
      reason in ~w(transport deadline) or
        (is_integer(details[:status]) and details[:status] >= 500)

  def unsure?(_), do: false

  @doc false
  def invalid(reason, message),
    do: {:error, Error.new(:invalid_input, message, %{reason: reason})}
end
