defmodule Ket.Hooks do
  @moduledoc """
  Behaviour of Elixir hook modules (03 §13, OD-08, ADR-46): trusted, operator-only code that Ket compiles on the
  server (or loads from `KET_PLUGINS_DIR`) into the running BEAM, with no sandbox.

      defmodule Hooks do
        use Ket.Hooks

        @impl true
        def hooks, do: [{"crash.report", priority: 10}, {"events.trigger.background:signup", []}]

        @impl true
        def handle("crash.report", ctx, _api), do: {:ok, nil, [%{"t" => "crash.set_priority", "v" => 5}]}

        def handle("events.trigger.background:signup", ctx, api) do
          {:ok, _} = Ket.Hooks.API.call(api, "user.kv.incr", %{"user" => ctx["user"]["id"], "key" => "signups", "idem" => ctx["event"]["uuid"]})
          {:ok, nil, []}
        end
      end

  `ctx` is the same JSON-shaped snapshot JS hooks receive (string keys); effects are the same wire effects
  (`%{"t" => type, "v" => value}`); the result must match the hook's result schema. A handler runs in its own
  process under the hook's deadline and a ~64 MB heap limit; raising, throwing or returning `{:error, reason}` is the
  handler's failure (its effects are discarded), exactly like a JS throw.

  `ext_functions/0` exposes functions to JS scripts as `utils.ext.<name>(args)` (bridge op `ext.call`), and
  `capabilities/0` the capabilities the module asks for (shown in the deploy diff; the BEAM cannot enforce them).
  """
  use Boundary, deps: [Ket.Alerts, Ket.Error], exports: [API]

  @type ctx :: map()
  @type effect :: %{required(String.t()) => term()}

  @callback hooks() :: [{hook_id :: String.t(), opts :: keyword()}]
  @callback handle(hook_id :: String.t(), ctx(), Ket.Hooks.API.t()) ::
              {:ok, result :: term(), [effect()]} | {:error, term()}
  @callback ext_functions() :: [{name :: String.t(), (map() -> {:ok, term()} | {:error, term()})}]
  @callback capabilities() :: [String.t()]
  @optional_callbacks ext_functions: 0, capabilities: 0

  defmacro __using__(_opts) do
    quote do
      @behaviour Ket.Hooks
      alias Ket.Hooks.API
    end
  end
end
