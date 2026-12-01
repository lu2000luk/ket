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
      country: %Schema{type: :string, nullable: true, description: "latest non-empty country"},
      os: %Schema{
        type: :array,
        items: os_entry(),
        description: "the user's platforms, one per OS name, latest use first (at most 20)"
      },
      last_os: %Schema{
        type: :string,
        nullable: true,
        deprecated: true,
        description:
          "deprecated: the latest raw OS string (the scalar `os` before the list); use `os`"
      },
      app_version: %Schema{
        type: :string,
        nullable: true,
        description: "latest non-empty app version"
      },
      properties: %Schema{type: :object, additionalProperties: true}
    }
  end

  @doc false
  # one entry of a user's `os` list (`Ket.Query.Platforms.entries/1`)
  def os_entry do
    nullable = %Schema{type: :string, nullable: true}

    %Schema{
      type: :object,
      properties: %{
        name: %Schema{
          type: :string,
          description:
            "android, ios, win32, macos, linux, chromeos, windows_phone, another OS lower-cased, server or unknown"
        },
        type: %Schema{type: :string, enum: ["mobile", "desktop", "server", "other"]},
        last_use: %Schema{type: :string, format: :"date-time"},
        first_use: %Schema{type: :string, format: :"date-time"},
        event_count: %Schema{type: :integer},
        os_version: nullable,
        associated_client: %Schema{
          type: :object,
          description: "the latest client on this OS: a browser, an app SDK or a server SDK",
          properties: %{
            kind: %Schema{type: :string, enum: ["browser", "app", "server", "unknown"]},
            lib: nullable,
            lib_version: nullable,
            browser: nullable,
            browser_version: nullable,
            app_version: nullable,
            device_model: nullable
          }
        }
      }
    }
  end

  @doc false
  def example_os do
    [
      %{
        name: "ios",
        type: "mobile",
        last_use: "2026-03-01T10:00:00.000Z",
        first_use: "2026-02-01T10:00:00.000Z",
        event_count: 300,
        os_version: "19.1",
        associated_client: %{
          kind: "app",
          lib: "ket-swift",
          lib_version: "1.2.0",
          browser: nil,
          browser_version: nil,
          app_version: "2.1.0",
          device_model: "iPhone17,1"
        }
      },
      %{
        name: "macos",
        type: "desktop",
        last_use: "2026-02-20T09:00:00.000Z",
        first_use: "2026-02-01T10:05:00.000Z",
        event_count: 40,
        os_version: "15.2",
        associated_client: %{
          kind: "browser",
          lib: "web",
          lib_version: "1.0.0",
          browser: "Safari",
          browser_version: "18.2",
          app_version: "2.1.0",
          device_model: nil
        }
      }
    ]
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
