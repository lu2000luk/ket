defmodule Ket.Messaging.Channels do
  @moduledoc """
  Step 11 of the send pipeline (05 §11.3, §11.4): hands one rendered message to its connection's provider.

    * email: `Ket.Messaging.Email` (Swoosh);
    * `webhook`: one `Ket.Webhooks` delivery (`message.sent`) to the connection's endpoint, so `Ket.Webhooks.Deliver`
      signs it (Standard Webhooks) and retries; the provider message id is the `wdl_` id;
    * `slack` / `discord`: `Ket.Alerts.Channels` (incoming webhook, or a Slack bot token and channel);
    * `script:<slug>`: the `messaging.provider.send:<slug>` hook of the deployed script provider
      (`Ket.Messaging.ScriptProviders`, 05 §11.4.1), which may also answer `{:ok, id, %{cost_micros: n}}` and
      `{:rejected, reason, suppress}` (`hard_bounce` or `invalid`: the recipient goes on the suppression list).

  `msg` is the delivery's `message` plus `delivery_id`, `user_id`, `category`, `topic`. The reply is
  `{:ok, provider_message_id}`, `{:retry, reason}` or `{:rejected, reason}`.
  """
  alias Ket.Alerts
  alias Ket.Messaging.{Connection, Connections, Email, ScriptProviders}

  @email ~w(ses postmark resend sendgrid mailgun smtp)

  @doc "Sends `msg` through connection `c` with its decrypted `secrets`."
  @spec send(Connection.t(), map(), map()) ::
          {:ok, String.t()}
          | {:ok, String.t(), map()}
          | {:retry, String.t()}
          | {:rejected, String.t()}
          | {:rejected, String.t(), String.t()}
  def send(%Connection{provider: p} = c, secrets, msg) when p in @email,
    do: Email.send(p, c.config, secrets, msg)

  def send(%Connection{provider: "script:" <> _} = c, _secrets, msg),
    do: ScriptProviders.send(c, msg)

  def send(%Connection{provider: "webhook"} = c, _secrets, msg) do
    with %{} = env <- Ket.Tenancy.get_environment(c.env_id),
         %{} = project <- Ket.Tenancy.get_project(env.project_id),
         {:ok, e} <-
           Connections.webhook_endpoint(project.org_id, c.env_id, c.config["endpoint_id"]) do
      ids = %{org_id: project.org_id, project_id: env.project_id, env_id: c.env_id}
      actor = %{kind: "system", id: "messaging"}

      body =
        Ket.Webhooks.envelope("message.sent", DateTime.utc_now(), ids, actor, webhook_data(msg))

      case Ket.Webhooks.create_delivery(e, msg["delivery_id"], "message.sent", body) do
        {:ok, nil} -> {:ok, msg["delivery_id"]}
        {:ok, wdl} -> {:ok, wdl}
      end
    else
      _ -> {:rejected, "webhook endpoint not found"}
    end
  end

  def send(%Connection{provider: p} = c, secrets, msg) when p in ~w(slack discord) do
    action = secrets |> Map.merge(Map.take(c.config, ["channel"])) |> Map.put("type", p)

    message = %{
      title: msg["subject"] || "",
      text: msg["text"] || "",
      url: msg["url"],
      severity: "info",
      delivery_id: msg["delivery_id"]
    }

    case Alerts.Channels.deliver(action, message) do
      :ok -> {:ok, msg["delivery_id"]}
      {:error, "HTTP 429" <> _ = r} -> {:retry, r}
      {:error, "HTTP 4" <> _ = r} -> {:rejected, r}
      {:error, r} -> {:retry, r}
    end
  end

  def send(%Connection{provider: p}, _secrets, _msg), do: {:rejected, "provider #{p} cannot send"}

  defp webhook_data(msg) do
    msg
    |> Map.take(~w(delivery_id user_id channel category topic subject text html url data vars to))
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end
end
