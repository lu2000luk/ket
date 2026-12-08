defmodule Ket.Messaging.Send do
  @moduledoc """
  The send pipeline (05 §11.3): `deliver/2` decides steps 1–8 for one message to one user, writes the delivery
  (`queued`, `deferred` or `suppressed`) and, unless suppressed, enqueues `Ket.Messaging.Jobs.Deliver` (steps 11–12:
  provider send, retries, record).

   1. dedupe: an `idempotency_key` already used in the env replays that delivery (`replayed: true`);
   2. address: email needs the profile's `$email` (or `email`), else `suppressed:no_address`; webhook, Slack and
      Discord send to the connection's target;
   3. consent (marketing): `$marketing_opt_out` true is `suppressed:consent`, false passes; unset, the user's
      region mode decides (`Ket.Compliance.Consent`: `opt_out` grants marketing, `opt_in` and `cookieless` do not);
   4. topic (marketing): a user who unsubscribed from all (`Ket.Messaging.Subscriptions.unsubscribed_all?/2`) is
      `suppressed:unsubscribed`; with a `topic`, `Ket.Messaging.Subscriptions.allowed?/6` (opt-in regions and the
      env's `opt_in_everywhere` read an `opted_in` default as `opted_out`), else `suppressed:topic`;
   5. suppression (email): marketing honors every list entry, transactional only `hard_bounce`, `complaint` and
      `unsubscribe_all` → `suppressed:list`;
   6. frequency cap (marketing): `Ket.Messaging.Caps` → `suppressed:cap`, or `deferred` (reason `cap`) under
      `on_cap: defer`, re-checked when the job runs;
   7. quiet hours (marketing): `Ket.Messaging.QuietHours` → `deferred` (reason `quiet_hours`) until the window ends;
   8. `messaging.beforeSend` (every category; sync, fail-open): `cancel` → `suppressed:hook_cancel` (the cap
      reservation is released), `setVar` merges into `vars`; `messaging.beforeSend.background` runs after.

  `operational` skips 3–7; `transactional` skips 3, 4, 6, 7. With a template (`template_id` or `template_key`,
  #211) its category and topic apply and, once steps 1–8 let the message through, steps 9–10 run here:
  `Ket.Messaging.Templates.render/4` with the final `vars`, `event`, `locale` and `context` (`journey`, `nodes`,
  `offer`), then signed click URLs; a render failure records `failed:render_error`. Without one, `message` is the
  rendered content (`subject`, `html`, `text`, `headers`, `reply_to`, `url`, `data`) and `vars` travels with it.
  As built: the profile is `profile` when the caller has it (journeys, broadcasts, tests), else read from the
  analytics store.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Compliance.Consent
  alias Ket.Error

  alias Ket.Messaging.{
    Caps,
    Connections,
    Delivery,
    Jobs,
    Log,
    Providers,
    QuietHours,
    Settings,
    Subscriptions,
    Suppressions,
    Templates
  }

  alias Ket.Repo
  alias Ket.Scripts.{Dispatch, HookUser}
  alias Ket.Users.Read, as: UsersRead

  @categories ~w(marketing transactional operational)
  @sources ~w(api script agent journey broadcast test)
  @transactional_lists ~w(hard_bounce complaint unsubscribe_all)
  @hook "messaging.beforeSend"
  @max_key 255

  @enforce_keys [:env_id, :user_id, :channel]
  defstruct [
    :env_id,
    :user_id,
    :channel,
    :connection_id,
    :topic,
    :template_id,
    :template_key,
    :template_version,
    :journey_id,
    :journey_version,
    :node_id,
    :run_id,
    :variant,
    :idempotency_key,
    :profile,
    :event,
    :locale,
    :template,
    context: %{},
    category: "marketing",
    source: "api",
    message: %{},
    vars: %{}
  ]

  @type t :: %__MODULE__{}
  @type result :: %{
          delivery_id: String.t(),
          status: String.t(),
          reason: String.t() | nil,
          replayed: boolean()
        }

  @doc "Categories."
  def categories, do: @categories

  @doc "Sources a delivery records."
  def sources, do: @sources

  @doc """
  Runs steps 1–8 and records the outcome. `opts`: `now` (a `DateTime`, tests), `jitter` (false: no quiet-hour
  jitter). `{:ok, %{delivery_id, status, reason, replayed}}`; an invalid send, an unknown env or a channel without
  a connection is an error and records nothing, as is a per-message render the sandbox could not run now
  (`unavailable`: busy, slow or not running; retry later).
  """
  @spec deliver(t(), keyword()) :: {:ok, result()} | {:error, Error.t()}
  def deliver(%__MODULE__{} = s, opts \\ []) do
    with :ok <- validate(s),
         {:ok, env} <- env(s.env_id),
         {:ok, s} <- with_template(s, env),
         {:ok, conn} <- connection(s) do
      case replay(s) do
        %Delivery{} = d -> {:ok, view(d, true)}
        nil -> decide(s, env, conn, opts)
      end
    end
  end

  @doc """
  Steps 2–5 without sending or writing anything (the reachability of `broadcasts.estimate`, 22 §4.3). `prepare/1`
  checks `s` (its `user_id` may be any `usr_` id) and loads its template, connection and env settings once;
  `reachable/3` then answers for one user and the profile given (`%{props, country}`): `:ok`, or
  `{:suppressed, reason}` (`no_address`, `consent`, `unsubscribed`, `topic`, `list`).
  """
  @spec prepare(t()) :: {:ok, map()} | {:error, Error.t()}
  def prepare(%__MODULE__{} = s) do
    with :ok <- validate(s),
         {:ok, env} <- env(s.env_id),
         {:ok, s} <- with_template(s, env),
         {:ok, _conn} <- connection(s),
         do: {:ok, %{s: s, env: env, settings: Settings.get(env)}}
  end

  @doc "See `prepare/1`."
  @spec reachable(map(), String.t(), map() | nil) :: :ok | {:suppressed, String.t()}
  def reachable(%{s: s, env: env, settings: settings}, user_id, profile) do
    s = %{s | user_id: user_id, profile: profile || %{}}
    st = %{env_id: s.env_id, settings: settings, profile: profile(s)}

    with {:ok, st} <- address(s, st),
         :ok <- consent(s, st),
         :ok <- topic(s, env, st),
         :ok <- suppression(s, st) do
      :ok
    else
      {:suppressed, reason, _st} -> {:suppressed, reason}
      {:suppressed, reason} -> {:suppressed, reason}
    end
  end

  defp validate(s) do
    with :ok <- validate_kind(s), do: validate_payload(s)
  end

  defp validate_kind(s) do
    cond do
      s.category not in @categories ->
        invalid("category", "must be marketing, transactional or operational")

      s.source not in @sources ->
        invalid("source", "unknown source")

      Ket.ID.decode(s.user_id, "usr") == :error ->
        invalid("user_id", "must be a usr_ id")

      s.channel not in Providers.channels() ->
        invalid("channel", "unknown channel")

      s.channel == "in_app" ->
        invalid("channel", "in_app messages have no provider send")

      true ->
        :ok
    end
  end

  defp validate_payload(s) do
    cond do
      is_binary(s.idempotency_key) and byte_size(s.idempotency_key) not in 1..@max_key ->
        invalid("idempotency_key", "must be 1..#{@max_key} bytes")

      not is_map(s.message) or not is_map(s.vars) ->
        invalid("message", "message and vars must be objects")

      true ->
        :ok
    end
  end

  defp invalid(field, msg), do: {:error, Error.new(:invalid_input, msg, %{field: field})}

  defp env(env_id) do
    case Ket.Tenancy.get_environment(env_id) do
      %{deleted_at: nil} = env -> {:ok, env}
      _ -> {:error, Error.new(:not_found, "environment not found")}
    end
  end

  # a template send takes the template's category and topic, and the version its env sends (05 §11.5.1)
  defp with_template(%{template_id: nil, template_key: nil} = s, _env), do: {:ok, s}

  defp with_template(s, env) do
    with {:ok, t, v} <-
           Templates.for_send(env, s.template_id || s.template_key, s.template_version),
         :ok <- Templates.check_vars(t, s.vars) do
      if t.channel == s.channel do
        {:ok,
         %{
           s
           | template_id: t.id,
             template_key: t.key,
             template_version: v.version,
             category: t.category,
             topic: s.topic || Templates.topic_key(t),
             template: {t, v}
         }}
      else
        invalid("channel", "template #{t.key} is a #{t.channel} template")
      end
    end
  end

  defp connection(%{connection_id: nil} = s) do
    case Connections.default_of(s.env_id, s.channel) do
      nil ->
        {:error, Error.new(:invalid_input, "no #{s.channel} connection", %{field: "channel"})}

      c ->
        {:ok, c}
    end
  end

  defp connection(s) do
    case Connections.get(%{env_id: s.env_id}, s.connection_id) do
      {:ok, %{channel: ch} = c} when ch == s.channel -> {:ok, c}
      _ -> {:error, Error.new(:invalid_input, "connection not found", %{field: "connection_id"})}
    end
  end

  # 1 dedupe
  defp replay(%{idempotency_key: nil}), do: nil

  defp replay(s),
    do:
      Repo.one(
        from(d in Delivery,
          where: d.env_id == ^s.env_id and d.idempotency_key == ^s.idempotency_key
        )
      )

  defp decide(s, env, conn, opts) do
    id = Ket.ID.generate("dlv")
    now = opts[:now] || DateTime.utc_now()
    settings = Settings.get(env)
    profile = profile(s)

    st = %{
      id: id,
      env_id: s.env_id,
      now: now,
      settings: settings,
      profile: profile,
      cap_at: nil,
      vars: s.vars
    }

    outcome =
      with {:ok, st} <- address(s, st),
           :ok <- consent(s, st),
           :ok <- topic(s, env, st),
           :ok <- suppression(s, st),
           {:ok, st} <- cap(s, st),
           {:ok, st} <- quiet(s, st, opts),
           {:ok, st} <- hook(s, st),
           {:ok, st} <- render(s, st) do
        {st[:status] || "queued", st[:reason], st}
      else
        {:suppressed, reason, st} -> {"suppressed", reason, st}
        {:suppressed, reason} -> {"suppressed", reason, st}
        {:failed, reason, st} -> {"failed", reason, st}
        {:retry, e, st} -> {:retry, e, st}
      end

    case outcome do
      # the sandbox was busy or down: nothing is recorded, the caller retries (a journey step waits and re-runs)
      {:retry, e, st} ->
        release_cap(s, st)
        {:error, e}

      {status, reason, st} ->
        record(s, env, conn, st, status, reason)
    end
  end

  # 2 address
  defp address(%{channel: "email"} = s, st) do
    props = st.profile.props
    email = Enum.find([props["$email"], props["email"]], &valid_email?/1)

    cond do
      is_binary(s.message["to"]["email"]) and valid_email?(s.message["to"]["email"]) ->
        {:ok, Map.put(st, :to, s.message["to"]["email"])}

      email ->
        {:ok, Map.put(st, :to, email)}

      true ->
        {:suppressed, "no_address", st}
    end
  end

  defp address(_s, st), do: {:ok, st}

  defp valid_email?(v),
    do: is_binary(v) and byte_size(v) <= 320 and Regex.match?(~r/\A[^@\s]+@[^@\s]+\z/, v)

  # 3 consent
  defp consent(%{category: "marketing"}, st) do
    case st.profile.props["$marketing_opt_out"] do
      true -> {:suppressed, "consent"}
      false -> :ok
      _ -> if region_mode(st) == :opt_out, do: :ok, else: {:suppressed, "consent"}
    end
  end

  defp consent(_s, _st), do: :ok

  defp region_mode(st) do
    Consent.config(st.env_id)
    |> Consent.mode(%{region: st.profile.country, key_kind: :pk})
  end

  @doc """
  Whether `user_id` needs an explicit opt-in before an `opted_in` topic default applies (05 §12.3): the env's
  `opt_in_everywhere`, or the user's region (profile country) in an `opt_in` consent region.
  """
  @spec opt_in_required?(map(), String.t(), map() | nil) :: boolean()
  def opt_in_required?(env, user_id, profile \\ nil) do
    p = profile(%{env_id: env.id, user_id: user_id, profile: profile})
    opt_in?(Settings.get(env), %{env_id: env.id, profile: p})
  end

  defp opt_in?(settings, st),
    do: settings["opt_in_everywhere"] == true or region_mode(st) == :opt_in

  # 4 topic: "unsubscribe from all" first (every marketing send), then the send's topic
  defp topic(%{category: "marketing"} = s, env, st) do
    cond do
      Subscriptions.unsubscribed_all?(s.env_id, s.user_id) ->
        {:suppressed, "unsubscribed"}

      is_binary(s.topic) and
          not Subscriptions.allowed?(
            env.project_id,
            s.env_id,
            s.user_id,
            s.topic,
            s.channel,
            opt_in?(st.settings, st)
          ) ->
        {:suppressed, "topic"}

      true ->
        :ok
    end
  end

  defp topic(_s, _env, _st), do: :ok

  # 5 suppression
  defp suppression(%{category: "operational"}, _st), do: :ok

  defp suppression(%{channel: "email"} = s, %{to: to}) do
    case Suppressions.lookup(s.env_id, "email", Ket.Messaging.address_hash(to)) do
      nil ->
        :ok

      %{reason: r} when s.category == "marketing" or r in @transactional_lists ->
        {:suppressed, "list"}

      _ ->
        :ok
    end
  end

  defp suppression(_s, _st), do: :ok

  # 6 frequency cap
  defp cap(%{category: "marketing"} = s, st) do
    now_ms = DateTime.to_unix(st.now, :millisecond)
    caps = st.settings["caps"]

    case Caps.check_and_reserve(s.env_id, s.user_id, s.channel, s.category, caps,
           now_ms: now_ms,
           idem: st.id
         ) do
      :ok ->
        reserved? = Caps.applicable(caps, s.channel, s.category) != []
        {:ok, if(reserved?, do: %{st | cap_at: now_ms}, else: st)}

      {:capped, at} ->
        if st.settings["on_cap"] == "defer",
          do: {:ok, Map.merge(st, %{status: "deferred", reason: "cap", send_at: from_ms(at)})},
          else: {:suppressed, "cap", st}

      {:error, e} ->
        # fail closed: a marketing send without a cap decision waits for the next attempt
        Logger.warning("messaging: cap check failed: #{inspect(e.code)}")

        {:ok,
         Map.merge(st, %{
           status: "deferred",
           reason: "cap",
           send_at: DateTime.add(st.now, 60, :second)
         })}
    end
  end

  defp cap(_s, st), do: {:ok, st}

  # 7 quiet hours (a cap-deferred send has its time already)
  defp quiet(%{category: "marketing"} = s, st, opts) when not is_map_key(st, :status) do
    tz = st.profile.props["$timezone"]

    case QuietHours.next_allowed(st.now, st.settings["quiet_hours"], s.channel, tz, opts) do
      :now ->
        {:ok, st}

      {:later, at} ->
        {:ok, Map.merge(st, %{status: "deferred", reason: "quiet_hours", send_at: at})}
    end
  end

  defp quiet(_s, st, _opts), do: {:ok, st}

  # 8 messaging.beforeSend
  defp hook(s, st) do
    ctx = fn ->
      %{
        user: HookUser.build(s.env_id, %{id: s.user_id}),
        channel: s.channel,
        template: %{key: s.template_key, version: s.template_version},
        vars: st.vars
      }
    end

    opts = [trigger_id: st.id, user: s.user_id]
    fx = s.env_id |> Dispatch.run(@hook, ctx, opts) |> effects()

    case Enum.find(fx, &(&1["t"] == "messaging.cancel")) do
      nil ->
        vars =
          for %{"t" => "messaging.set_var", "key" => k} = e <- fx,
              is_binary(k),
              reduce: st.vars,
              do: (acc -> Map.put(acc, k, e["value"]))

        st = %{st | vars: vars}
        Dispatch.run(s.env_id, @hook <> ".background", fn -> %{ctx.() | vars: vars} end, opts)
        {:ok, st}

      _cancel ->
        {:suppressed, "hook_cancel", st}
    end
  rescue
    e ->
      Logger.warning("messaging: #{@hook} failed open: #{Exception.message(e)}")
      {:ok, st}
  end

  # 9–10 render and links (template sends)
  defp render(%{template: nil}, st), do: {:ok, st}

  defp render(%{template: {t, v}} = s, st) do
    input =
      Map.merge(s.context, %{
        env_id: s.env_id,
        user_id: s.user_id,
        profile: s.profile || %{props: st.profile.props, country: st.profile.country},
        event: s.event,
        vars: st.vars,
        locale: s.locale,
        topic: s.topic,
        delivery_id: st.id,
        now: st.now
      })

    case Templates.render(t, v, input) do
      {:ok, m} ->
        rendered = Map.drop(m, ["unknown_vars"]) |> Map.reject(fn {_, x} -> is_nil(x) end)
        {:ok, Map.put(st, :message, Map.merge(s.message, rendered))}

      {:error, %Error{code: :unavailable} = e} ->
        {:retry, e, st}

      {:error, e} ->
        Logger.info("messaging: template #{t.key} v#{v.version} failed to render: #{e.message}")
        {:failed, "render_error", st}
    end
  end

  defp effects(%Task{} = t), do: effects(Task.await(t, 1_000))
  defp effects({:ok, %{effects: fx}}) when is_list(fx), do: fx
  defp effects(_), do: []

  # --- record ------------------------------------------------------------------------------------------------------

  defp record(s, env, conn, st, status, reason) do
    if status in ["suppressed", "failed"], do: release_cap(s, st)

    entry = %{"status" => status, "reason" => reason, "at" => DateTime.to_iso8601(st.now)}

    row =
      %Delivery{id: st.id}
      |> Ecto.Changeset.change(%{
        env_id: env.id,
        user_id: s.user_id,
        channel: s.channel,
        connection_id: conn.id,
        provider: conn.provider,
        category: s.category,
        topic: s.topic,
        template_id: s.template_id,
        template_version: s.template_version,
        journey_id: s.journey_id,
        journey_version: s.journey_version,
        node_id: s.node_id,
        run_id: s.run_id,
        variant: s.variant,
        source: s.source,
        status: status,
        reason: reason,
        idempotency_key: s.idempotency_key || st.id,
        address_hash: st[:to] && Ket.Messaging.address_hash(st.to),
        message: if(status not in ["suppressed", "failed"], do: stored_message(s, st)),
        history: [entry]
      })
      |> Ecto.Changeset.unique_constraint(:idempotency_key,
        name: :message_deliveries_env_id_idempotency_key_index
      )

    Repo.transact_write(fn ->
      with {:ok, d} <- Repo.insert(row),
           :ok <- enqueue(d, st) do
        {:ok, d}
      end
    end)
    |> recorded(s, st)
  end

  defp release_cap(_s, %{cap_at: nil}), do: :ok
  defp release_cap(s, st), do: Caps.release(s.env_id, s.user_id, s.channel, s.category, st.cap_at)

  # what the delivery job sends: the message with the final vars, the resolved address, the cap slot and the
  # profile country (the job's consent recheck needs it when the caller passed the profile)
  defp stored_message(s, st) do
    (st[:message] || s.message)
    |> Map.put("vars", st.vars)
    |> then(&if(st.profile.country, do: Map.put(&1, "country", st.profile.country), else: &1))
    |> put_to(st[:to])
    |> then(&if(st.cap_at, do: Map.put(&1, "cap_at", st.cap_at), else: &1))
  end

  defp put_to(message, nil), do: message
  defp put_to(message, to), do: Map.put(message, "to", Map.put(message["to"] || %{}, "email", to))

  defp recorded({:ok, d}, _s, st) do
    Log.record(d, st.now)
    {:ok, view(d, false)}
  end

  defp recorded({:error, %Ecto.Changeset{}}, s, st) do
    # a concurrent send with the same key won
    release_cap(s, st)

    case replay(s) do
      %Delivery{} = d -> {:ok, view(d, true)}
      nil -> {:error, Error.new(:conflict, "the delivery could not be recorded")}
    end
  end

  defp recorded({:error, _} = e, _s, _st), do: e

  defp enqueue(%Delivery{status: s}, _st) when s in ["suppressed", "failed"], do: :ok

  defp enqueue(d, st) do
    job =
      if st[:send_at],
        do: Jobs.Deliver.new(%{"delivery_id" => d.id}, scheduled_at: st.send_at),
        else: Jobs.Deliver.new(%{"delivery_id" => d.id})

    case Oban.insert(job) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, Error.new(:unavailable, "the delivery could not be queued")}
    end
  end

  @doc """
  Steps 3–5 again for a `queued` or `deferred` delivery about to be sent late (deferred or retried): a user who
  withdrew consent, left the topic or joined the suppression list meanwhile is not sent to. Consent is re-read only
  when the analytics store has the profile (else the decision at enqueue stands); the topic check uses the fresh
  country, else the one recorded at enqueue. `:ok` or `{:suppressed, reason}`.
  """
  @spec recheck(Delivery.t()) :: :ok | {:suppressed, String.t()}
  def recheck(%Delivery{category: "operational"}), do: :ok

  def recheck(%Delivery{} = d) do
    env = Ket.Tenancy.get_environment(d.env_id)
    message = d.message || %{}
    fresh = fresh_profile(d)
    profile = fresh || normalize_profile(%{})
    profile = %{profile | country: profile.country || message["country"]}

    s = %{
      category: d.category,
      topic: d.topic,
      channel: d.channel,
      env_id: d.env_id,
      user_id: d.user_id
    }

    st = %{
      env_id: d.env_id,
      settings: Settings.get(env),
      profile: profile,
      to: get_in(message, ["to", "email"])
    }

    with :ok <- if(fresh, do: consent(s, st), else: :ok),
         :ok <- topic(s, env, st) do
      if st.to, do: suppression(s, st), else: :ok
    end
  end

  defp fresh_profile(d) do
    case UsersRead.get(d.env_id, d.user_id, op: "messaging.send") do
      {:ok, p} -> normalize_profile(p)
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp profile(%{profile: %{} = p}), do: normalize_profile(p)

  defp profile(s) do
    case UsersRead.get(s.env_id, s.user_id, op: "messaging.send") do
      {:ok, p} -> normalize_profile(p)
      _ -> normalize_profile(%{})
    end
  rescue
    _ -> normalize_profile(%{})
  catch
    # the analytics store is down: no profile, the strictest defaults apply
    :exit, _ -> normalize_profile(%{})
  end

  defp normalize_profile(p) do
    props = p[:props] || p["props"] || p[:properties] || p["properties"] || %{}
    %{props: props, country: p[:country] || p["country"] || props["$geo_country"]}
  end

  defp from_ms(ms), do: DateTime.from_unix!(ms, :millisecond)

  @doc "The Op view of a delivery decision."
  @spec view(Delivery.t(), boolean()) :: result()
  def view(d, replayed?),
    do: %{delivery_id: d.id, status: d.status, reason: d.reason, replayed: replayed?}
end
