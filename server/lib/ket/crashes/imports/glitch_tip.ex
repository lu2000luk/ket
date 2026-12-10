defmodule Ket.Crashes.Imports.GlitchTip do
  @moduledoc "Integration kind `glitchtip` (12 §10.2): crashes from GlitchTip (`Ket.Crashes.Imports`)."
  @behaviour Ket.Integrations.Kind

  alias Ket.Crashes.Imports

  @impl true
  def meta, do: Imports.meta(:glitchtip)
  @impl true
  def config_schema, do: Imports.config_schema(:glitchtip)
  @impl true
  def capabilities, do: Imports.capabilities()
  @impl true
  def test(inst, _opts), do: Imports.test(:glitchtip, inst)
  @impl true
  def health(inst, _opts), do: Imports.health(inst)
  @impl true
  def sync(inst, args, opts), do: Imports.sync(:glitchtip, inst, args, opts)
  @impl true
  def receive(inst, request, _opts), do: Imports.receive(:glitchtip, inst, request)
  @impl true
  def deliver(inst, msg, _opts), do: Imports.deliver(inst, msg)
end
