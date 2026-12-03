defmodule Ket.Scripts.Runtime.Router do
  @moduledoc """
  Version-affinity routing (03 §3.3): rank the pool's ready processes by rendezvous hash of `{version_key, proc}`,
  take the less loaded of the top two, the third if both are at `max_inflight`, else reject. A version therefore
  loads on about two processes, not all N.
  """
  alias Ket.Error

  @procs :ket_wd_procs

  @doc "Picks a process and counts the call in its in-flight counter (the caller decrements it)."
  @spec pick(atom(), String.t(), pos_integer()) ::
          {:ok, {atom(), non_neg_integer()}, String.t(), String.t()} | {:error, Error.t()}
  def pick(pool, version_key, max_inflight) do
    ranked = ranked(pool, version_key)

    case {ranked, ranked |> candidates() |> Enum.find(&(elem(&1, 5) < max_inflight))} do
      {[], _} ->
        {:error, Error.new(:script_unavailable, "no ready workerd process in pool #{pool}")}

      {_, nil} ->
        {:error, Error.new(:script_rejected, "every candidate process is at max in-flight")}

      {_, {id, _pid, sock, boot, _, _}} ->
        # shortcut: check-then-increment can overshoot max_inflight by the number of concurrent pickers
        :ets.update_counter(@procs, id, {6, 1})
        {:ok, id, sock, boot}
    end
  end

  @doc "The ready processes of `pool` in rendezvous order for `version_key` (rows of `:ket_wd_procs`)."
  @spec ranked(atom(), String.t()) :: [tuple()]
  def ranked(pool, version_key) do
    @procs
    |> :ets.match_object({{pool, :_}, :_, :_, :_, :ready, :_})
    |> Enum.sort_by(&:erlang.phash2({version_key, elem(&1, 0)}), :desc)
  end

  @doc "Whether this node runs any process in `pool`, ready or not (rows of `:ket_wd_procs`)."
  @spec configured?(atom()) :: boolean()
  def configured?(pool), do: :ets.match(@procs, {{pool, :_}, :_, :_, :_, :_, :_}) != []

  defp candidates([a, b | rest]) when elem(a, 5) > elem(b, 5), do: [b, a | Enum.take(rest, 1)]
  defp candidates([a, b | rest]), do: [a, b | Enum.take(rest, 1)]
  defp candidates(ranked), do: ranked
end
