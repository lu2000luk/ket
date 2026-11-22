defmodule Ket.Git.Auth do
  @moduledoc """
  HTTP Basic auth for git (03 §21.5, R-18, R-19):

  - an API key as the password (any username): `ket_pat_` / `ket_sat_` of the path's org whose `surfaces` contain
    `git` and whose IP allowlist holds the peer (R-19, `Ket.Keys.authenticate/3`). Its grants apply like on every
    surface: `scripts:read`/`scripts:write` on the project for the transport (`Ket.Git.can_read?/2`,
    `can_write?/2`), `match.branch` per ref (`Ket.Git.visible_refs/3`, `Ket.Git.Apply`), `scripts:deploy` on the
    env for an `env/*` push (`Ket.Scripts.GitDeploy`).
  - the member's login email and password (Argon2id), refused when the org requires 2FA or SSO (org settings
    `require_2fa` / `require_sso`, 01 §4.4): git can do neither, so such orgs use keys. A verified password is cached
    for 5 minutes in ETS under `sha256(email ‖ password ‖ org)`, so a clone's 2–3 requests hash once; a hit still
    re-reads the member, so disabling it or changing its password ends the cached login.

  Failures are counted per IP + username and per IP: after 10 in 5 minutes for that pair, or 30 from that IP over
  any usernames, the request is refused (`:rate_limited`) before any hash until the window ends. At most
  `max(2, dirty CPU schedulers / 2)` Argon2 checks run at once per node; past that a password login is refused
  (`:rate_limited`) rather than queued, so a flood of guesses cannot starve the dirty schedulers. The table belongs to this process (one per node); a sweep drops expired rows every minute.
  """
  use GenServer

  alias Ket.{Actor, Keys, Tenancy}

  @table :ket_git_auth
  @ttl_ms 5 * 60_000
  @window_ms 5 * 60_000
  @max_failures 10
  @max_ip_failures 30
  @sweep_ms 60_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @impl true
  def init(_) do
    :ets.new(@table, [
      :set,
      :named_table,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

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
  Authenticates an `authorization` header value for `org`. `{:ok, actor}`, or `{:error, reason}`: `:missing`,
  `:invalid`, `:rate_limited`, `:password_refused` (the org requires 2FA/SSO).
  """
  @spec authenticate(String.t() | nil, map(), String.t()) ::
          {:ok, Actor.t()} | {:error, :missing | :invalid | :rate_limited | :password_refused}
  def authenticate(header, org, ip) do
    with {:ok, user, pass} <- basic(header),
         :ok <- not_limited(ip, user) do
      user |> login(pass, org, ip) |> count_failure(ip, user)
    end
  end

  # a refused password is a policy answer and a busy node is not a guess: neither counts
  defp count_failure({:error, reason} = error, ip, user)
       when reason not in [:password_refused, :rate_limited] do
    failed(ip, user)
    error
  end

  defp count_failure(result, _ip, _user), do: result

  defp basic("Basic " <> b64) do
    with {:ok, pair} <- Base.decode64(String.trim(b64)),
         [user, pass] <- :binary.split(pair, ":"),
         true <- pass != "" do
      {:ok, user, pass}
    else
      _ -> {:error, :invalid}
    end
  end

  defp basic(_), do: {:error, :missing}

  defp login(_user, "ket_" <> _ = token, org, ip) do
    case Keys.authenticate(token, "git", ip) do
      {:ok, %Actor{key_kind: kind, org_id: org_id} = actor}
      when kind in [:pat, :sat] and org_id == org.id ->
        {:ok, actor}

      _ ->
        {:error, :invalid}
    end
  end

  defp login(email, password, org, _ip) do
    settings = org.settings || %{}

    if settings["require_2fa"] == true or settings["require_sso"] == true,
      do: {:error, :password_refused},
      else: password_login(email, password, org)
  end

  defp password_login(email, password, org) do
    digest = :crypto.hash(:sha256, [String.downcase(email), 0, password, 0, org.id])
    now = now()

    with {{member_id, hash}, exp} when exp > now <- lookup({:ok, digest}),
         # a disabled member or a changed password ends the cached login: one indexed read, no Argon2
         {%{id: ^member_id, password_hash: ^hash}, _role} <- Tenancy.login_member(email, org.id) do
      {:ok, member_actor(member_id, org)}
    else
      _ -> verify(email, password, org, digest)
    end
  end

  defp verify(email, password, org, digest) do
    if take_slot() do
      try do
        check(email, password, org, digest)
      after
        :ets.update_counter(@table, :argon2_slots, {2, -1})
      end
    else
      {:error, :rate_limited}
    end
  end

  # the row's third field is an atom, so the sweep (`exp < now`) never drops it
  defp take_slot do
    max = max(2, div(:erlang.system_info(:dirty_cpu_schedulers), 2))

    if :ets.update_counter(@table, :argon2_slots, {2, 1}, {:argon2_slots, 0, :infinity}) <= max do
      true
    else
      :ets.update_counter(@table, :argon2_slots, {2, -1})
      false
    end
  end

  defp check(email, password, org, digest) do
    case Tenancy.login_member(email, org.id) do
      {%{password_hash: hash} = m, _role} when is_binary(hash) ->
        if Argon2.verify_pass(password, hash) do
          :ets.insert(@table, {{:ok, digest}, {m.id, hash}, now() + @ttl_ms})
          {:ok, member_actor(m.id, org)}
        else
          {:error, :invalid}
        end

      _ ->
        # same cost as a real check, so a missing account does not answer faster
        Argon2.no_user_verify()
        {:error, :invalid}
    end
  end

  defp member_actor(member_id, org),
    do: %Actor{kind: :member, id: member_id, org_id: org.id, via: :git}

  defp not_limited(ip, user) do
    if over?({:fail, ip, user}, @max_failures) or over?({:fail_ip, ip}, @max_ip_failures),
      do: {:error, :rate_limited},
      else: :ok
  end

  defp over?(key, max) do
    case lookup(key) do
      {n, exp} -> n >= max and exp > now()
      nil -> false
    end
  end

  defp failed(ip, user) do
    now = now()
    bump({:fail, ip, user}, now)
    bump({:fail_ip, ip}, now)
  end

  # update_counter, so concurrent failures are all counted; an expired window starts over
  defp bump(key, now) do
    case lookup(key) do
      {_, exp} when exp <= now -> :ets.insert(@table, {key, 1, now + @window_ms})
      _ -> :ets.update_counter(@table, key, {2, 1}, {key, 0, now + @window_ms})
    end
  end

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [{_, a, b}] -> {a, b}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc false
  # tests: forget cached logins and failure counts
  def reset, do: :ets.delete_all_objects(@table)

  defp now, do: System.monotonic_time(:millisecond)
end
