defmodule Ket.Query.Builder.Relations do
  @moduledoc """
  The joins the visual query builder offers as plain choices (15 §7.3). No free join conditions: each relation
  prints the KetQL sugar or the join the SQL editor would use.

    * sugar relations (`user`, `session`, `group`) print nothing of their own: their columns are the KetQL sugar
      `user.properties.*`, `user.kv.*`, `session.*` and `groups.<type>.properties.*`, joined by the translator.
      They exist on every view whose sugar supports them (`Ket.Query.KetQL.caps/1`);
    * aggregated relations print one `LEFT JOIN (SELECT <key>, <measures> FROM <view> [WHERE timestamp >= …]
      GROUP BY <key>) AS <alias> USING (<key>)`; their measures are columns `<alias>.<measure name>`.

  Ids are `<source>.<name>`, as in the state's `joins[].relation`.
  """
  alias Ket.Query.KetQL

  @sugar [
    %{name: "user", label: "their user", cap: :user, to: "users"},
    %{name: "session", label: "their session", cap: :session, to: "sessions"},
    %{name: "group", label: "their group", cap: :groups, to: "groups"}
  ]

  @aggregated [
    %{from: "users", name: "events", label: "their events", to: "events", key: "user_id"},
    %{from: "sessions", name: "events", label: "their events", to: "events", key: "session_id"},
    %{from: "users", name: "crashes", label: "their crashes", to: "crashes", key: "user_id"},
    %{from: "users", name: "feedback", label: "their feedback", to: "feedback", key: "user_id"},
    %{
      from: "users",
      name: "ai_requests",
      label: "their AI requests",
      to: "ai_requests",
      key: "user_id"
    },
    %{
      from: "ai_requests",
      name: "conversation",
      label: "the conversation",
      to: "ai_requests",
      key: "conversation_id"
    },
    # KRM series and their points (26 §15.1); a series hash is unique within the env's row policy
    %{
      from: "krm_series",
      name: "samples",
      label: "its raw samples",
      to: "krm_samples",
      key: "series_hash"
    },
    %{
      from: "krm_series",
      name: "rollups",
      label: "its rollups",
      to: "krm_rollups",
      key: "series_hash"
    }
  ]

  @doc "Every relation of `source`: `[%{id, name, label, kind, to, key}]` (`kind` `sugar` or `aggregated`)."
  @spec list(String.t()) :: [map]
  def list(source) do
    caps = KetQL.caps(source)

    sugar =
      for r <- @sugar, r.cap in caps do
        %{
          id: source <> "." <> r.name,
          name: r.name,
          label: r.label,
          kind: "sugar",
          to: r.to,
          key: nil
        }
      end

    agg =
      for r <- @aggregated, r.from == source do
        %{
          id: source <> "." <> r.name,
          name: r.name,
          label: r.label,
          kind: "aggregated",
          to: r.to,
          key: r.key
        }
      end

    sugar ++ agg
  end

  @doc "The relation `id` (`<source>.<name>`, or the bare name) of `source`, or `:error`."
  @spec fetch(String.t(), term) :: {:ok, map} | :error
  def fetch(source, id) when is_binary(id) do
    name =
      case String.split(id, ".", parts: 2) do
        [^source, n] -> n
        [n] -> n
        _ -> nil
      end

    case Enum.find(list(source), &(&1.name == name)) do
      nil -> :error
      r -> {:ok, r}
    end
  end

  def fetch(_, _), do: :error

  @doc "The aggregated relation of `source` reading `view` by `key`, or nil (for reading a join back)."
  @spec find_aggregated(String.t(), String.t(), String.t()) :: map | nil
  def find_aggregated(source, view, key) do
    Enum.find(list(source), &(&1.kind == "aggregated" and &1.to == view and &1.key == key))
  end
end
