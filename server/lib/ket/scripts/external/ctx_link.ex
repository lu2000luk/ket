defmodule Ket.Scripts.External.CtxLink do
  @moduledoc """
  The `ctx_url` of a delivery whose ctx was cut (12 §5.3): the whole ctx, as the tool may see it (PII masked unless
  its script holds `pii: full`), stored as an object for `KET_EXTERNAL_HOOK_CTX_TTL_S` (15 min) and readable once at
  `GET /api/v1/script-ctx/<token>` (`KetWeb.ScriptCtx`). The token is 256 random bits, stored only as its SHA-256;
  reading deletes the row, so of two concurrent reads one gets the ctx. `prune/0` (daily, with the captures) removes
  the links nobody read.
  """
  use Ecto.Schema
  import Ecto.Query, only: [from: 2]

  alias Ket.{Repo, Storage}

  @primary_key {:token_hash, :binary, autogenerate: false}
  schema "script_ctx_links" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :object_key, :string
    field :expires_at, :utc_datetime_usec
  end

  @doc "Stores `json` and returns the URL, nil without `KET_PUBLIC_URL` or when storing it failed."
  @spec create(map(), String.t()) :: String.t() | nil
  def create(%{org_id: _, project_id: _, env_id: env_id} = target, json) do
    boot = Application.get_env(:ket, :boot, [])
    key = Storage.key(target, "script-ctx", Ket.ID.generate("inv"), "json")

    with url when is_binary(url) <- boot[:public_url],
         {:ok, _} <- Storage.put(key, json) do
      token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      ttl = boot[:external_hook_ctx_ttl_s] || 900

      Repo.insert!(%__MODULE__{
        token_hash: hash(token),
        env_id: env_id,
        object_key: key,
        expires_at: DateTime.add(DateTime.utc_now(), ttl)
      })

      String.trim_trailing(url, "/") <> "/api/v1/script-ctx/" <> token
    else
      _ -> nil
    end
  end

  @doc "The ctx JSON of `token`, once: `:error` for an unknown, used or expired one."
  @spec take(String.t()) :: {:ok, binary()} | :error
  def take(token) do
    with %__MODULE__{} = l <- Repo.get(__MODULE__, hash(token)),
         {1, _} <- Repo.delete_all(from x in __MODULE__, where: x.token_hash == ^l.token_hash),
         read = Storage.get(l.object_key),
         _ = Storage.delete(l.object_key),
         :gt <- DateTime.compare(l.expires_at, DateTime.utc_now()),
         {:ok, json} <- read do
      {:ok, json}
    else
      _ -> :error
    end
  end

  @doc "Deletes the expired links and their objects."
  @spec prune() :: non_neg_integer()
  def prune do
    now = DateTime.utc_now()
    rows = Repo.all(from x in __MODULE__, where: x.expires_at < ^now)
    Enum.each(rows, &Storage.delete(&1.object_key))
    {n, _} = Repo.delete_all(from x in __MODULE__, where: x.expires_at < ^now)
    n
  end

  defp hash(token), do: :crypto.hash(:sha256, token)
end
