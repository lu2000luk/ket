defmodule Ket.Flags.Snapshot do
  @moduledoc """
  Stand-in for the #63 snapshot (05 §6.1) with its interface only: replaced by the real module at merge.
  `put/3` (tests only) builds and stores the payloads of flag rows (see `Ket.Flags.Payload`) and broadcasts the change.
  """
  alias Ket.Error
  alias Ket.Flags.{Eval, Payload}

  def payload(env_id) do
    case :persistent_term.get({__MODULE__, env_id}, nil) do
      {snap, _, _} -> {:ok, snap}
      nil -> {:error, Error.new(:not_found, "no flags snapshot for this environment")}
    end
  end

  def evaluate_all(env_id, ctx, opts) do
    case :persistent_term.get({__MODULE__, env_id}, nil) do
      {snap, server, flags} ->
        hidden = for f <- flags, opts[:client_only] and f["clientVisible"] == false, do: f["key"]

        unverified =
          for f <- flags, opts[:verified] == false and f["overrides"] == true, do: f["key"]

        results =
          for {k, r} <- Map.drop(Eval.evaluate_all(server, ctx), hidden),
              into: %{},
              do: {k, if(k in unverified, do: %{r | reason: "UNVERIFIED"}, else: r)}

        {:ok, snap.version, results}

      nil ->
        payload(env_id)
    end
  end

  @doc false
  def put(env_id, rows, version) do
    opts = [env: env_id, version: version]
    %{payload: p, etag: etag} = Payload.build(rows, opts)
    %{payload: server} = Payload.build(rows, [server: true] ++ opts)
    snap = %{version: version, etag: etag, payload: p, gzip: :zlib.gzip(Jason.encode!(p))}
    :persistent_term.put({__MODULE__, env_id}, {snap, Eval.load(server), server["flags"]})

    Phoenix.PubSub.broadcast(
      Ket.PubSub,
      "flags_snapshot:" <> env_id,
      {:flags_snapshot, env_id, version}
    )
  end
end
