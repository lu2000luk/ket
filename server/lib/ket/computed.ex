defmodule Ket.Computed do
  @moduledoc """
  Computed values (02 §11): data written by scripts, jobs or the app API and read by apps over `/c/v1`.

  A **definition** (`cmp_`, per project) fixes a key's `scope` (`:global` | `:user`), `visibility` (`:secret` |
  `:public_verified` | `:public`, enforced by `Ket.Computed.Auth`), default `ttl_seconds`, an optional `value_schema`
  and `webhook`. `put/5` defines a missing key on first write: scope from the presence of `:user_id`, visibility
  `:public` when `public: true`, else `:secret` (02 §11.3 risk: user data defaults to secret); `public:` is ignored
  once the definition exists (change it with `define/2`).

  A **value** (per env, and per user for user scope) is JSON of at most #{64 * 1024} bytes with a `version` that is
  monotonic per `(env, key, user)`, also across deletes: a delete keeps a tombstone row, so an old ETag never matches
  a later value. Expired values read as missing.

  Reads: env → project, definitions and global values are held per node in `Ket.Computed.Cache` (no app-DB call on a
  hit, 02 §11.2). Shortcut: user-scoped values are read from the app DB (one PK lookup) instead of the shard owner of
  02 §11.2; move them to `Ket.Shard` when the miss budget needs it.

  ## Change notifications (for push delivery, 02 §11.3)

  After every committed `put/5` or effective `delete/4` (and only after the outermost transaction commits, through
  `Ket.Repo.after_commit/1`), this message goes to Phoenix PubSub (`Ket.PubSub`) topic `"computed:<env_id>"`:

      {:computed_changed,
       %{env_id: "env_…", key: "k", scope: :global | :user, user_id: "usr_…" | nil, version: 7,
         etag: ~s("7"), deleted?: false}}

  `user_id` is the canonical `usr_` id (`Ket.ID.derive_user(env_id, :app_user, app_user_id)`); `etag` is the value the
  `/c/v1` reads send for that value. The value itself is not in the message: read it with `get/3`.

  ## Webhooks

  For a definition with `webhook: true`, the write and a `computed.updated` job (`Ket.Webhooks.enqueue/5`, coalesced
  per `(env, key, subject)` to one per second) commit in one transaction; `data.object` is the entry plus `scope`,
  `etag` and `deleted`, with `value` only when it encodes to at most 16 KiB.
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Error,
      Ket.ID,
      Ket.Keys,
      Ket.Repo,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Webhooks
    ],
    exports: [Auth, Cache, Definition, Results]

  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, Error, Repo}
  alias Ket.Computed.{Cache, Definition, Value}

  @max_value 64 * 1024
  # 10 years: keeps `expires_at` representable
  @max_ttl_ms 10 * 365 * 86_400_000

  @type entry :: %{
          key: String.t(),
          user_id: String.t() | nil,
          value: term(),
          version: pos_integer(),
          updated_at: DateTime.t(),
          expires_at: DateTime.t() | nil
        }

  @doc "The PubSub topic of an environment's change notifications."
  def topic(env_id), do: "computed:" <> env_id

  @doc "The strong ETag of a value version."
  def etag(version), do: ~s("#{version}")

  # --- definitions ---------------------------------------------------------------------------------------------

  @doc """
  Creates or updates the definition `attrs.key` of a project. `scope` cannot change once defined (`conflict`).
  Defaults: scope `global`, visibility `secret`.
  """
  @spec define(String.t(), map()) :: {:ok, Definition.t()} | {:error, Error.t()}
  def define(project_id, attrs) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    case Repo.get_by(Definition, project_id: project_id, key: attrs["key"]) do
      nil ->
        %Definition{project_id: project_id} |> Definition.changeset(attrs) |> save()

      %Definition{} = d ->
        if attrs["scope"] && to_string(attrs["scope"]) != to_string(d.scope),
          do: {:error, Error.new(:conflict, "the scope of #{d.key} cannot change")},
          else: d |> Definition.changeset(Map.delete(attrs, "scope")) |> save()
    end
  end

  defp save(changeset) do
    case Repo.insert_or_update(changeset) do
      {:ok, d} ->
        publish_definition(d)
        {:ok, d}

      {:error, cs} ->
        {:error, Error.from_changeset(cs)}
    end
  end

  defp publish_definition(d),
    do:
      Repo.after_commit(fn ->
        Cache.publish(
          {:def, d.project_id, d.key},
          DateTime.to_unix(d.updated_at, :microsecond),
          d
        )
      end)

  @spec list_definitions(String.t()) :: [Definition.t()]
  def list_definitions(project_id),
    do:
      Repo.all(
        from d in Definition,
          where: d.project_id == ^project_id and is_nil(d.deleted_at),
          order_by: d.key
      )

  @doc "One page of `list_definitions/1` (`Ket.Repo.Page`): `opts` `limit`, `after`."
  @spec page_definitions(String.t(), keyword()) ::
          {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page_definitions(project_id, opts),
    do:
      Repo.Page.query(
        from(d in Definition, where: d.project_id == ^project_id and is_nil(d.deleted_at)),
        [asc: :key],
        opts[:limit],
        opts[:after]
      )

  @doc "The definition of `key` in the project of `env_id` (cached), or nil."
  @spec definition(String.t(), String.t()) :: Definition.t() | nil
  def definition(env_id, key) do
    with project_id when is_binary(project_id) <- project_of(env_id),
         do: Cache.fetch({:def, project_id, key}, fn -> load_definition(project_id, key) end)
  end

  defp load_definition(project_id, key) do
    case Repo.one(
           from d in Definition,
             where: d.project_id == ^project_id and d.key == ^key and is_nil(d.deleted_at)
         ) do
      # a miss is not cached: any pk could fill the table with random keys
      nil -> {nil, nil}
      d -> {DateTime.to_unix(d.updated_at, :microsecond), d}
    end
  end

  defp project_of(env_id) do
    Cache.fetch({:env, env_id}, fn ->
      case Ket.Tenancy.get_environment(env_id) do
        nil -> {0, nil}
        env -> {0, env.project_id}
      end
    end)
  end

  # --- values --------------------------------------------------------------------------------------------------

  @doc "The live value of `key` (for `user_id` when user-scoped), or nil."
  @spec get(String.t(), String.t(), String.t() | nil) ::
          {:ok, entry() | nil} | {:error, Error.t()}
  def get(env_id, key, user_id \\ nil) do
    with {:ok, _definition, entry} <- read(env_id, key, user_id), do: {:ok, entry}
  end

  @doc """
  The definition and live value of `key`: `{:ok, definition | nil, entry | nil}`. The entry is nil when the key is
  undefined, the definition's scope does not match the presence of `user_id`, or the value is missing or expired.
  """
  @spec read(String.t(), String.t(), String.t() | nil) ::
          {:ok, Definition.t() | nil, entry() | nil} | {:error, Error.t()}
  def read(env_id, key, user_id) do
    with {:ok, subject} <- subject(user_id) do
      d = definition(env_id, key)
      {:ok, d, live(read_value(env_id, d, subject))}
    end
  end

  defp read_value(env_id, %Definition{scope: :global} = d, ""),
    do: Cache.fetch({:val, env_id, d.key}, fn -> load_value(env_id, d, "") end)

  defp read_value(env_id, %Definition{scope: :user} = d, subject) when subject != "",
    do: env_id |> load_value(d, subject) |> elem(1)

  defp read_value(_env_id, _d, _subject), do: nil

  defp load_value(env_id, d, subject) do
    q =
      from v in Value,
        where: v.env_id == ^env_id and v.definition_id == ^d.id and v.subject == ^subject

    case Repo.one(q) do
      nil -> {0, nil}
      row -> {row.version, entry(d.key, row)}
    end
  end

  defp entry(key, row),
    do: %{
      key: key,
      user_id: user_of(row.subject),
      value: Jason.decode!(row.value),
      version: row.version,
      updated_at: row.updated_at,
      expires_at: row.expires_at
    }

  defp live(%{expires_at: %DateTime{} = exp} = entry),
    do: if(DateTime.compare(exp, DateTime.utc_now()) == :gt, do: entry)

  defp live(entry), do: entry

  @doc """
  Sets `key` to `value` (in the env, and for `opts[:user_id]` when user-scoped). Opts: `user_id:` (`usr_`), `ttl_ms:`
  (default: the definition's `ttl_seconds`), `public:` (only when this write creates the definition).
  """
  @spec put(Actor.t(), String.t(), String.t(), term(), keyword()) ::
          {:ok, entry()} | {:error, Error.t()}
  def put(%Actor{} = actor, env_id, key, value, opts \\ []) do
    with {:ok, subject} <- subject(opts[:user_id]),
         {:ok, json} <- encode(value),
         {:ok, ttl} <- ttl(opts[:ttl_ms]),
         {:ok, d} <- definition_for_write(env_id, key, subject, opts[:public]) do
      now = DateTime.utc_now()
      expires_at = expiry(now, ttl || (d.ttl_seconds && d.ttl_seconds * 1000))

      row = %{
        env_id: env_id,
        definition_id: d.id,
        subject: subject,
        value: json,
        version: 1,
        computed_by: actor.id,
        expires_at: expires_at,
        updated_at: now
      }

      write(d, fn ->
        update =
          from v in Value,
            update: [
              set: [
                value: ^json,
                computed_by: ^actor.id,
                expires_at: ^expires_at,
                updated_at: ^now
              ],
              inc: [version: 1]
            ]

        {1, [%{version: version}]} =
          Repo.insert_all(Value, [row],
            on_conflict: update,
            conflict_target: [:env_id, :definition_id, :subject],
            returning: [:version]
          )

        entry = %{entry(key, %{row | version: version}) | value: value}
        changed(actor, env_id, d, subject, entry, false)
        {:ok, entry}
      end)
    end
  end

  @doc "Deletes the value of `key` (for `opts[:user_id]`). `{:ok, false}` when there was no live value."
  @spec delete(Actor.t(), String.t(), String.t(), keyword()) ::
          {:ok, boolean()} | {:error, Error.t()}
  def delete(%Actor{} = actor, env_id, key, opts \\ []) do
    with {:ok, subject} <- subject(opts[:user_id]),
         :ok <- check_key(key) do
      case definition(env_id, key) do
        %Definition{} = d -> tombstone(actor, env_id, d, subject)
        nil -> {:ok, false}
      end
    end
  end

  defp tombstone(actor, env_id, d, subject),
    do: write(d, fn -> do_tombstone(actor, env_id, d, subject) end)

  defp do_tombstone(actor, env_id, d, subject) do
    now = DateTime.utc_now()

    q =
      from v in Value,
        where:
          v.env_id == ^env_id and v.definition_id == ^d.id and v.subject == ^subject and
            (is_nil(v.expires_at) or v.expires_at > ^now),
        select: v.version

    case Repo.update_all(q,
           set: [value: "null", computed_by: actor.id, expires_at: now, updated_at: now],
           inc: [version: 1]
         ) do
      {0, _} ->
        {:ok, false}

      {1, [version]} ->
        entry = %{
          key: d.key,
          user_id: user_of(subject),
          value: nil,
          version: version,
          updated_at: now,
          expires_at: now
        }

        changed(actor, env_id, d, subject, entry, true)
        {:ok, true}
    end
  end

  # a webhook key's write and its webhook job commit together (the job must survive a node restart)
  defp write(%Definition{webhook: true}, fun) do
    if Repo.in_transaction?(), do: fun.(), else: Repo.transact_write(fun)
  end

  defp write(_d, fun), do: fun.()

  defp changed(actor, env_id, d, subject, entry, deleted?) do
    if d.webhook do
      Ket.Webhooks.enqueue("computed.updated", env_id, actor, webhook_object(d, entry, deleted?),
        coalesce: "computed:#{env_id}:#{d.key}:#{subject}"
      )
    end

    Repo.after_commit(fn ->
      if subject == "", do: Cache.publish({:val, env_id, d.key}, entry.version, entry)

      Phoenix.PubSub.broadcast(
        Ket.PubSub,
        topic(env_id),
        {:computed_changed,
         %{
           env_id: env_id,
           key: d.key,
           scope: d.scope,
           user_id: entry.user_id,
           version: entry.version,
           etag: etag(entry.version),
           deleted?: deleted?
         }}
      )
    end)
  end

  # 02 §11.3: the value is in the event when it is at most 16 KiB, else the receiver reads it with its secret key
  defp webhook_object(d, entry, deleted?) do
    object =
      entry
      |> Map.take([:key, :user_id, :version, :updated_at, :expires_at])
      |> Map.merge(%{scope: d.scope, etag: etag(entry.version), deleted: deleted?})

    if not deleted? and byte_size(Jason.encode!(entry.value)) <= 16 * 1024,
      do: Map.put(object, :value, entry.value),
      else: object
  end

  defp definition_for_write(env_id, key, subject, public) do
    scope = if subject == "", do: :global, else: :user

    with :ok <- check_key(key) do
      case definition(env_id, key) || auto_define(env_id, key, scope, public) do
        %Definition{scope: ^scope} = d ->
          {:ok, d}

        %Definition{} ->
          invalid("#{key} is not #{scope}-scoped", "scope_mismatch")

        nil ->
          {:error, Error.new(:not_found, "environment not found")}
      end
    end
  end

  defp auto_define(env_id, key, scope, public) do
    with project_id when is_binary(project_id) <- project_of(env_id) do
      now = DateTime.utc_now()

      Repo.insert_all(
        Definition,
        [
          %{
            id: Ket.ID.generate("cmp"),
            project_id: project_id,
            key: key,
            scope: scope,
            visibility: if(public == true, do: :public, else: :secret),
            webhook: false,
            inserted_at: now,
            updated_at: now
          }
        ],
        on_conflict: :nothing,
        conflict_target: [:project_id, :key]
      )

      {_, d} = load_definition(project_id, key)
      if d, do: publish_definition(d)
      d
    end
  end

  # --- validation ----------------------------------------------------------------------------------------------

  @doc false
  def key_format, do: ~r/\A[A-Za-z0-9_.:-]{1,200}\z/

  defp check_key(key) when is_binary(key) do
    if Regex.match?(key_format(), key),
      do: :ok,
      else: invalid("key must be 1..200 of A-Z a-z 0-9 _ . : -", "invalid_key")
  end

  defp check_key(_), do: invalid("key must be a string", "invalid_key")

  # shortcut: `value_schema` is stored, not enforced (no JSON Schema validator in the deps yet)
  defp encode(value) do
    case Jason.encode(value) do
      {:ok, json} when byte_size(json) <= @max_value -> {:ok, json}
      _ -> invalid("value must be JSON of at most #{@max_value} bytes", "invalid_value")
    end
  end

  defp ttl(nil), do: {:ok, nil}
  defp ttl(ms) when is_integer(ms) and ms > 0 and ms <= @max_ttl_ms, do: {:ok, ms}
  defp ttl(_), do: invalid("ttl_ms must be an integer in 1..#{@max_ttl_ms}", "invalid_ttl")

  @doc false
  def max_ttl_ms, do: @max_ttl_ms

  defp expiry(_now, nil), do: nil
  defp expiry(now, ms), do: DateTime.add(now, ms, :millisecond)

  # the stored subject: '' for global, the 16 id bytes as lowercase hex for a user (02 §11.1)
  defp subject(nil), do: {:ok, ""}

  defp subject(user_id) do
    case Ket.ID.decode(user_id, "usr") do
      {:ok, bin} -> {:ok, Base.encode16(bin, case: :lower)}
      :error -> {:error, Error.new(:invalid_id, "user_id must be a usr_ id")}
    end
  end

  defp user_of(""), do: nil
  defp user_of(hex), do: Ket.ID.encode("usr", Base.decode16!(hex, case: :lower))

  defp invalid(message, reason),
    do: {:error, Error.new(:invalid_input, message, %{reason: reason})}

  @doc """
  DSR (06 §5.6.2 `app:computed`): `user_id`'s per-user values in `env_id` as `%{key, value, version, updated_at}`
  (deleted ones left out).
  """
  @spec user_values(String.t(), String.t()) :: [map()]
  def user_values(env_id, user_id) do
    {:ok, s} = subject(user_id)

    Repo.all(
      from(v in Value,
        join: d in Definition,
        on: d.id == v.definition_id,
        where: v.env_id == ^env_id and v.subject == ^s and v.value != "null",
        order_by: d.key,
        select: %{key: d.key, value: v.value, version: v.version, updated_at: v.updated_at}
      )
    )
    |> Enum.map(&%{&1 | value: Jason.decode!(&1.value)})
  end

  @doc """
  DSR erasure (06 §5.6.2): deletes `user_ids`' per-user value rows in `env_id` (not tombstones: the rows go).
  Values cached on a node stay until their cache entry expires. Returns the rows deleted.
  """
  @spec erase_users(String.t(), [String.t()]) :: non_neg_integer()
  def erase_users(env_id, user_ids) do
    subjects = for u <- user_ids, {:ok, s} <- [subject(u)], do: s

    {n, _} =
      Repo.delete_all(from(v in Value, where: v.env_id == ^env_id and v.subject in ^subjects))

    n
  end

  @doc """
  Retention (06 §5.5.1 `computed` inactive days): turns `env_id`'s per-user values (live or past their TTL) not
  written since `before` into tombstones (as `delete/4` does: the version still increases, so an old ETag never matches a later
  value). No change notification is sent. Returns the count.
  """
  @spec purge_inactive(String.t(), DateTime.t()) :: non_neg_integer()
  def purge_inactive(env_id, before) do
    now = DateTime.utc_now()

    # shortcut: one UPDATE per env, not keyset batches; batch it if per-user values reach millions per env
    {n, _} =
      Repo.update_all(
        from(v in Value,
          where:
            v.env_id == ^env_id and v.subject != "" and v.updated_at < ^before and
              v.value != "null"
        ),
        set: [value: "null", computed_by: "retention", expires_at: now, updated_at: now],
        inc: [version: 1]
      )

    n
  end
end
