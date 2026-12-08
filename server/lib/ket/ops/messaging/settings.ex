defmodule Ket.Ops.Messaging.SettingsView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Messaging.Settings
  alias OpenApiSpex.Schema

  @cap %Schema{
    type: :object,
    properties: %{
      channel: %Schema{type: :string, description: "a channel or * (all channels together)"},
      category: %Schema{type: :string, enum: ~w(marketing transactional operational)},
      max: %Schema{type: :integer, minimum: 1},
      per_ms: %Schema{type: :integer, minimum: 1000, description: "rolling window"},
      window: %Schema{
        type: :string,
        enum: ~w(minute hour day week month year),
        description: "calendar window (UTC), instead of per_ms"
      }
    },
    required: [:channel, :category, :max],
    additionalProperties: false
  }

  @quiet %Schema{
    type: :object,
    properties: %{
      channels: %Schema{type: :array, items: %Schema{type: :string}},
      from: %Schema{type: :string, pattern: "^([01][0-9]|2[0-3]):[0-5][0-9]$"},
      to: %Schema{type: :string, pattern: "^([01][0-9]|2[0-3]):[0-5][0-9]$"},
      fallback_tz: %Schema{
        type: :string,
        nullable: true,
        description: "IANA zone for users without $timezone"
      }
    },
    additionalProperties: false
  }

  @brand %Schema{
    type: :object,
    properties: %{
      logo_url: %Schema{
        type: :string,
        nullable: true,
        maxLength: 2000,
        description: "https image URL"
      },
      accent_color: %Schema{
        type: :string,
        nullable: true,
        pattern: "^#[0-9a-fA-F]{6}$",
        description: "#rrggbb"
      }
    },
    additionalProperties: false,
    description:
      "branding of the hosted preference and unsubscribe pages (they show the project name)"
  }

  @sto %Schema{
    type: :object,
    properties: %{
      events: %Schema{
        type: :array,
        minItems: 1,
        maxItems: 20,
        description: "replaces the list",
        items: %Schema{
          type: :object,
          properties: %{
            event: %Schema{type: :string, minLength: 1, maxLength: 200},
            weight: %Schema{type: :number, minimum: 0, maximum: 100, description: "> 0"}
          },
          required: [:event, :weight],
          additionalProperties: false
        }
      }
    },
    additionalProperties: false,
    description: "broadcast send-time optimization signals: events and weights"
  }

  def cap, do: @cap
  def sto, do: @sto
  def quiet, do: @quiet
  def brand, do: @brand

  OpenApiSpex.schema(%{
    title: "MessagingSettings",
    type: :object,
    properties: %{
      env_id: %Schema{type: :string},
      caps: %Schema{type: :array, items: @cap},
      on_cap: %Schema{type: :string, enum: ~w(drop defer)},
      quiet_hours: @quiet,
      opt_in_everywhere: %Schema{type: :boolean},
      postal_address: %Schema{
        type: :string,
        nullable: true,
        description: "sender's postal address, {{ ket.postal_address }} in marketing emails"
      },
      preference_center: @brand,
      sto: @sto
    }
  })

  def view(env) do
    s = Settings.get(env)

    %{
      env_id: env.id,
      caps: s["caps"],
      on_cap: s["on_cap"],
      quiet_hours: s["quiet_hours"],
      opt_in_everywhere: s["opt_in_everywhere"],
      postal_address: s["postal_address"],
      preference_center: s["preference_center"],
      sto: s["sto"]
    }
  end

  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          caps: [
            %{
              "channel" => "email",
              "category" => "marketing",
              "max" => 3,
              "per_ms" => 604_800_000
            }
          ],
          on_cap: "drop",
          quiet_hours: %{
            "channels" => [],
            "from" => "21:00",
            "to" => "08:00",
            "fallback_tz" => nil
          },
          opt_in_everywhere: false,
          postal_address: "Example Inc, 1 Main St, Springfield",
          preference_center: %{"logo_url" => nil, "accent_color" => "#4f46e5"},
          sto: Settings.defaults()["sto"]
        },
        over
      )
end

defmodule Ket.Ops.Messaging.SettingsGet do
  @moduledoc "Op `messaging_settings.get` (05 §12)."

  alias Ket.Ops.Messaging.{Schemas, SettingsView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MessagingSettingsGetInput",
      type: :object,
      properties: %{env_id: Schemas.env_id()},
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "messaging_settings.get",
    summary: "Read an environment's messaging rules",
    description: """
    Reads the send pipeline's environment rules: frequency caps (per channel or * and category, max per rolling
    per_ms or calendar window), on_cap (drop: suppressed, defer: sent once the cap allows), quiet hours (channels,
    from/to in the user's $timezone or fallback_tz; deferred sends get 0-10 min jitter; email has none by default)
    and opt_in_everywhere (topics default to opted_out for every user until an explicit opt-in), the
    postal_address marketing emails print (CAN-SPAM), and sto: the signal events and weights of broadcast
    send-time optimization (default $message_opened 3, $message_clicked 3, $session_start 1).
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: SettingsView,
    http: {:get, "/api/v1/environments/:env_id/messaging-settings"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example()},
        output: SettingsView.example(),
        note: "one weekly email cap"
      }
    ]

  @impl true
  def run(_actor, _input, opts), do: {:ok, SettingsView.view(opts[:target].env)}
end

defmodule Ket.Ops.Messaging.SettingsUpdate do
  @moduledoc "Op `messaging_settings.update` (05 §12)."

  alias Ket.Messaging.Settings
  alias Ket.Ops.Messaging.{Schemas, SettingsView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MessagingSettingsUpdateInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        caps: %Schema{
          type: :array,
          maxItems: 20,
          items: SettingsView.cap(),
          description: "replaces the list"
        },
        on_cap: %Schema{type: :string, enum: ~w(drop defer)},
        quiet_hours: SettingsView.quiet(),
        opt_in_everywhere: %Schema{type: :boolean},
        postal_address: %Schema{type: :string, nullable: true, maxLength: 500},
        preference_center: SettingsView.brand(),
        sto: SettingsView.sto()
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "messaging_settings.update",
    summary: "Change an environment's messaging rules",
    description: """
    Changes the send pipeline's environment rules (omitted fields are kept; caps replaces the whole list, at most
    20; quiet_hours and preference_center fields merge). Caps and quiet hours apply to marketing sends only;
    transactional and operational sends skip them. A cap needs per_ms (>= 1000) or window, not both. New rules
    apply to the next send decision. preference_center brands the hosted preference and unsubscribe pages.
    sto.events (1-20 {event, weight}, replaced whole) sets the signals broadcast send-time optimization counts.
    """,
    permission: "messaging:admin",
    scope: :environment,
    input: Input,
    output: SettingsView,
    http: {:patch, "/api/v1/environments/:env_id/messaging-settings"},
    risk: :write,
    toolset: :messaging,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          quiet_hours: %{
            channels: ["slack", "discord"],
            from: "21:00",
            to: "08:00",
            fallback_tz: "Europe/Rome"
          }
        },
        output:
          SettingsView.example(%{
            caps: [],
            quiet_hours: %{
              "channels" => ["slack", "discord"],
              "from" => "21:00",
              "to" => "08:00",
              "fallback_tz" => "Europe/Rome"
            }
          }),
        note: "no Slack or Discord messages at night"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    # re-read under lock: `settings` is rewritten whole, a stale copy would revert a concurrent change
    env = Ket.Tenancy.lock_environment(opts[:target].env)
    old = Settings.get(env)
    changes = input |> Ket.Op.params() |> Map.delete(:env_id) |> Schemas.plain()

    with {:ok, new} <- Settings.merge(old, changes),
         {:ok, env} <-
           Ket.Tenancy.update_environment(env, %{
             settings: Map.put(env.settings || %{}, "messaging", new)
           }) do
      {:ok, SettingsView.view(env), %{messaging: [old, new]}}
    end
  end
end
