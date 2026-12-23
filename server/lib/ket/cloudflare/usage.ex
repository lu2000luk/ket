defmodule Ket.Cloudflare.Usage do
  @moduledoc """
  What the Workers of an account used this month and about what that costs (28 §19 idea 8, #587).

    * requests and CPU time come from Cloudflare's analytics (one query per account), over the calendar month in UTC;
    * the observability volume is what Ket received from the account's destinations since the month began, or since Ket
      began to count: Cloudflare has no documented API for its own number;
    * `estimate/1` prices them with `priv/cloudflare/pricing.json`, Cloudflare's published Workers Paid prices on the
      date in that file. **Approximate**: it knows no contract, no other product and no sampling at Cloudflare.

  The poller writes them every `KET_CLOUDFLARE_USAGE_EVERY_S` as gauges of the account's monitor (`cf.account.<id>`):
  `cloudflare.usage.requests`, `.cpu_time`, `.observability_bytes` and `.cost_estimate`, each a running total of the
  month. `cloudflare_usage.get` reads them at once.
  """
  alias Ket.Cloudflare.{Client, Destinations, Queries, TokenCheck}

  @file_path Path.expand("../../../priv/cloudflare/pricing.json", __DIR__)
  @external_resource @file_path
  @pricing @file_path |> File.read!() |> Jason.decode!()

  @type t :: map()

  @doc "The dated price table."
  @spec pricing() :: map()
  def pricing, do: @pricing

  @doc """
  The usage of `account` in the month of `now` (ms). `state` is what this returned before (its counters' start of the
  month): string keys `month`, `from_bytes`, `requests`, `cpu_ms`, `bytes`, `at`.
  """
  @spec read(String.t(), String.t(), String.t(), map() | nil, integer()) ::
          {:ok, t()} | {:error, Ket.Error.t()}
  def read(token, install_id, account, state, now) do
    at = DateTime.from_unix!(div(now, 1000))
    start = %{at | day: 1, hour: 0, minute: 0, second: 0}
    month = at |> DateTime.to_date() |> Date.to_iso8601() |> String.slice(0, 7)

    vars = %{
      "account" => account,
      "since" => DateTime.to_iso8601(start),
      "until" => DateTime.to_iso8601(at)
    }

    opts = [permission: TokenCheck.permissions().analytics_read]

    with {:ok, data, _} <- Client.graphql(token, Queries.text(:usage), vars, opts) do
      sum = sum(data)

      received =
        for(
          d <- Destinations.of_install(install_id),
          # a Tail Worker is no part of Cloudflare's observability volume
          d.account_id == account and d.mode == :api,
          do: d.bytes
        )
        |> Enum.sum()

      # a counter that went back lost a destination: it starts again
      from =
        case state do
          %{"month" => ^month, "from_bytes" => from} when from <= received -> from
          _ -> received
        end

      {:ok,
       %{
         "month" => month,
         "from_bytes" => from,
         "requests" => sum["requests"] || 0,
         "cpu_ms" => div(round(sum["cpuTimeUs"] || 0), 1000),
         "bytes" => received - from,
         "at" => now
       }}
    end
  end

  defp sum(%{"viewer" => %{"accounts" => [%{"workersInvocationsAdaptive" => [row | _]} | _]}}),
    do: row["sum"] || %{}

  defp sum(_), do: %{}

  @doc "The month's estimate in dollars: `%{total, base, requests, cpu, observability}`."
  @spec estimate(t()) :: %{atom() => float()}
  def estimate(u) do
    p = @pricing

    parts = %{
      base: p["monthly"] / 1,
      requests: over(u["requests"], p["requests"]),
      cpu: over(u["cpu_ms"], p["cpu_ms"]),
      observability: over(u["bytes"], p["observability_bytes"])
    }

    parts
    |> Map.put(:total, parts |> Map.values() |> Enum.sum())
    |> Map.new(fn {k, v} -> {k, Float.round(v, 4)} end)
  end

  defp over(n, %{"included" => free, "per" => per, "price" => price}),
    do: max(n - free, 0) / per * price

  @doc "The usage as KRM gauges of the account's monitor."
  @spec series(String.t(), t()) :: [map()]
  def series(account, u) do
    for {name, unit, v} <- [
          {"requests", "{request}", u["requests"]},
          {"cpu_time", "ms", u["cpu_ms"]},
          {"observability_bytes", "By", u["bytes"]},
          {"cost_estimate", "USD", estimate(u).total}
        ] do
      %{
        name: "cloudflare.usage." <> name,
        kind: "gauge",
        unit: unit,
        labels: %{"cloudflare.account" => account},
        points: [{u["at"], v}]
      }
    end
  end

  @doc "What `cloudflare_usage.get` shows."
  @spec view(String.t(), t()) :: map()
  def view(account, u) do
    %{
      account_id: account,
      month: u["month"],
      requests: u["requests"],
      cpu_ms: u["cpu_ms"],
      observability_bytes: u["bytes"],
      estimate: estimate(u),
      read_at: u["at"] |> div(1000) |> DateTime.from_unix!()
    }
  end
end
