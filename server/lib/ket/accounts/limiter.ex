defmodule Ket.Accounts.Limiter do
  @moduledoc """
  Password-check guard for dashboard logins and re-auth (01 §4.4), the same rules as `Ket.Git.Auth`: at most 10
  failures per (ip, email) and 30 per ip in a 5 minute window (a `2fa:` key also 20 per account from any ip),
  and `max(2, dirty CPU schedulers / 2)` Argon2 checks at once per node; past either a check is refused
  (`rate_limited`) without hashing. Per node, in ETS.
  """
  use GenServer

  @table :ket_accounts_limiter
  @window_ms 5 * 60_000
  @max_failures 10
  @max_ip_failures 30
  # TOTP guesses: the caller already knows the password, so cap the account across ips
  @max_account_failures 20
  @sweep_ms 60_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @impl true
  def init(_) do
    :ets.new(@table, [:set, :named_table, :public, write_concurrency: true])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, st) do
    now = now()
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", now}], [true]}])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, st}
  end

  @doc """
  Runs `fun` (an Argon2 check returning `{:ok, _}` or `{:error, _}`) for `ip`/`email` unless limited; an error
  result counts as a failure. `{:error, :rate_limited}` when refused.
  """
  @spec check(String.t(), String.t(), (-> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def check(ip, email, fun) do
    email = String.downcase(email)

    cond do
      over?({:fail, ip, email}, @max_failures) or over?({:fail_ip, ip}, @max_ip_failures) or
          over?({:fail_acct, email}, @max_account_failures) ->
        {:error, :rate_limited}

      not take_slot() ->
        {:error, :rate_limited}

      true ->
        try do
          with {:error, _} = err <- fun.() do
            bump({:fail, ip, email})
            bump({:fail_ip, ip})
            if String.starts_with?(email, "2fa:"), do: bump({:fail_acct, email})
            err
          end
        after
          :ets.update_counter(@table, :slots, {2, -1})
        end
    end
  end

  @doc false
  # tests: forget failure counts
  def reset, do: :ets.delete_all_objects(@table)

  # the slot row's third field is an atom, so the sweep (`exp < now`) never drops it
  defp take_slot do
    max = max(2, div(:erlang.system_info(:dirty_cpu_schedulers), 2))

    if :ets.update_counter(@table, :slots, {2, 1}, {:slots, 0, :infinity}) <= max do
      true
    else
      :ets.update_counter(@table, :slots, {2, -1})
      false
    end
  end

  defp over?(key, max) do
    case :ets.lookup(@table, key) do
      [{_, n, exp}] -> n >= max and exp > now()
      [] -> false
    end
  end

  # an expired window starts over
  defp bump(key) do
    now = now()

    case :ets.lookup(@table, key) do
      [{_, _, exp}] when exp <= now -> :ets.insert(@table, {key, 1, now + @window_ms})
      _ -> :ets.update_counter(@table, key, {2, 1}, {key, 0, now + @window_ms})
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
