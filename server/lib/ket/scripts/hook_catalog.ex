defmodule Ket.Scripts.HookCatalog do
  @moduledoc """
  The hook catalog (03 §6.1). Stand-in holding only the families `Ket.Scripts.Dispatch` is tested against, values
  from 03 §6.2; the full catalog (every family, `hooks.json`) replaces this file.
  """
  alias Ket.Error

  # effects a .background handler may not emit: they only mean something before the call site moves on (03 §6.2)
  @before_only ~w(crash.skip_alerts crash.set_fingerprint)
  @crash ~w(crash.set_priority crash.add_tags crash.assign crash.ignore crash.skip_alerts)
  @always_durable ~w(users.deleted)
  @background %{default_timeout_ms: 5_000, max_timeout_ms: 30_000, fail_mode: :logged}

  @families (for {id, index, keyed?, request_path?, {default, max, fail}, effects, handlers, site,
                  bg?} <- [
                   {"events.trigger", 0, true, false, {5_000, 30_000, :logged}, [], 20, :ingest,
                    true},
                   {"crash.report", 6, false, false, {5_000, 30_000, :logged}, @crash, 20,
                    :crashes, true},
                   {"events.transform", 1, false, false, {200, 1_000, :open}, [], 20, :ingest,
                    true},
                   {"ai.provider.convertRequest", 17, true, true, {50, 500, :closed}, [], 1, :ai,
                    false},
                   {"flags.evaluate", 24, true, true, {20, 50, :open}, [], 3, :flags, true},
                   {"computed.compute", 27, true, true, {200, 2_000, :closed}, [], 3, :computed,
                    true},
                   {"users.deleted", 4, false, false, {60_000, 900_000, :retried}, [], 20,
                    :compliance, true}
                 ],
                 into: %{} do
               {id,
                %{
                  id: id,
                  index: index,
                  keyed?: keyed?,
                  request_path?: request_path?,
                  always_durable?: id in @always_durable,
                  sync: %{
                    default_timeout_ms: default,
                    max_timeout_ms: max,
                    fail_mode: fail,
                    waits_before: nil,
                    result_schema: nil,
                    effects_allowed: effects
                  },
                  background: if(bg?, do: %{effects_allowed: effects -- @before_only}),
                  ctx_schema: id,
                  ops_allowed: %{sync: :all, background: :all},
                  max_handlers: handlers,
                  tier: :v1,
                  call_site: site
                }}
             end)

  @doc "The family `id` (e.g. `crash.report`, `events.trigger`)."
  def family(id), do: Map.fetch(@families, id)

  @doc "Parses `<family>[.background][:<key>]` (03 §6.1)."
  def parse_id(hook_id) when is_binary(hook_id) do
    {base, key} =
      case String.split(hook_id, ":", parts: 2) do
        [base, key] -> {base, key}
        [base] -> {base, nil}
      end

    {name, variant} =
      case String.replace_suffix(base, ".background", "") do
        ^base -> {base, :sync}
        name -> {name, :background}
      end

    with {:ok, f} <- family(name),
         true <- f.keyed? == key not in [nil, ""],
         true <- variant == :sync or f.background != nil do
      {:ok, %{family: f, variant: variant, key: key}}
    else
      _ -> {:error, Error.new(:invalid_input, "unknown hook id #{inspect(hook_id)}")}
    end
  end

  @doc "Timeouts, fail mode, effects and ops of one variant of `family`; `nil` for a missing `.background`."
  def variant(f, :sync), do: Map.put(f.sync, :ops_allowed, f.ops_allowed.sync)
  def variant(%{background: nil}, :background), do: nil

  def variant(f, :background),
    do: @background |> Map.merge(f.background) |> Map.put(:ops_allowed, f.ops_allowed.background)
end
