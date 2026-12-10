defmodule Ket.Ops.Otel.TraceSummary do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "OtelTraceSummary",
    type: :object,
    properties: %{
      trace_id: %Schema{type: :string, description: "32 lowercase hex characters"},
      start: %Schema{type: :string, format: :"date-time"},
      duration_ms: %Schema{type: :integer},
      root_service: %Schema{
        type: :string,
        description: "the root span's service ('' while the root is missing)"
      },
      root_name: %Schema{type: :string},
      span_count: %Schema{type: :integer},
      error_count: %Schema{type: :integer},
      user_id: %Schema{type: :string, nullable: true, description: "`usr_` id of a span's user"}
    }
  })
end

defmodule Ket.Ops.Otel.Span do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "OtelSpan",
    type: :object,
    properties: %{
      span_id: %Schema{type: :string},
      parent_span_id: %Schema{type: :string, nullable: true},
      name: %Schema{type: :string},
      kind: %Schema{type: :string, enum: ~w(unspecified internal server client producer consumer)},
      status: %Schema{type: :string, enum: ~w(unset ok error)},
      status_message: %Schema{type: :string, nullable: true},
      service: %Schema{type: :string},
      scope: %Schema{type: :string, nullable: true},
      ts: %Schema{type: :string, format: :"date-time"},
      offset_ns: %Schema{type: :integer, description: "start, from the trace's first span"},
      duration_ns: %Schema{type: :integer},
      attributes: %Schema{type: :object},
      resource: %Schema{type: :object},
      events: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{
            name: %Schema{type: :string},
            offset_ns: %Schema{type: :integer, description: "from the span's start"},
            attributes: %Schema{type: :object}
          }
        }
      },
      links: %Schema{type: :array, items: %Schema{type: :object}},
      user_id: %Schema{type: :string, nullable: true},
      distinct_id: %Schema{type: :string, nullable: true, description: "null without pii:read"},
      session_id: %Schema{type: :string, nullable: true},
      source: %Schema{
        type: :string,
        nullable: true,
        description: "with federated: local, a peer or the integration it came from"
      }
    }
  })
end

defmodule Ket.Ops.Otel.LogRecord do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "OtelLogRecord",
    type: :object,
    properties: %{
      ts: %Schema{type: :string, format: :"date-time"},
      severity_number: %Schema{type: :integer, description: "OTLP severity 1..24 (0 unset)"},
      severity: %Schema{
        type: :string,
        description: "trace, debug, info, warn, error, fatal (else the record's severity text)"
      },
      body: %Schema{type: :string, description: "the body text, or its JSON when not a string"},
      event_name: %Schema{type: :string, nullable: true},
      service: %Schema{type: :string},
      trace_id: %Schema{type: :string, nullable: true},
      span_id: %Schema{type: :string, nullable: true},
      scope: %Schema{type: :string, nullable: true},
      attributes: %Schema{type: :object},
      resource: %Schema{type: :object},
      user_id: %Schema{type: :string, nullable: true},
      distinct_id: %Schema{type: :string, nullable: true, description: "null without pii:read"}
    }
  })
end

defmodule Ket.Ops.Otel.AttributeFilter do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "OtelAttributeFilter",
    type: :object,
    properties: %{
      key: %Schema{type: :string, minLength: 1, maxLength: 255},
      value: %Schema{type: :string, maxLength: 4096}
    },
    required: [:key, :value],
    additionalProperties: false
  })
end

defmodule Ket.Ops.Otel.Common do
  @moduledoc false
  # shared input handling of the otel_* read Ops

  alias Ket.Otel.Metrics

  @doc "`from` / `to` of the input, defaulting to the `default_s` seconds before now."
  def window(input, default_s) do
    to = input.to || DateTime.utc_now()
    {input.from || DateTime.add(to, -default_s, :second), to}
  end

  @doc "The `usr_` id's UUID (`{:ok, nil}` without one)."
  def user_uuid(nil), do: {:ok, nil}

  def user_uuid(id) do
    case Ket.ID.decode(id, "usr") do
      {:ok, bin} -> {:ok, Ecto.UUID.load!(bin)}
      :error -> {:error, Ket.Error.new(:invalid_input, "user_id is a usr_ id")}
    end
  end

  @doc "An insight query's OpenTelemetry or KRM metric spec checked (`:ok` for any other kind): insights.create / update."
  def check_insight(%{"kind" => "otel_metric"} = q) do
    now = DateTime.utc_now()

    with {:ok, _} <-
           Metrics.check(Map.merge(q, %{"from" => DateTime.add(now, -3600), "to" => now})),
         do: :ok
  end

  def check_insight(%{"kind" => "krm_metric"} = q),
    do: with({:ok, _} <- Ket.Krm.Metrics.check_insight(q), do: :ok)

  def check_insight(_query), do: :ok

  @doc "Read options for `Ket.Otel.Read` / `Ket.Otel.Metrics` from the Op's options."
  def read_opts(actor, opts) do
    Keyword.take(opts, [:conn, :database]) ++
      [mask_pii: not Ket.Authz.can?(actor, "pii:read", opts[:target])]
  end
end
