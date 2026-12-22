defmodule Ket.Peering do
  @moduledoc """
  Ket-to-Ket (21 Part B, R-40, #411): one instance shares data and Ops with another.

    * **Remote side.** `Ket.Peering.Shares`: shares (`ksh_`) and their one active key (`ket_shr_`), whose whole
      authority is the share (`Ket.Ops.PeerGate` checks every call). `Ket.Peering.Requests`: pairing requests
      (`kpr_`) an admin compares by code, narrows and approves; the key travels sealed (`Ket.Peering.Seal`).
    * **Local side.** The integration kind `ket` (`Ket.Peering.Kind`) holds the URL and the share key.
      `Ket.Peering.Peers`: pairing, the handshake (identity pinning, protocol, row schema versions) and the cached
      Op schemas of the peer.
    * **Rows.** `Ket.Peering.Rows` is the exchanged row format, `Ket.Peering.Filters` the row filter variables.

  Not here: `peering.query`, `peering.call`, sync and pushes (#412), the script client (#413).
  """
  use Boundary,
    deps: [
      Ket.Analytics,
      Ket.Config,
      Ket.Egress,
      Ket.Error,
      Ket.Flags,
      Ket.ID,
      Ket.Integrations,
      Ket.Keys,
      Ket.Repo,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Vault
    ],
    exports: [
      Client,
      Filters,
      Instance,
      Kind,
      Pairing,
      Peer,
      PeerSchema,
      Peers,
      Request,
      Requests,
      Rows,
      Scope,
      Seal,
      Share,
      Shares,
      Jobs.Pair,
      Jobs.Sweep
    ]

  alias Ket.Error
  alias Ket.Peering.{Instance, Share}
  alias Ket.Peering.Jobs.Sweep

  @slots __MODULE__.Slots

  @doc "Oban contributions: the hourly sweep (pairing polls use the `integrations` queue)."
  def jobs, do: [crontab: [Sweep.cron()]]

  @doc "Children of every node: the registry counting each share's running calls."
  def child_specs, do: [{Registry, keys: :duplicate, name: @slots}]

  @doc """
  Runs `fun` in one of the share's `concurrent_queries` slots on this node; `rate_limited` when all are busy.
  `share` is the scope on a `:peer` actor.
  """
  @spec slot(map(), (-> result)) :: result | {:error, Error.t()} when result: term()
  def slot(share, fun) do
    # an Op that runs another Op stays in its slot
    if share.id in Registry.keys(@slots, self()), do: fun.(), else: take_slot(share, fun)
  end

  defp take_slot(share, fun) do
    max = Share.effective_limits(share)["concurrent_queries"]
    {:ok, _} = Registry.register(@slots, share.id, nil)

    try do
      if Registry.count_match(@slots, share.id, :_) <= max,
        do: fun.(),
        else:
          {:error,
           Error.new(:rate_limited, "this share runs at most #{max} calls at once", %{
             retry_after: 1
           })}
    after
      Registry.unregister(@slots, share.id)
    end
  end

  @doc "The API rate `{per_second, burst}` of a share (`requests_per_min`, a tenth of it at once)."
  @spec rate(map()) :: {pos_integer(), pos_integer()}
  def rate(share) do
    per_min = Share.effective_limits(share)["requests_per_min"]
    {ceil(per_min / 60), max(div(per_min, 10), 1)}
  end

  @doc "The rate `{per_second, burst}` of one address on the pairing endpoints (`KET_PEERING_POLLS_PER_MIN`)."
  @spec pairing_rate() :: {pos_integer(), pos_integer()}
  def pairing_rate do
    per_min = Instance.setting(:peering_polls_per_min)
    {ceil(per_min / 60), max(div(per_min, 2), 1)}
  end
end
