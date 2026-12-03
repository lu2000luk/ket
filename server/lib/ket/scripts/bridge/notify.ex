defmodule Ket.Scripts.Bridge.Notify do
  @moduledoc """
  Bridge op `notify.send`, `utils.notify(integration, {title, text, severity?, url?, dedupKey?})` (12 §2.5): sends
  one message through a `notification_channel` integration visible in the invocation's environment
  (`Ket.Integrations.deliver/3`). Background and durable hooks only: a sync request-path hook gets
  `forbidden_capability` (reason `notify`). With the deployment's manifest the integration must be listed in
  `capabilities({notify: ["<name>"]})` (or `"*"`, or `capabilities("all")`). A delivery failure is the result
  `{ok: false, error}`, not a bridge error, so a script decides what to do with it.
  """
  alias Ket.Error
  alias Ket.Scripts.Capabilities

  @severities ~w(critical error warning info)

  @doc "Handler of `notify.send`: `{integration, title, text, severity?, url?, dedup_key?}`."
  def send(call, %{"integration" => name} = args) when is_binary(name) do
    with :ok <- off_request_path(call),
         :ok <- granted(call, name),
         {:ok, msg} <- message(args) do
      target = %{org_id: call.org_id, project_id: call.project_id, env_id: call.env_id}

      case Ket.Integrations.deliver(target, name, msg) do
        :ok -> {:ok, %{ok: true}}
        {:error, %Error{code: c} = e} when c in [:not_found, :forbidden] -> {:error, e}
        {:error, %Error{message: m}} -> {:ok, %{ok: false, error: m}}
      end
    end
  end

  def send(_call, _args),
    do: {:error, Error.new(:invalid_input, "notify needs an integration name")}

  defp off_request_path(%{request_path: true}),
    do:
      {:error,
       Error.new(
         :forbidden_capability,
         "utils.notify is not available on the request path: use a .background or durable hook",
         %{reason: "notify", capability: "notify"}
       )}

  defp off_request_path(_call), do: :ok

  defp granted(call, name) do
    case call[:grants] do
      g when is_map(g) ->
        cond do
          Capabilities.all?(g) -> :ok
          g["notify"] == "*" -> :ok
          is_list(g["notify"]) and name in g["notify"] -> :ok
          true -> deny(name)
        end

      _ ->
        :ok
    end
  end

  defp deny(name),
    do:
      {:error,
       Error.new(:forbidden_capability, "this deployment was not granted notify: #{name}", %{
         reason: "notify",
         capability: "notify: #{name}"
       })}

  defp message(args) do
    title = args["title"]
    text = args["text"]
    sev = args["severity"] || "info"

    url = args["url"]

    with :ok <- check(str?(title, 1, 500), "notify needs title (1..500 bytes)"),
         :ok <- check(str?(text, 0, 16_000), "notify needs text (at most 16000 bytes)"),
         :ok <- check(sev in @severities, "severity is one of #{Enum.join(@severities, ", ")}"),
         :ok <- check(is_nil(url) or str?(url, 0, 2048), "url is a string") do
      {:ok,
       %{
         title: title,
         text: text,
         severity: sev,
         url: url,
         dedup_key: args["dedup_key"] || args["dedupKey"],
         action: :trigger,
         data: %{
           "type" => "script.notify",
           "title" => title,
           "text" => text,
           "severity" => sev,
           "url" => url
         }
       }}
    end
  end

  defp str?(v, min, max), do: is_binary(v) and byte_size(v) in min..max

  defp check(true, _msg), do: :ok
  defp check(false, msg), do: {:error, Error.new(:invalid_input, msg)}
end
