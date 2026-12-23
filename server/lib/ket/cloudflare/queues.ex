defmodule Ket.Cloudflare.Queues do
  @moduledoc """
  The queues tracked workers consume (28 §19 idea 9, #587): `list/2` reads an account's queues, `read/4` one queue's
  backlog and retries of the last minutes as gauges on the consumer's monitor:

    * `cloudflare.queue.backlog` (`{message}`): messages waiting, on average;
    * `cloudflare.queue.retries` (`{retry}`): retries per message handled, on average.

  https://developers.cloudflare.com/queues/observability/metrics/ and
  https://developers.cloudflare.com/api/resources/queues/methods/list/
  """
  alias Ket.Cloudflare.{Client, Queries, TokenCheck}

  @type queue :: %{String.t() => term()}

  @doc "The account's queues with the workers that consume them: maps with `id`, `name` and `workers`."
  @spec list(String.t(), String.t()) :: {:ok, [queue()]} | {:error, Ket.Error.t()}
  def list(token, account) do
    opts = [permission: TokenCheck.permissions().queues_read]

    with {:ok, rows, _} <- Client.list(token, ["accounts", account, "queues"], opts) do
      queues =
        for %{"queue_id" => id} = q <- rows, workers = consumers(q), workers != [] do
          %{"id" => id, "name" => q["queue_name"] || id, "workers" => Enum.uniq(workers)}
        end

      {:ok, queues}
    end
  end

  defp consumers(q) do
    for %{} = c <- List.wrap(q["consumers"]),
        name = c["script"] || c["script_name"] || c["service"],
        do: name
  end

  @doc "The series of queue `q` for the tracked worker `w` from the window `{from, to}` (ms)."
  @spec read(String.t(), map(), queue(), {integer(), integer()}) ::
          {:ok, [map()]} | {:error, Ket.Error.t()}
  def read(token, w, q, {from, to}) do
    vars = %{"account" => w.account, "queue" => q["id"], "since" => iso(from), "until" => iso(to)}
    opts = [permission: TokenCheck.permissions().analytics_read]

    with {:ok, data, _} <- Client.graphql(token, Queries.text(:queue), vars, opts) do
      account = data |> get_in(["viewer", "accounts"]) |> List.wrap() |> List.first() || %{}

      labels = %{
        "cloudflare.account" => w.account,
        "cloudflare.script" => w.script,
        "cloudflare.queue" => q["name"]
      }

      items =
        for {dataset, field, name, unit} <- [
              {"queueBacklogAdaptiveGroups", "messages", "cloudflare.queue.backlog", "{message}"},
              {"queueMessageOperationsAdaptiveGroups", "retryCount", "cloudflare.queue.retries",
               "{retry}"}
            ],
            v = avg(account[dataset], field),
            do: %{name: name, kind: "gauge", unit: unit, labels: labels, points: [{to, v}]}

      {:ok, items}
    end
  end

  defp avg([%{"avg" => %{} = avg} | _], field) when is_map_key(avg, field) do
    if is_number(avg[field]), do: avg[field]
  end

  defp avg(_, _), do: nil

  defp iso(ms), do: ms |> div(1000) |> DateTime.from_unix!() |> DateTime.to_iso8601()
end
