defmodule Ket.Cloudflare.Hooks do
  @moduledoc """
  The Cloudflare hook families (28 §18.2, R-36 role trigger, #586), fired after the change is stored and never on the
  request that brought it:

    * `cloudflare.workerException`: `Ket.Cloudflare.Exceptions`, once per exception, whichever path delivered it;
    * `cloudflare.deployChanged`: `Ket.Cloudflare.Deploys`, once per active deployment of a tracked worker;
    * `cloudflare.deliveryChanged`: `Ket.Cloudflare.DeliveryWatch`, when a destination or Logpush job gets into a bad
      state or leaves it.

  Both ids run off the caller's process, as `Ket.Railway.Hooks` does: the plain id (handlers inline, fail mode `log`)
  and `.background`. Nothing is built or dispatched when the env has no handler of either.
  """
  require Logger

  alias Ket.Scripts.Dispatch

  @families ~w(cloudflare.workerException cloudflare.deployChanged cloudflare.deliveryChanged)

  @doc "The family ids."
  def families, do: @families

  @doc """
  Fires `family` in `env_id`: `trigger` says what happened (the same thing never gets another one), `ctx_fun` builds the
  ctx, only when a handler is there.
  """
  @spec fire(String.t(), String.t(), String.t(), (-> map())) :: :ok
  def fire(env_id, family, trigger, ctx_fun) when family in @families do
    background = family <> ".background"

    if Dispatch.handlers(env_id, family) != [] or Dispatch.handlers(env_id, background) != [] do
      ctx = Map.put(ctx_fun.(), "user", nil)

      Task.start(fn ->
        run(env_id, family, ctx, trigger_id: trigger, inline: true)
        run(env_id, background, ctx, trigger_id: trigger)
      end)
    end

    :ok
  rescue
    # a hook never fails what it reports (the registry does not run on every node role)
    e ->
      Logger.warning("cloudflare hooks: #{family} not dispatched: #{Exception.message(e)}")
      :ok
  end

  defp run(env_id, id, ctx, opts) do
    Dispatch.run(env_id, id, fn -> ctx end, opts)
  rescue
    e -> Logger.warning("cloudflare hooks: #{id} failed: #{Exception.message(e)}")
  end
end
