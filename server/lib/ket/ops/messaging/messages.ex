defmodule Ket.Ops.Messaging.MessagesSend do
  @moduledoc """
  Op `messages.send` (05 §11.3.1, R-28): a transactional send of one template to one user. The send runs in
  `prepare/3`, outside the Op's write transaction (the pipeline's `messaging.beforeSend` hook must not run under the
  app DB's write lock); `run/3` returns its result and writes the audit row.
  """

  alias Ket.{Actor, Error}
  alias Ket.Messaging.Transactional
  alias Ket.Ops.Messaging.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MessagesSendInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        template: %Schema{
          type: :string,
          description: "template key or `tpl_` id (category transactional or operational)"
        },
        user_id: %Schema{type: :string, description: "`usr_` id of the recipient"},
        app_id: %Schema{type: :string, description: "or the recipient's app id"},
        channel: %Schema{
          type: :string,
          description: "the template's channel (checked; default: the template's)"
        },
        connection_id: %Schema{
          type: :string,
          description: "`chn_` id (default: the env's default connection for the channel)"
        },
        vars: %Schema{
          type: :object,
          additionalProperties: true,
          description: "template variables, checked against its vars_schema"
        },
        event: %Schema{
          type: :object,
          additionalProperties: true,
          description: "the triggering event {name, props} for the template's `event`"
        },
        locale: %Schema{type: :string, maxLength: 35},
        idempotency_key: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 255,
          description:
            "same key + same arguments within 24 h returns the first result (replayed: true); different arguments: conflict"
        },
        dry_run: %Schema{
          type: :boolean,
          description: "render the message for the recipient; nothing is sent or recorded"
        }
      },
      required: [:env_id, :template],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MessagesSendOutput",
      type: :object,
      properties: %{
        delivery_id: %Schema{
          type: :string,
          nullable: true,
          description: "`dlv_` id; null on a dry run"
        },
        status: %Schema{
          type: :string,
          enum: ~w(queued deferred suppressed failed dry_run),
          description: "queued: the delivery job sends it; dry_run: nothing was sent"
        },
        reason: %Schema{
          type: :string,
          nullable: true,
          description:
            "why it was suppressed, deferred or failed (no_address, list, hook_cancel, render_error, ...)"
        },
        replayed: %Schema{
          type: :boolean,
          description: "an earlier call with this idempotency_key"
        },
        preview: %Schema{
          type: :object,
          nullable: true,
          description: "dry run: the rendered message",
          properties: %{
            channel: %Schema{type: :string},
            template: %Schema{type: :string},
            version: %Schema{type: :integer},
            locale: %Schema{type: :string, nullable: true},
            subject: %Schema{type: :string, nullable: true},
            preheader: %Schema{type: :string, nullable: true},
            html: %Schema{type: :string, nullable: true},
            text: %Schema{type: :string, nullable: true},
            data: %Schema{
              nullable: true,
              description: "json bodies (webhook): the rendered value"
            },
            unknown_vars: %Schema{type: :integer}
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "messages.send",
    summary: "Send a transactional message to one user",
    description: """
    Sends one transactional or operational template (receipts, password resets, security notices) to one end user
    (user_id or app_id) through the send pipeline: address, suppression list (hard bounce, complaint,
    unsubscribe_all; operational skips it), messaging.beforeSend, render, provider. No consent, topic, frequency
    cap or quiet-hour checks; a marketing template is refused (use journeys or broadcasts). vars must match the
    template's vars_schema; an unknown user is not_found; a user without an address comes back suppressed
    (no_address). Returns at once with status queued (the delivery job sends it, with retries), suppressed,
    deferred or failed and the dlv_ id. Pass idempotency_key on every retryable call: the same key with the same
    arguments within 24 h returns the first result with replayed: true, different arguments are a conflict.
    dry_run renders the message for the recipient without sending. Agents and MCP always need a human approval
    (the card shows the rendered message).
    """,
    permission: "messaging:send",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/messages"},
    risk: :egress,
    toolset: :messaging,
    confirm: :always,
    dry_run: true,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          template: "receipt",
          app_id: "user-42",
          vars: %{"amount" => 4200},
          idempotency_key: "order-1009-receipt"
        },
        output: %{
          delivery_id: "dlv_01h455vb4pex5vsknk084sn02q",
          status: "queued",
          reason: nil,
          replayed: false,
          preview: nil
        },
        note: "a receipt email for one order"
      },
      %{
        input: %{
          env_id: Schemas.env_example(),
          template: "password_reset",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          vars: %{"link" => "https://app.example.com/reset/abc"},
          dry_run: true
        },
        output: %{
          delivery_id: nil,
          status: "dry_run",
          reason: nil,
          replayed: false,
          preview: %{
            channel: "email",
            template: "password_reset",
            version: 3,
            locale: "en",
            subject: "Reset your password",
            preheader: nil,
            html: "<p>Reset it here: https://app.example.com/reset/abc</p>",
            text: "Reset it here: https://app.example.com/reset/abc",
            data: nil,
            unknown_vars: 0
          }
        },
        note: "what the recipient would get"
      }
    ]

  @impl true
  def prepare(_actor, %{dry_run: true}, opts), do: {:ok, opts}

  def prepare(actor, input, opts) do
    with {:ok, out} <- send(actor, input, opts[:target].env),
         do: {:ok, Keyword.put(opts, :sent, out)}
  end

  @impl true
  def run(actor, input, opts) do
    env = opts[:target].env

    cond do
      input.dry_run == true ->
        with {:ok, req} <- request(actor, env, input),
             {:ok, p} <- Transactional.preview(env, req) do
          {:ok, %{delivery_id: nil, status: "dry_run", reason: nil, replayed: false, preview: p},
           :unchanged}
        end

      sent = opts[:sent] ->
        audited(input, sent)

      # inside an outer transaction (prepare/3 skipped)
      true ->
        with {:ok, out} <- send(actor, input, env), do: audited(input, out)
    end
  end

  defp send(actor, input, env) do
    with {:ok, req} <- request(actor, env, input), do: Transactional.send(env, req)
  end

  # the audit row names the template, the recipient and the outcome; vars stay out (they can hold PII)
  defp audited(input, out) do
    {:ok, Map.put(out, :preview, nil),
     %{
       "template" => [nil, input.template],
       "user_id" => [nil, input.user_id || input.app_id],
       "delivery_id" => [nil, out.delivery_id],
       "status" => [nil, out.status],
       "replayed" => [nil, out.replayed]
     }}
  end

  defp request(actor, env, input) do
    with {:ok, user} <- user(env, input) do
      {:ok,
       %{
         template: input.template,
         user_id: user,
         channel: input.channel,
         connection_id: input.connection_id,
         vars: Schemas.plain(input.vars || %{}),
         event: Schemas.plain(input.event),
         locale: input.locale,
         idempotency_key: input.idempotency_key,
         source: source(actor)
       }}
    end
  end

  defp user(env, %{app_id: app}) when is_binary(app),
    do: {:ok, Ket.ID.derive_user(env.id, :app_user, app)}

  defp user(_env, %{user_id: id}) when is_binary(id) do
    if Ket.ID.decode(id, "usr") == :error,
      do: {:error, Error.new(:invalid_input, "user_id must be a usr_ id", %{field: "user_id"})},
      else: {:ok, id}
  end

  defp user(_env, _input),
    do: {:error, Error.new(:invalid_input, "pass user_id or app_id", %{field: "user_id"})}

  # deliveries.source: who asked (05 §11.3.1)
  defp source(%Actor{kind: :script}), do: "script"
  defp source(%Actor{kind: kind}) when kind in [:agent, :mcp], do: "agent"
  defp source(%Actor{via: :mcp}), do: "agent"
  defp source(_actor), do: "api"
end
