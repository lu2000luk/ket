defmodule Ket.Messaging.Transactional do
  @moduledoc """
  Transactional sends (05 §11.3.1, R-28): one template to one user through the send pipeline, for the Op
  `messages.send` (sk/sat keys, scripts through the bridge op, the dashboard, agents and MCP with a confirmation).

    * The template must be `transactional` or `operational`; a `marketing` one is `invalid_input` (reason
      `category`): marketing reaches users through journeys and broadcasts, where caps and quiet hours apply.
    * `vars` is checked against the template's `vars_schema`; an unknown user (no events, no properties) is
      `not_found`; a user without an address is `suppressed` / `no_address` (no error, so retries do not loop).
    * `idempotency_key` is claimed in `Ket.Idempotency` (scope `messages.send:<env_id>`, 24 h): the same key with the
      same arguments returns the first result with `replayed: true`, different arguments are a `conflict`. The
      pipeline's step-1 dedupe key is `sha256(env, "messages.send", key)`, so a retry after a timeout never sends twice.
    * `preview/2` renders the message for the recipient without sending (the dry run behind the agent/MCP
      confirmation card).
  """
  alias Ket.Error
  alias Ket.Messaging.{Send, Templates}
  alias Ket.Users.Read, as: UsersRead

  @categories ~w(transactional operational)

  @type request :: %{
          required(:template) => String.t(),
          required(:user_id) => String.t(),
          optional(:channel) => String.t() | nil,
          optional(:connection_id) => String.t() | nil,
          optional(:vars) => map() | nil,
          optional(:event) => map() | nil,
          optional(:locale) => String.t() | nil,
          optional(:idempotency_key) => String.t() | nil,
          optional(:source) => String.t()
        }

  @doc """
  Sends `req` in `env`: `{:ok, %{delivery_id, status, reason, replayed}}` (status `queued`, `deferred`,
  `suppressed` or `failed`) or an error.
  """
  @spec send(map(), request()) :: {:ok, Send.result()} | {:error, Error.t()}
  def send(env, %{idempotency_key: key} = req) when is_binary(key) do
    scope = "messages.send:" <> env.id
    now = DateTime.utc_now()

    case Ket.Idempotency.begin(scope, key, hash(req), now) do
      :new -> claimed(env, req, scope, key, now)
      {:replay, _status, body} -> {:ok, replayed(body)}
      {:error, %Error{}} = e -> e
    end
  end

  def send(env, req), do: deliver(env, req)

  defp claimed(env, req, scope, key, now) do
    case deliver(env, req) do
      {:ok, out} = ok ->
        Ket.Idempotency.finish(scope, key, now, 200, Jason.encode!(out))
        ok

      {:error, _} = e ->
        # a refused request is not kept: fixed arguments may reuse the key
        Ket.Idempotency.release(scope, key, now)
        e
    end
  rescue
    e ->
      Ket.Idempotency.release(scope, key, now)
      reraise e, __STACKTRACE__
  end

  defp deliver(env, req) do
    with {:ok, t, _v} <- template(env, req),
         {:ok, profile} <- profile(env, req.user_id) do
      Send.deliver(%Send{
        env_id: env.id,
        user_id: req.user_id,
        channel: req[:channel] || t.channel,
        connection_id: req[:connection_id],
        template_id: t.id,
        profile: profile,
        vars: req[:vars] || %{},
        event: req[:event],
        locale: req[:locale],
        source: req[:source] || "api",
        idempotency_key: dedupe_key(env, req[:idempotency_key])
      })
    end
  end

  @doc """
  Renders `req` for its recipient without sending or recording anything: `{:ok, %{channel, template, version,
  locale, subject, preheader, html, text, data, unknown_vars}}`. The same checks as `send/2` apply.
  """
  @spec preview(map(), request()) :: {:ok, map()} | {:error, Error.t()}
  def preview(env, req) do
    with {:ok, t, v} <- template(env, req),
         :ok <- same_channel(t, req[:channel]),
         {:ok, profile} <- profile(env, req.user_id),
         {:ok, m} <-
           Templates.render(
             t,
             v,
             %{
               env_id: env.id,
               user_id: req.user_id,
               profile: profile,
               vars: req[:vars] || %{},
               event: req[:event],
               locale: req[:locale],
               topic: Templates.topic_key(t)
             },
             rewrite: false
           ) do
      {:ok,
       %{
         channel: t.channel,
         template: t.key,
         version: v.version,
         locale: m["locale"],
         subject: m["subject"],
         preheader: m["preheader"],
         html: m["html"],
         text: m["text"],
         data: m["data"],
         unknown_vars: m["unknown_vars"] || 0
       }}
    end
  end

  # the live template, its version for the env, a transactional category and valid vars
  defp template(env, req) do
    with {:ok, t, v} <- Templates.for_send(env, req.template),
         :ok <- category(t),
         :ok <- Templates.check_vars(t, req[:vars] || %{}),
         do: {:ok, t, v}
  end

  defp category(%{category: c}) when c in @categories, do: :ok

  defp category(t),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "template #{t.key} is a #{t.category} template: messages.send sends transactional or operational " <>
           "templates only (marketing goes through journeys and broadcasts)",
         %{field: "template", reason: "category"}
       )}

  defp same_channel(_t, nil), do: :ok
  defp same_channel(%{channel: ch}, ch), do: :ok

  defp same_channel(t, _ch),
    do:
      {:error,
       Error.new(:invalid_input, "template #{t.key} is a #{t.channel} template", %{
         field: "channel"
       })}

  defp profile(env, user_id) do
    case read_profile(env.id, user_id) do
      {:ok, p} ->
        {:ok, p}

      {:error, %Error{code: :not_found}} ->
        {:error, Error.new(:not_found, "user not found", %{field: "user"})}

      {:error, %Error{code: :invalid_input}} ->
        {:error, Error.new(:invalid_input, "user must be a usr_ id", %{field: "user"})}

      _ ->
        {:error, Error.new(:unavailable, "the user's profile could not be read; retry later")}
    end
  end

  # shortcut: tests swap the analytics read through `config :ket, Ket.Messaging.Transactional, read_profile: fun`
  # (a 3-arity fun like `Ket.Users.Read.get/3`); drop it when the messaging tests get a ClickHouse fixture
  defp read_profile(env_id, user_id) do
    fun = Application.get_env(:ket, __MODULE__, [])[:read_profile] || (&UsersRead.get/3)
    fun.(env_id, user_id, op: "messages.send")
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp dedupe_key(_env, nil), do: nil

  defp dedupe_key(env, key),
    do: Base.encode16(:crypto.hash(:sha256, [env.id, 0, "messages.send", 0, key]), case: :lower)

  # what makes two calls "the same request": every argument except the key and the source
  defp hash(req) do
    req
    |> Map.take([:template, :user_id, :channel, :connection_id, :vars, :event, :locale])
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
  end

  defp replayed(body) do
    m = Jason.decode!(body)

    %{
      delivery_id: m["delivery_id"],
      status: m["status"],
      reason: m["reason"],
      replayed: true
    }
  end
end
