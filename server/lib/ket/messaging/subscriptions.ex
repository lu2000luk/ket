defmodule Ket.Messaging.Subscriptions do
  @moduledoc """
  Subscription topics (project level) and per-user choices (env level), 05 §2.3, §11.8, §12.3. A user's status for
  a topic on a channel is their `user_subscriptions` row, else the topic default; an `opted_in` default reads
  `opted_out` for users in an opt-in consent region (`Ket.Compliance.Consent` region map) or everywhere with the
  env setting `opt_in_everywhere`, until an explicit opt-in. "Unsubscribe from all" (`unsubscribe_all/4`,
  `Ket.Messaging.Unsubscribe`) suppresses every marketing send until the user opts in to a topic again.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}
  alias Ket.Messaging.{Subscription, Topic, Unsubscribe}

  @sources ~w(preference_center one_click api sdk import)

  @doc "Sources a choice may record."
  def sources, do: @sources

  @doc "Creates a topic of the target's project."
  @spec create_topic(map(), map()) :: {:ok, Topic.t()} | {:error, Error.t()}
  def create_topic(target, attrs) do
    %Topic{project_id: target.project_id}
    |> Topic.changeset(attrs)
    |> Repo.insert()
    |> result()
  end

  @doc "Updates a topic (`name`, `channels`, `default_status`; the key is fixed)."
  @spec update_topic(map(), String.t(), map()) :: {:ok, Topic.t()} | {:error, Error.t()}
  def update_topic(target, key, attrs) do
    with {:ok, t} <- get_topic(target.project_id, key),
         do: t |> Topic.changeset(Map.delete(attrs, :key)) |> Repo.update() |> result()
  end

  @doc "Deletes a topic and every choice made for it."
  @spec delete_topic(map(), String.t()) :: {:ok, Topic.t()} | {:error, Error.t()}
  def delete_topic(target, key) do
    Repo.transact_write(fn ->
      with {:ok, t} <- get_topic(target.project_id, key) do
        Repo.delete_all(from(s in Subscription, where: s.topic_id == ^t.id))
        Repo.delete(t)
      end
    end)
  end

  @doc "A page of the project's topics by key."
  @spec page_topics(map(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page_topics(target, opts),
    do:
      Repo.Page.query(
        from(t in Topic, where: t.project_id == ^target.project_id),
        [asc: :key, asc: :id],
        opts[:limit],
        opts[:after]
      )

  @doc "The project's topic `key`."
  @spec get_topic(String.t(), String.t()) :: {:ok, Topic.t()} | {:error, Error.t()}
  def get_topic(project_id, key) do
    case Repo.one(from(t in Topic, where: t.project_id == ^project_id and t.key == ^key)) do
      nil -> {:error, Error.new(:not_found, "topic #{inspect(key)} not found")}
      t -> {:ok, t}
    end
  end

  @doc """
  Every topic of the project with the user's status per channel: `[%{topic, name, channel, status, source}]`
  (`source` nil when the status is the default). `opt_in?` is whether the user needs an explicit opt-in.
  """
  @spec for_user(String.t(), String.t(), String.t(), boolean()) :: [map()]
  def for_user(project_id, env_id, user_id, opt_in?) do
    topics = Repo.all(from(t in Topic, where: t.project_id == ^project_id, order_by: t.key))

    rows =
      Repo.all(from(s in Subscription, where: s.env_id == ^env_id and s.user_id == ^user_id))
      |> Map.new(&{{&1.topic_id, &1.channel}, &1})

    for t <- topics, ch <- t.channels do
      case rows[{t.id, ch}] do
        nil ->
          %{topic: t.key, name: t.name, channel: ch, status: default(t, opt_in?), source: nil}

        s ->
          %{topic: t.key, name: t.name, channel: ch, status: s.status, source: s.source}
      end
    end
  end

  @doc """
  Sets the user's choices `[%{topic, channel?, status}]` (no channel: every channel of the topic) from `source`.
  Unknown topics or channels the topic does not have are `invalid_input`; nothing is written then. An opt-in
  clears the user's "unsubscribe from all"; `opts` `unsubscribe_all: true` sets it, `false` clears it. One
  transaction: committed when this returns.
  """
  @spec set_for_user(String.t(), String.t(), String.t(), [map()], String.t(), keyword()) ::
          :ok | {:error, Error.t()}
  def set_for_user(project_id, env_id, user_id, choices, source, opts \\ []) do
    topics =
      Repo.all(from(t in Topic, where: t.project_id == ^project_id)) |> Map.new(&{&1.key, &1})

    now = DateTime.utc_now()

    rows =
      for c <- choices, ch <- channels(topics[c.topic], c[:channel]) do
        if ch == :invalid,
          do: :invalid,
          else: %{
            env_id: env_id,
            user_id: user_id,
            topic_id: topics[c.topic].id,
            channel: ch,
            status: c.status,
            source: source,
            updated_at: now
          }
      end

    cond do
      source not in @sources ->
        {:error, Error.new(:invalid_input, "unknown source", %{field: "source"})}

      :invalid in rows or Enum.any?(choices, &(&1.status not in ~w(opted_in opted_out))) ->
        {:error, Error.new(:invalid_input, "unknown topic, channel or status")}

      true ->
        write(env_id, user_id, rows, all_flag(choices, opts[:unsubscribe_all]), source, now)
    end
  end

  # the "unsubscribed from all" mark: set or cleared as asked; any opt-in clears it; else left as is (nil)
  defp all_flag(_choices, all) when is_boolean(all), do: all
  defp all_flag(choices, _), do: if(Enum.any?(choices, &(&1.status == "opted_in")), do: false)

  defp write(env_id, user_id, rows, all, source, now) do
    Repo.transact_write(fn ->
      if rows != [],
        do:
          Repo.insert_all(Subscription, rows,
            on_conflict: {:replace, [:status, :source, :updated_at]},
            conflict_target: [:env_id, :user_id, :topic_id, :channel]
          )

      case all do
        true ->
          Repo.insert_all(
            Unsubscribe,
            [%{env_id: env_id, user_id: user_id, source: source, inserted_at: now}],
            on_conflict: :nothing,
            conflict_target: [:env_id, :user_id]
          )

        false ->
          Repo.delete_all(unsubscribe_q(env_id, user_id))

        nil ->
          :ok
      end

      {:ok, :ok}
    end)
    |> case do
      {:ok, _} -> :ok
      err -> err
    end
  end

  @doc """
  "Unsubscribe from all" (preference center, one-click unsubscribe): every topic of the project opted out on every
  channel, and the user marked so every marketing send is suppressed until they opt in again. One transaction.
  """
  @spec unsubscribe_all(String.t(), String.t(), String.t(), String.t()) ::
          :ok | {:error, Error.t()}
  def unsubscribe_all(project_id, env_id, user_id, source) do
    keys = Repo.all(from(t in Topic, where: t.project_id == ^project_id, select: t.key))
    choices = for k <- keys, do: %{topic: k, status: "opted_out"}
    set_for_user(project_id, env_id, user_id, choices, source, unsubscribe_all: true)
  end

  @doc "Whether the user unsubscribed from all marketing (and has not opted in since)."
  @spec unsubscribed_all?(String.t(), String.t()) :: boolean()
  def unsubscribed_all?(env_id, user_id), do: Repo.exists?(unsubscribe_q(env_id, user_id))

  defp unsubscribe_q(env_id, user_id),
    do: from(u in Unsubscribe, where: u.env_id == ^env_id and u.user_id == ^user_id)

  defp channels(nil, _), do: [:invalid]
  defp channels(t, nil), do: t.channels
  defp channels(t, ch), do: if(ch in t.channels, do: [ch], else: [:invalid])

  @doc """
  Whether the user may receive `topic` (a key) on `channel`; `false` for a topic the project lacks (a deleted
  topic took its opt-outs with it, and a typo must not skip the check).
  """
  @spec allowed?(String.t(), String.t(), String.t(), String.t(), String.t(), boolean()) ::
          boolean()
  def allowed?(project_id, env_id, user_id, topic, channel, opt_in?) do
    case get_topic(project_id, topic) do
      {:error, _} ->
        false

      {:ok, t} ->
        q =
          from(s in Subscription,
            where:
              s.env_id == ^env_id and s.user_id == ^user_id and s.topic_id == ^t.id and
                s.channel == ^channel,
            select: s.status
          )

        (Repo.one(q) || default(t, opt_in?)) == "opted_in"
    end
  end

  defp default(%Topic{default_status: "opted_in"}, true), do: "opted_out"
  defp default(%Topic{default_status: s}, _), do: s

  defp result({:error, %Ecto.Changeset{} = cs}), do: {:error, Error.from_changeset(cs)}
  defp result(other), do: other
end
