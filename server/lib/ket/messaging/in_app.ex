defmodule Ket.Messaging.InApp do
  @moduledoc """
  In-app messages (05 §11.6, roadmap #214): definitions (`Ket.Messaging.InAppMessage`, spec checked by
  `Ket.Messaging.InApp.Spec`), eligibility for `/f/v1/evaluate` (`include: ["messages", "inbox"]`) and the client
  flag stream, the per-user inbox and the `$message_*` events.

  Eligibility (`for_request/3`), per live message in its `starts_at`/`ends_at` window, highest `priority` first, at
  most #{20}: the caps of `spec.frequency` over the user's `$iam.<key>` counter (`n` impressions, `recent` times,
  `last`, `dismissed`, `clicked`); for category `marketing` (the default) the profile's `$marketing_opt_out` and the
  env's `in_app` channel caps (`Ket.Messaging.Caps`, 05 §12.1); the `audience` KEX over the context
  `Ket.Flags.Snapshot.context/3` builds (cohorts, props, User Store); for kind `survey` the survey's own targeting,
  cooldown and answered rules (`Ket.Feedback.Surveys.place/4`); with `variants_flag` the flag's variant picks the
  content overrides. Quiet hours do not apply (§12.2). The SDK evaluates the trigger itself.

  Identity (01 §4.7): an untrusted caller claiming an `appId` without a valid user token (while the env requires
  verified identity) gets `[]`; an anonymous-only caller is served for its own id.

  Events (`observe/2`, after an ingest batch is acknowledged; imports skipped): `$message_shown` adds an impression
  to `$iam.<key>` (once per event uuid), reserves an `in_app` cap slot for a marketing message and, for kind
  `survey`, starts the survey cooldown; `$message_dismissed` sets `dismissed` (and removes an inbox entry when
  `$inbox` is true); `$message_clicked` sets `clicked`; `$message_shown` with `$inbox` marks the entry read. An
  unverified claimed identity changes nothing. `$iam.` and `$inbox` writes reach the user's open flag streams.

  The inbox (`$inbox`): at most #{20} entries `{key, at, expires_at, read}`, newest first, one per message key,
  filled by `inbox_add/4` (journey `in_app` nodes, the `in_app.inbox_add` Op).

  Changes of a message broadcast `{:iam_changed, env_id}` on `topic/1`, which client flag streams asking for
  messages follow.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.{Actor, Error, Repo, Tenancy, UserKV}
  alias Ket.Compliance.Consent
  alias Ket.Feedback.Surveys
  alias Ket.Flags.{KIR, Snapshot}
  alias Ket.Flags.KIR.Eval
  alias Ket.Messaging.{Caps, InAppMessage, Settings}
  alias Ket.Messaging.InApp.Spec

  @key ~r/\A[a-z0-9][a-z0-9_.-]{0,63}\z/
  @events ~w($message_shown $message_clicked $message_dismissed)
  @inbox "$inbox"
  @inbox_max 20
  @inbox_ttl 30 * 86_400_000
  @max_served 20
  @recent_max 1_000
  @system %Actor{kind: :system, id: "system"}

  @doc "The PubSub topic of `env_id`'s message changes: `{:iam_changed, env_id}`."
  @spec topic(String.t()) :: String.t()
  def topic(env_id), do: "iam:" <> env_id

  @doc "The event names `observe/2` handles."
  @spec events() :: [String.t()]
  def events, do: @events

  # -- definitions

  @doc "Messages of `env_id` (filters `status`, `kind`), by key; `opts` `limit`, `after`."
  @spec list(String.t(), map(), keyword()) ::
          {:ok, {[InAppMessage.t()], String.t() | nil}} | {:error, Error.t()}
  def list(env_id, filters, opts) do
    q =
      Enum.reduce(filters, from(m in InAppMessage, where: m.env_id == ^env_id), fn
        {_, nil}, q -> q
        {:status, v}, q -> from(m in q, where: m.status == ^v)
        {:kind, v}, q -> from(m in q, where: m.kind == ^v)
        _, q -> q
      end)

    Repo.Page.query(q, [asc: :key, asc: :id], opts[:limit], opts[:after])
  end

  @doc "The message `key_or_id` (an `iam_` id or a key) of `env_id`."
  @spec get(String.t(), String.t()) :: {:ok, InAppMessage.t()} | {:error, Error.t()}
  def get(env_id, key_or_id) do
    m =
      case Ket.ID.decode(key_or_id, "iam") do
        {:ok, _} -> Repo.get_by(InAppMessage, id: key_or_id, env_id: env_id)
        _ -> Repo.get_by(InAppMessage, key: key_or_id, env_id: env_id)
      end

    if m, do: {:ok, m}, else: {:error, Error.new(:not_found, "no such in-app message")}
  end

  @doc """
  Creates a draft message in `target` (`project_id`, `env_id`) from `attrs` (`key`, `kind`, `spec`, `starts_at`,
  `ends_at`).
  """
  @spec create(map(), map()) :: {:ok, InAppMessage.t()} | {:error, Error.t()}
  def create(%{project_id: project_id, env_id: env_id}, attrs) do
    with :ok <- check_key(attrs[:key]),
         :ok <- check_kind(attrs[:kind]),
         {:ok, spec, compiled} <- Spec.validate(attrs[:kind], attrs[:spec], project_id),
         {:ok, window} <- window(attrs, %{starts_at: nil, ends_at: nil}),
         nil <- Repo.get_by(InAppMessage, env_id: env_id, key: attrs[:key]) do
      %InAppMessage{
        project_id: project_id,
        env_id: env_id,
        key: attrs[:key],
        kind: attrs[:kind],
        status: "draft",
        spec: spec,
        compiled: compiled
      }
      |> Map.merge(window)
      |> Repo.insert()
      |> changed()
    else
      %InAppMessage{} -> {:error, Error.new(:conflict, "an in-app message with this key exists")}
      e -> e
    end
  end

  @doc "Changes `kind`, `spec`, `starts_at` or `ends_at` of message `key` (omitted keys kept; `version` + 1)."
  @spec update(String.t(), String.t(), map()) :: {:ok, InAppMessage.t()} | {:error, Error.t()}
  def update(env_id, key, attrs) do
    with {:ok, m} <- get(env_id, key),
         :ok <- not_archived(m),
         kind = attrs[:kind] || m.kind,
         :ok <- check_kind(kind),
         {:ok, spec, compiled} <- Spec.validate(kind, attrs[:spec] || m.spec, m.project_id),
         {:ok, window} <- window(attrs, Map.take(m, [:starts_at, :ends_at])) do
      m
      |> Ecto.Changeset.change(
        Map.merge(window, %{kind: kind, spec: spec, compiled: compiled, version: m.version + 1})
      )
      |> Repo.update()
      |> changed()
    end
  end

  @doc """
  Moves message `key` to `status`: `live` (publish, from draft or paused), `paused` (from live) or `archived` (from
  any). Setting the current status again changes nothing.
  """
  @spec set_status(String.t(), String.t(), String.t()) ::
          {:ok, {InAppMessage.t(), InAppMessage.t()}} | {:error, Error.t()}
  def set_status(env_id, key, status) do
    with {:ok, m} <- get(env_id, key) do
      cond do
        m.status == status ->
          {:ok, {m, m}}

        allowed?(m.status, status) ->
          change_status(m, status)

        true ->
          {:error,
           Error.new(:invalid_input, "a #{m.status} message cannot become #{status}", %{
             reason: "status"
           })}
      end
    end
  end

  defp change_status(m, status) do
    with {:ok, new} <-
           m
           |> Ecto.Changeset.change(status: status, version: m.version + 1)
           |> Repo.update()
           |> changed(),
         do: {:ok, {m, new}}
  end

  defp allowed?(from, "live"), do: from in ~w(draft paused)
  defp allowed?(from, "paused"), do: from == "live"
  defp allowed?(_from, "archived"), do: true
  defp allowed?(_from, _to), do: false

  defp not_archived(%{status: "archived"}),
    do:
      {:error,
       Error.new(:invalid_input, "an archived message cannot change", %{reason: "status"})}

  defp not_archived(_m), do: :ok

  defp changed({:ok, %InAppMessage{env_id: env_id}} = ok) do
    Phoenix.PubSub.broadcast(Ket.PubSub, topic(env_id), {:iam_changed, env_id})
    ok
  end

  defp changed({:error, %Ecto.Changeset{}}),
    do: {:error, Error.new(:conflict, "an in-app message with this key exists")}

  defp changed(e), do: e

  defp check_key(k) when is_binary(k) do
    if Regex.match?(@key, k),
      do: :ok,
      else: invalid("key: lowercase letters, digits, _ . - (≤ 64)", "key")
  end

  defp check_key(_), do: invalid("key is required", "key")

  defp check_kind(k) do
    if k in InAppMessage.kinds(),
      do: :ok,
      else: invalid("kind is one of #{Enum.join(InAppMessage.kinds(), ", ")}", "kind")
  end

  defp window(attrs, current) do
    with {:ok, w} <- times(attrs, current), do: ordered(w)
  end

  defp ordered(%{starts_at: %DateTime{} = a, ends_at: %DateTime{} = b} = w) do
    if DateTime.compare(a, b) == :lt,
      do: {:ok, w},
      else: invalid("starts_at must be before ends_at", "ends_at")
  end

  defp ordered(w), do: {:ok, w}

  defp times(attrs, current) do
    Enum.reduce_while([:starts_at, :ends_at], {:ok, current}, fn k, {:ok, acc} ->
      case Map.fetch(attrs, k) do
        :error -> {:cont, {:ok, acc}}
        {:ok, nil} -> {:cont, {:ok, Map.put(acc, k, nil)}}
        {:ok, %DateTime{} = d} -> {:cont, {:ok, Map.put(acc, k, usec(d))}}
        {:ok, s} -> datetime(k, s, acc)
      end
    end)
  end

  defp datetime(k, s, acc) do
    case is_binary(s) && DateTime.from_iso8601(s) do
      {:ok, d, _} -> {:cont, {:ok, Map.put(acc, k, usec(d))}}
      _ -> {:halt, invalid("#{k} is an ISO 8601 date-time", to_string(k))}
    end
  end

  # the columns are utc_datetime_usec
  defp usec(%DateTime{microsecond: {us, _}} = d), do: %{d | microsecond: {us, 6}}

  # -- serving

  @doc """
  What `/f/v1/evaluate` serves a caller for `include`: `%{messages: [wire] | nil, inbox: [wire] | nil}` (nil when
  not asked). `opts`: `include` (`["messages", "inbox"]`), `trusted`, `user_token`, `request` (as
  `Ket.Flags.Snapshot.context/3`), `now` (ms). Records nothing.
  """
  @spec for_request(String.t(), map(), keyword()) :: %{
          messages: [map()] | nil,
          inbox: [map()] | nil
        }
  def for_request(env_id, ctx, opts \\ []) do
    include = Keyword.get(opts, :include, ["messages"])
    messages? = "messages" in include
    inbox? = "inbox" in include
    empty = %{messages: if(messages?, do: []), inbox: if(inbox?, do: [])}

    with true <- messages? or inbox?,
         %{ctx: full, verified: verified} <-
           Snapshot.context(env_id, ctx, Keyword.take(opts, [:trusted, :user_token, :request])),
         usr when is_binary(usr) <- get_in(full, ["user", "id"]),
         true <- Surveys.markable?(full, verified) do
      now = opts[:now] || System.os_time(:millisecond)

      %{
        messages: if(messages?, do: eligible(env_id, full, usr, now)),
        inbox: if(inbox?, do: inbox(env_id, full, now))
      }
    else
      _ -> empty
    end
  end

  @doc "The live messages of `env_id` in their window at `now`, highest priority first."
  @spec live(String.t(), integer()) :: [InAppMessage.t()]
  def live(env_id, now) do
    # shortcut: read from the app DB per request; cache per env (invalidated on topic/1) when F17 is measured
    from(m in InAppMessage, where: m.env_id == ^env_id and m.status == "live")
    |> Repo.all()
    |> Enum.filter(&in_window?(&1, now))
    |> Enum.sort_by(&{-(&1.spec["priority"] || 50), &1.key})
  end

  defp eligible(env_id, ctx, usr, now) do
    case live(env_id, now) do
      [] ->
        []

      live ->
        s = %{env: env_id, ctx: ctx, usr: usr, kv: counters(env_id, usr), now: now}
        # the env's caps are read only when a marketing message is live
        s = Map.put(s, :caps, if(Enum.any?(live, &marketing?/1), do: env_caps(env_id), else: []))

        live
        |> Stream.map(&serve(&1, s))
        |> Stream.reject(&is_nil/1)
        |> Enum.take(@max_served)
    end
  end

  defp counters(env_id, usr) do
    case UserKV.list(env_id, usr, "$iam.") do
      {:ok, entries} -> Map.new(entries, &{&1.key, &1.value})
      _ -> %{}
    end
  end

  defp marketing?(m), do: (m.spec["category"] || "marketing") == "marketing"

  defp env_caps(env_id) do
    case Tenancy.get_environment(env_id) do
      %{} = env -> Settings.get(env)["caps"]
      _ -> []
    end
  end

  defp serve(m, s) do
    marketing = marketing?(m)

    with true <- under_caps?(m.spec["frequency"], s.kv["$iam." <> m.key], s.now),
         true <- not marketing or consented?(s.env, s.ctx),
         true <- matches?(m.compiled["audience"], s.ctx, s.now),
         true <-
           not marketing or Caps.allowed?(s.env, s.usr, "in_app", "marketing", s.caps, s.now),
         {:ok, survey} <- survey(m, s) do
      {content, variant} = content(m, s)
      wire(m, content, variant, survey)
    else
      _ -> nil
    end
  end

  # as the send pipeline's consent step: an unset flag follows the region's mode (only opt_out regions pass)
  defp consented?(env_id, ctx) do
    case get_in(ctx, ["user", "props", "$marketing_opt_out"]) do
      true ->
        false

      false ->
        true

      _ ->
        region = get_in(ctx, ["geo", "country"])
        Consent.mode(Consent.config(env_id), %{region: region, key_kind: :pk}) == :opt_out
    end
  end

  defp survey(%{kind: "survey", spec: %{"survey" => id}}, s) do
    case Surveys.place(s.env, id, s.ctx, s.now) do
      nil -> :none
      w -> {:ok, w}
    end
  end

  defp survey(_m, _s), do: {:ok, nil}

  defp content(%{spec: %{"variants_flag" => flag} = spec}, s) when is_binary(flag) do
    variant =
      case Snapshot.evaluate_all(s.env, s.ctx, keys: [flag], trusted: true, fill: false) do
        {:ok, _, %{^flag => %{variant: v}}} when is_binary(v) -> v
        _ -> nil
      end

    over = get_in(spec, ["variants", variant || ""]) || %{}
    {Map.merge(spec["content"] || %{}, over), variant}
  end

  defp content(%{spec: spec}, _s), do: {spec["content"] || %{}, nil}

  @doc """
  Whether the `frequency` of a message allows another impression for its `$iam.<key>` counter at `now`:
  `dismiss_forever` with a dismissal, `max_impressions` in the last `per_ms` (or ever), `min_gap_ms` since the last.
  """
  @spec under_caps?(map() | nil, map() | nil, integer()) :: boolean()
  def under_caps?(nil, _c, _now), do: true
  def under_caps?(_f, nil, _now), do: true

  def under_caps?(f, c, now) do
    not (f["dismiss_forever"] == true and is_integer(c["dismissed"])) and
      under_max?(f, c, now) and
      (is_nil(f["min_gap_ms"]) or not is_integer(c["last"]) or now - c["last"] >= f["min_gap_ms"])
  end

  defp under_max?(%{"max_impressions" => max, "per_ms" => per}, c, now) when is_integer(per),
    do: Enum.count(List.wrap(c["recent"]), &(is_integer(&1) and now - &1 < per)) < max

  defp under_max?(%{"max_impressions" => max}, c, _now), do: (c["n"] || 0) < max
  defp under_max?(_f, _c, _now), do: true

  defp in_window?(m, now) do
    (m.starts_at == nil or DateTime.to_unix(m.starts_at, :millisecond) <= now) and
      (m.ends_at == nil or DateTime.to_unix(m.ends_at, :millisecond) > now)
  end

  defp matches?(nil, _ctx, _now), do: true

  defp matches?(%{"kir" => kir} = c, ctx, now) do
    with {:ok, loaded} <- KIR.load(kir, %{"regex" => c["regex"] || %{}}),
         {:ok, true} <-
           Eval.eval_condition(loaded, ctx, now: now, unit: get_in(ctx, ["user", "id"])) do
      true
    else
      _ -> false
    end
  end

  @doc """
  A message's SDK form (05 §19 `InAppMessage`): `id`, `key`, `version`, `kind`, `priority`, `delayMs`, `trigger`
  (`where` as KIR with its `regex` table), `content`, and as applicable `variant`, `survey` (the `srv_` id) with
  `surveyDef` (the survey's wire form).
  """
  @spec wire(InAppMessage.t(), map(), String.t() | nil, map() | nil) :: map()
  def wire(m, content, variant \\ nil, survey \\ nil) do
    trigger =
      case m.compiled["where"] do
        %{"kir" => kir} = w ->
          m.spec["trigger"]
          |> Map.delete("where")
          |> Map.merge(%{"where" => kir, "regex" => w["regex"] || %{}})

        _ ->
          m.spec["trigger"]
      end

    %{
      "id" => m.id,
      "key" => m.key,
      "version" => m.version,
      "kind" => m.kind,
      "priority" => m.spec["priority"] || 50,
      "delayMs" => m.spec["delay_ms"] || 0,
      "trigger" => trigger,
      "content" => content
    }
    |> put("variant", variant)
    |> put(
      "dismissForever",
      if(get_in(m.spec, ["frequency", "dismiss_forever"]) == true, do: true)
    )
    |> put("survey", m.spec["survey"])
    |> put("surveyDef", survey)
  end

  defp put(map, _k, nil), do: map
  defp put(map, k, v), do: Map.put(map, k, v)

  # -- inbox

  @doc """
  The inbox of `ctx`'s user (`user.id`) at `now`: unexpired entries of messages that are not archived, newest
  first, as `wire/4` plus `inbox` (`at`, `read`); a `survey` entry only while its survey may be placed.
  """
  @spec inbox(String.t(), map(), integer()) :: [map()]
  def inbox(env_id, ctx, now) do
    entries = entries(env_id, get_in(ctx, ["user", "id"]), now)
    keys = Enum.map(entries, & &1["key"])

    by_key =
      if keys == [],
        do: %{},
        else:
          from(m in InAppMessage,
            where: m.env_id == ^env_id and m.key in ^keys and m.status != "archived"
          )
          |> Repo.all()
          |> Map.new(&{&1.key, &1})

    for e <- entries,
        m = by_key[e["key"]],
        m != nil,
        {:ok, survey} <- [survey(m, %{env: env_id, ctx: ctx, now: now})] do
      m
      |> wire(m.spec["content"] || %{}, nil, survey)
      |> Map.put("inbox", %{"at" => e["at"], "read" => e["read"] == true})
    end
  end

  defp entries(env_id, usr, now) do
    case UserKV.get(env_id, usr, @inbox) do
      {:ok, %{value: l}} when is_list(l) -> live_entries(l, now)
      _ -> []
    end
  end

  defp live_entries(l, now),
    do:
      Enum.filter(
        l,
        &(is_map(&1) and is_binary(&1["key"]) and (&1["expires_at"] || now + 1) > now)
      )

  @doc """
  Puts message `key` into `usr`'s inbox (`ttl_ms`, default 30 days): newest first, one entry per key (a repeat
  moves it to the top unread), at most #{@inbox_max} (the oldest drop). Returns the entry.
  """
  @spec inbox_add(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def inbox_add(env_id, usr, key, opts \\ []) do
    now = opts[:now] || System.os_time(:millisecond)
    ttl = opts[:ttl_ms] || @inbox_ttl

    with {:ok, m} <- get(env_id, key),
         :ok <- not_archived(m) do
      entry = %{"key" => m.key, "at" => now, "expires_at" => now + ttl, "read" => false}

      put = fn l ->
        Enum.take([entry | Enum.reject(live_entries(l, now), &(&1["key"] == m.key))], @inbox_max)
      end

      with {:ok, _} <- update_inbox(env_id, usr, opts, put), do: {:ok, entry}
    end
  end

  defp update_inbox(env_id, usr, opts, fun) do
    UserKV.update(@system, env_id, usr, @inbox, &fun.(if(is_list(&1), do: &1, else: [])),
      ttl_ms: @inbox_ttl,
      idem: opts[:idem]
    )
  end

  # -- events

  @doc """
  The `Ket.Ingest.FanOut` observer: applies the `$message_*` events of an acknowledged batch (`ctx` as
  `Ket.Ingest.FanOut`). Never raises.
  """
  @spec observe(map(), [tuple()]) :: :ok
  def observe(%{import?: true}, _events), do: :ok

  def observe(%{env_id: env_id} = ctx, events) do
    for ev <- events, elem(ev, 0) in @events, usr = owner(env_id, ctx, ev), usr != nil do
      record(env_id, usr, ev)
    end

    :ok
  rescue
    e ->
      Logger.warning("ket in-app: message events failed: #{Exception.message(e)}")
      :ok
  end

  # the user the event is about, when it may change their state (01 §4.7)
  defp owner(env_id, ctx, ev) do
    {anon, app} = {elem(ev, 2), elem(ev, 3)}

    cond do
      is_binary(app) and app != "" ->
        # the same rule as serving (`Ket.Feedback.Surveys.markable?/2`): a claimed appId changes nothing
        if ctx[:key_kind] == :sk or elem(ev, 13) == true,
          do: Ket.ID.derive_user(env_id, :app_user, app)

      is_binary(anon) and anon != "" ->
        Ket.ID.derive_user(env_id, :anonymous, anon)

      true ->
        nil
    end
  end

  defp record(env_id, usr, ev) do
    props =
      case Jason.decode(elem(ev, 8) || "{}") do
        {:ok, %{} = p} -> p
        _ -> %{}
      end

    with key when is_binary(key) <- props["$message_key"],
         {:ok, m} <- get(env_id, key) do
      apply_event(elem(ev, 0), m, usr, props, %{ts: elem(ev, 1), idem: idem(ev)})
    end
  end

  defp idem(ev) do
    case elem(ev, 7) do
      <<_::128>> = u -> "iam:" <> Base.encode16(u, case: :lower)
      u when is_binary(u) -> "iam:" <> u
      _ -> nil
    end
  end

  defp apply_event("$message_shown", m, usr, props, e) do
    keep = min(max(get_in(m.spec, ["frequency", "max_impressions"]) || 1, 1), @recent_max)

    count(m, usr, e, fn c ->
      c
      |> Map.put("n", (c["n"] || 0) + 1)
      |> Map.put("last", e.ts)
      |> Map.put("recent", Enum.take([e.ts | List.wrap(c["recent"])], keep))
    end)

    if m.kind == "survey", do: Surveys.mark_shown(m.env_id, usr, e.ts)

    if marketing?(m) do
      caps = env_caps(m.env_id)

      Caps.check_and_reserve(m.env_id, usr, "in_app", "marketing", caps,
        now_ms: e.ts,
        idem: e.idem
      )
    end

    if props["$inbox"] == true, do: inbox_mark(m, usr, e, &Map.put(&1, "read", true))
    :ok
  end

  defp apply_event("$message_dismissed", m, usr, props, e) do
    count(m, usr, e, &Map.put(&1, "dismissed", e.ts))
    if props["$inbox"] == true, do: inbox_mark(m, usr, e, fn _ -> nil end)
    :ok
  end

  defp apply_event("$message_clicked", m, usr, _props, e) do
    count(m, usr, e, &Map.put(&1, "clicked", e.ts))
    :ok
  end

  defp count(m, usr, e, fun) do
    UserKV.update(
      @system,
      m.env_id,
      usr,
      "$iam." <> m.key,
      &fun.(if(is_map(&1), do: &1, else: %{})),
      idem: e.idem && e.idem <> ":c"
    )
  end

  # `fun` maps the entry of `m` (nil removes it)
  defp inbox_mark(m, usr, e, fun) do
    update_inbox(m.env_id, usr, [idem: e.idem && e.idem <> ":i"], fn l ->
      Enum.flat_map(l, fn
        %{"key" => k} = entry when k == m.key -> List.wrap(fun.(entry))
        entry -> [entry]
      end)
    end)
  end

  defp invalid(msg, reason), do: {:error, Error.new(:invalid_input, msg, %{reason: reason})}
end
