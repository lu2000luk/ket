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
    * **Reads (21 §9.1).** `Ket.Peering.Scopes`: a share's own database user (or views) with the row filters
      (`Ket.Peering.FilterSQL`) applied by the backend. `Ket.Peering.Federated`: peers as sources of `obs.query`.
    * **Copies (21 §9.2).** `Ket.Peering.Export` gives pages of rows, `Ket.Peering.Sync` writes them here,
      `Ket.Peering.Erasures` carries erasures after them.
    * **Calls and pushes (21 §9.3, §9.4).** `Ket.Peering.Remote` calls the peer, `Ket.Peering.Push` checks what a
      peer sends here; the forward rules (`Ket.Otel.Forward`) send to it through `Ket.Peering.Kind`.

    * **Scripts (21 §10).** `Ket.Peering.Script` answers `utils.ket.connect(name)`.

  Not here: the dashboard (#414).
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.AlertRules,
      Ket.Analytics,
      Ket.Compliance,
      Ket.Config,
      Ket.Egress,
      Ket.Error,
      Ket.Flags,
      Ket.ID,
      Ket.Ingest,
      Ket.Integrations,
      Ket.Keys,
      Ket.Obs,
      Ket.Obs.Federation,
      Ket.Obs.Query,
      Ket.Otel,
      Ket.Query,
      Ket.Repo,
      Ket.Scripts,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Vault
    ],
    exports: [
      Client,
      Erasures,
      Export,
      Federated,
      Filters,
      FilterSQL,
      Instance,
      Kind,
      Pairing,
      Peer,
      PeerSchema,
      Peers,
      Push,
      Remote,
      Request,
      Requests,
      Rows,
      Scope,
      Scopes,
      Script,
      Seal,
      Share,
      Shares,
      Sync,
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
