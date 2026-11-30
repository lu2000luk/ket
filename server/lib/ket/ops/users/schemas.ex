defmodule Ket.Ops.Users.Schemas do
  @moduledoc false
  # Shared schemas of the users read Ops (users.list, users.get, users.timeline, events.list).
  alias Ket.Ops.Insights.Query
  alias Ket.Query.Ast.Filter
  alias OpenApiSpex.Schema

  @doc false
  def summary_props do
    %{
      user_id: %Schema{type: :string, description: "canonical `usr_` id"},
      app_user_id: %Schema{type: :string, nullable: true, description: "latest app user id"},
      first_seen: %Schema{type: :string, format: :"date-time", nullable: true},
      last_seen: %Schema{type: :string, format: :"date-time", nullable: true},
      event_count: %Schema{type: :integer, description: "non-bot events, merged ids included"},
      country: %Schema{type: :string, nullable: true},
      os: %Schema{type: :string, nullable: true},
      app_version: %Schema{type: :string, nullable: true},
      properties: %Schema{type: :object, additionalProperties: true}
    }
  end

  @doc false
  def filters(description),
    do: %Schema{
      type: :array,
      maxItems: 20,
      items: Filter.schema(),
      description: description
    }

  @doc false
  def event_row do
    nullable = %Schema{type: :string, nullable: true}

    %Schema{
      type: :object,
      properties: %{
        uuid: %Schema{type: :string},
        event: %Schema{type: :string},
        ts: %Schema{type: :string, format: :"date-time"},
        distinct_id: %Schema{type: :string},
        user_id: %Schema{type: :string, description: "canonical `usr_` id"},
        session_id: nullable,
        properties: %Schema{type: :object, additionalProperties: true},
        os: nullable,
        os_version: nullable,
        browser: nullable,
        browser_version: nullable,
        device_type: nullable,
        device_model: nullable,
        country: nullable,
        city: nullable,
        pathname: nullable,
        url: nullable,
        screen_name: nullable,
        app_version: nullable,
        lib: nullable,
        is_bot: %Schema{type: :boolean}
      }
    }
  end

  @doc false
  def example_event do
    %{
      uuid: "0190f6a0-1111-7000-8000-000000000001",
      event: "checkout",
      ts: "2026-03-01T10:00:00.000Z",
      distinct_id: "42",
      user_id: "usr_01h455vb4pex5vsknk084sn02q",
      session_id: nil,
      properties: %{"plan" => "pro"},
      os: "iOS",
      os_version: "18.0",
      browser: nil,
      browser_version: nil,
      device_type: "mobile",
      device_model: "iPhone",
      country: "DE",
      city: nil,
      pathname: nil,
      url: nil,
      screen_name: "Cart",
      app_version: "2.1.0",
      lib: "ket-swift",
      is_bot: false
    }
  end

  @doc false
  # the common `Ket.Users.Read` opts of an Op call
  def read_opts(opts, extra) do
    [
      conn: opts[:conn],
      canon_fn: opts[:canon_fn],
      database: Query.database(),
      mask: opts[:mask_pii]
    ] ++ extra
  end
end
