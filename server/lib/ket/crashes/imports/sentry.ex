defmodule Ket.Crashes.Imports.Sentry do
  @moduledoc "Integration kind `sentry` (12 §10.2): crashes from sentry.io or self-hosted Sentry (`Ket.Crashes.Imports`)."
  @behaviour Ket.Integrations.Kind

  alias Ket.Crashes.Imports

  @impl true
  def meta, do: Imports.meta(:sentry)
  @impl true
  def config_schema, do: Imports.config_schema(:sentry)
  @impl true
  def capabilities, do: Imports.capabilities()
  @impl true
  def test(inst, _opts), do: Imports.test(:sentry, inst)
  @impl true
  def health(inst, _opts), do: Imports.health(inst)
  @impl true
  def sync(inst, args, opts), do: Imports.sync(:sentry, inst, args, opts)
  @impl true
  def receive(inst, request, _opts), do: Imports.receive(:sentry, inst, request)
  @impl true
  def deliver(inst, msg, _opts), do: Imports.deliver(inst, msg)
end
