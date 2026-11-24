defmodule Ket.Crashes.IssueState do
  @moduledoc """
  The issue state machine (06 §2.7.1, §2.7.2), pure:

      unresolved --resolve(now | in_release R | in_next_release)--> resolved --regression--> unresolved
      unresolved --ignore(forever | until_count N | until_date D | until_users N)--> ignored --unignore / met--> unresolved

  `update/3` turns an `issues.update` request into the changed fields and activity entries; `regression/3` decides
  whether new occurrences reopen a resolved issue:

    * resolved `now`: an occurrence later than `resolved_at` + 60 s (grace for in-flight events);
    * `in_release R`: an occurrence after `resolved_at` from a release ordered after R;
    * `in_next_release`: stored with the issue's release at resolve time (`release`); an occurrence after
      `resolved_at` from a newer release regresses, those from that release or older do not. Without a known
      release it is stored as `now`.

  `substatus`: `new` for 7 days after first seen, `regressed` after a regression, else `ongoing` (the
  `Ket.Crashes.Jobs.IgnoreConditions` sweep ages them).
  """
  alias Ket.Error

  @resolve_modes ~w(now in_release in_next_release)
  @ignore_modes ~w(forever until_count until_date until_users)
  @grace_ms 60_000
  @max_window_s 30 * 86_400
  @levels ~w(debug info warning error fatal)

  @doc """
  The changes of `params` (`status`, `resolution` `%{mode, release}`, `ignore` `%{mode, count, until, window_s}`,
  `assignee_member_id`, `priority_override`; a key present with nil clears the last two) on `issue` at `now`:
  `{:ok, changes, activities}` (`activities` = `[{kind, data}]`) or an `invalid_input` error.
  """
  @spec update(map(), map(), DateTime.t()) ::
          {:ok, map(), [{String.t(), map()}]} | {:error, Error.t()}
  def update(issue, params, now) do
    with {:ok, status_changes, status_acts} <- status(issue, params, now),
         {:ok, assign_changes, assign_acts} <- assign(issue, params),
         {:ok, prio_changes, prio_acts} <- priority(issue, params) do
      {:ok, status_changes |> Map.merge(assign_changes) |> Map.merge(prio_changes),
       status_acts ++ assign_acts ++ prio_acts}
    end
  end

  defp status(issue, params, now) do
    case target(params) do
      nil -> {:ok, %{}, []}
      "resolved" -> resolve(issue, params[:resolution] || %{}, now)
      "ignored" -> ignore(issue, params[:ignore] || %{}, now)
      "unresolved" -> unresolve(issue)
      other -> invalid("unknown status #{inspect(other)}")
    end
  end

  # the status a request moves to: explicit, or implied by a resolution or ignore condition
  defp target(%{status: s}) when is_binary(s), do: s
  defp target(%{resolution: %{}}), do: "resolved"
  defp target(%{ignore: %{}}), do: "ignored"
  defp target(_params), do: nil

  defp resolve(issue, r, now) do
    r = Map.new(r, fn {k, v} -> {to_string(k), v} end)

    with {:ok, res} <- resolution(r["mode"] || "now", r["release"], issue) do
      changes = %{
        status: "resolved",
        resolution: res,
        resolved_at: now,
        ignore_condition: nil,
        ignored_at: nil
      }

      {:ok, changes,
       [{"status", %{"from" => issue.status, "to" => "resolved", "resolution" => res}}]}
    end
  end

  defp resolution("now", _rel, _issue), do: {:ok, %{"mode" => "now"}}

  defp resolution("in_release", rel, _issue)
       when is_binary(rel) and rel != "" and byte_size(rel) <= 200,
       do: {:ok, %{"mode" => "in_release", "release" => rel}}

  defp resolution("in_release", _rel, _issue),
    do: invalid("in_release needs a release (1..200 bytes)")

  defp resolution("in_next_release", _rel, issue), do: {:ok, next_release(issue)}

  defp resolution(mode, _rel, _issue),
    do:
      invalid(
        "resolution mode must be one of #{Enum.join(@resolve_modes, ", ")}, not #{inspect(mode)}"
      )

  defp next_release(%{last_release: rel}) when is_binary(rel) and rel != "",
    do: %{"mode" => "in_next_release", "release" => rel}

  defp next_release(_issue), do: %{"mode" => "now"}

  defp ignore(issue, i, now) do
    i = Map.new(i, fn {k, v} -> {to_string(k), v} end)

    with {:ok, condition} <- ignore_condition(i, now) do
      changes = %{
        status: "ignored",
        ignore_condition: condition,
        ignored_at: now,
        resolution: nil,
        resolved_at: nil
      }

      {:ok, changes,
       [{"status", %{"from" => issue.status, "to" => "ignored", "ignore" => condition}}]}
    end
  end

  defp ignore_condition(i, now) do
    since = DateTime.to_iso8601(now)

    case i["mode"] || "forever" do
      "forever" -> {:ok, %{"mode" => "forever", "since" => since}}
      "until_date" -> until_date(i["until"], now, since)
      mode when mode in @ignore_modes -> until_count(mode, i["count"], i["window_s"], since)
      _ -> invalid("ignore mode must be one of #{Enum.join(@ignore_modes, ", ")}")
    end
  end

  defp until_count(mode, count, _window, _since) when not is_integer(count) or count < 1,
    do: invalid("#{mode} needs a count >= 1")

  defp until_count(_mode, _count, window, _since)
       when not is_nil(window) and not (is_integer(window) and window in 60..@max_window_s),
       do: invalid("window_s must be 60..#{@max_window_s}")

  defp until_count(mode, count, window, since),
    do: {:ok, %{"mode" => mode, "count" => count, "window_s" => window, "since" => since}}

  defp until_date(until, now, since) do
    case parse_time(until) do
      %DateTime{} = at ->
        if DateTime.compare(at, now) == :gt,
          do:
            {:ok, %{"mode" => "until_date", "until" => DateTime.to_iso8601(at), "since" => since}},
          else: invalid("until must be in the future")

      nil ->
        invalid("until_date needs `until` (RFC 3339)")
    end
  end

  defp parse_time(%DateTime{} = at), do: at

  defp parse_time(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, at, _} -> at
      _ -> nil
    end
  end

  defp parse_time(_), do: nil

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}

  defp unresolve(issue) do
    changes = %{
      status: "unresolved",
      substatus: if(issue.substatus == "new", do: "new", else: "ongoing"),
      resolution: nil,
      resolved_at: nil,
      ignore_condition: nil,
      ignored_at: nil
    }

    {:ok, changes, [{"status", %{"from" => issue.status, "to" => "unresolved"}}]}
  end

  defp assign(issue, params) do
    case Map.fetch(params, :assignee_member_id) do
      {:ok, a} when a != issue.assignee_member_id ->
        {:ok, %{assignee_member_id: a},
         [{"assign", %{"from" => issue.assignee_member_id, "to" => a}}]}

      _ ->
        {:ok, %{}, []}
    end
  end

  defp priority(issue, params) do
    case Map.fetch(params, :priority_override) do
      {:ok, p} when p == issue.priority_override ->
        {:ok, %{}, []}

      {:ok, p} when is_nil(p) or (is_integer(p) and p in 1..5) ->
        {:ok, %{priority_override: p},
         [{"priority", %{"from" => issue.priority_override, "to" => p}}]}

      {:ok, _} ->
        invalid("priority_override must be 1..5 or null")

      :error ->
        {:ok, %{}, []}
    end
  end

  @doc """
  Whether the occurrences summarized by `seen` (`last_ts`, `last_release`, `releases: %{release => latest ts}`)
  reopen `issue`: `{release, ts}` of the regressing occurrence, or nil. `compare.(a, b)` orders releases
  (`Ket.Crashes.Releases.compare/3`).
  """
  @spec regression(map(), map(), (String.t(), String.t() -> :gt | :eq | :lt)) ::
          {String.t() | nil, DateTime.t()} | nil
  def regression(%{status: "resolved"} = issue, seen, compare) do
    case issue.resolution do
      %{"mode" => mode, "release" => r}
      when mode in ["in_release", "in_next_release"] and is_binary(r) ->
        Enum.find(seen.releases, &newer?(&1, r, issue.resolved_at, compare))

      _ ->
        if after?(seen.last_ts, issue.resolved_at, @grace_ms),
          do: {blank(seen.last_release), seen.last_ts}
    end
  end

  def regression(_issue, _seen, _compare), do: nil

  # an occurrence after the resolve from a release ordered after the resolution's
  defp newer?({rel, ts}, r, resolved_at, compare),
    do: rel != "" and after?(ts, resolved_at, 0) and compare.(rel, r) == :gt

  @doc "The fields a regression at `now` changes, and its activity data."
  @spec regressed(map(), {String.t() | nil, DateTime.t()}, DateTime.t()) :: {map(), map()}
  def regressed(issue, {release, _ts}, now) do
    {%{
       status: "unresolved",
       substatus: "regressed",
       regressed_at: now,
       resolution: nil,
       resolved_at: nil
     }, %{"release" => release, "resolution" => issue.resolution}}
  end

  defp after?(_ts, nil, _grace), do: true
  defp after?(ts, at, grace), do: DateTime.diff(ts, at, :millisecond) > grace

  defp blank(""), do: nil
  defp blank(r), do: r

  @doc "The more severe of two levels."
  @spec worst(String.t() | nil, String.t()) :: String.t()
  def worst(nil, b), do: b

  def worst(a, b) do
    if rank(b) > rank(a), do: b, else: a
  end

  defp rank(level), do: Enum.find_index(@levels, &(&1 == level)) || -1
end
