defmodule Ket.Ops.Obs.Common do
  @moduledoc false
  # what the federation Ops share (21 §4.4): the per-source status schema, masking and the local read options

  alias Ket.Compliance.PII.Policy
  alias OpenApiSpex.Schema

  defmodule SourceStatus do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ObsSourceStatus",
      type: :object,
      properties: %{
        name: %Schema{type: :string, description: "local, a peer or an integration name"},
        type: %Schema{type: :string, enum: ["local", "peer", "integration"]},
        kind: %Schema{type: :string, description: "ket, or the integration kind"},
        status: %Schema{type: :string, enum: ["ok", "error", "timeout", "skipped"]},
        error: %Schema{type: :string, nullable: true},
        partial: %Schema{type: :boolean},
        took_ms: %Schema{type: :integer},
        items: %Schema{type: :integer, description: "spans, traces, logs or series it answered"}
      }
    })
  end

  @doc false
  def status_example(name, type, kind, items),
    do: %{
      name: name,
      type: type,
      kind: kind,
      status: "ok",
      error: nil,
      partial: false,
      took_ms: 42,
      items: items
    }

  @doc false
  # the env's PII policy for a reader without pii:read (the federation masks with it), else nil
  def mask(actor, target),
    do: if(Ket.Authz.can?(actor, "pii:read", target), do: nil, else: Policy.for_env(target.env))

  @doc false
  def read_opts(actor, opts),
    do:
      Keyword.take(opts, [:conn, :database]) ++
        [mask_pii: not Ket.Authz.can?(actor, "pii:read", opts[:target])]

  @doc false
  # the federation's answer with the top-level and source keys as atoms (the Op's output)
  def atomize(r),
    do: %{
      shape: r["shape"],
      result: r["result"],
      sources: Enum.map(r["sources"], &source/1),
      partial: r["partial"],
      cached: r["cached"]
    }

  @doc false
  def source(s), do: Map.new(s, fn {k, v} -> {String.to_existing_atom(k), v} end)
end
