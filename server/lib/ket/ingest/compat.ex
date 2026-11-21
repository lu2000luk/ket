defmodule Ket.Ingest.Compat do
  @moduledoc """
  PostHog and Segment payloads (02 §5.1) rewritten to the Ket JSON batch (02 §5.2), so they share its limits, uuids
  and warnings. Both return `{:ok, token | nil, events}` with the key found in the body.

  PostHog: an event with `$anon_distinct_id` (or `$identify`) names an identified user, its `distinct_id` is the
  `app_user_id`; any other `distinct_id` is the `anonymous_id`. Segment: `userId` / `anonymousId`.
  """

  alias Ket.Ingest.JSON

  defp g(map, key), do: JSON.get(map, key)

  @posthog_drop ~w($set $set_once $anon_distinct_id distinct_id token)

  @spec posthog(term()) :: {:ok, String.t() | nil, [map()]} | :error
  def posthog(%{"batch" => batch} = body) when is_list(batch),
    do: {:ok, g(body, "api_key"), Enum.map(batch, &posthog_event(&1, g(body, "api_key")))}

  def posthog(%{} = body), do: {:ok, g(body, "api_key"), [posthog_event(body, nil)]}
  def posthog(_), do: :error

  defp posthog_event(%{} = e, _) do
    props = if is_map(g(e, "properties")), do: g(e, "properties"), else: %{}
    anon = g(props, "$anon_distinct_id")
    did = g(e, "distinct_id") || g(props, "distinct_id")

    ids =
      if anon != nil or g(e, "event") == "$identify",
        do: %{"app_user_id" => did, "anonymous_id" => anon},
        else: %{"anonymous_id" => did}

    Map.merge(ids, %{
      "event" => g(e, "event"),
      "ts" => g(e, "timestamp"),
      "uuid" => g(e, "uuid"),
      "properties" => Map.drop(props, @posthog_drop),
      "set" => g(props, "$set"),
      "set_once" => g(props, "$set_once")
    })
  end

  defp posthog_event(other, _), do: other

  @doc "Segment call `type` (`track`, `identify`, `page`, `screen`, `group`, `alias`, `batch`) with an sk as write key."
  @spec segment(String.t(), term()) :: {:ok, [map()]} | :error
  def segment("batch", %{"batch" => batch}) when is_list(batch) do
    {:ok, for(%{"type" => t} = m <- batch, is_binary(t), do: segment_event(t, m))}
  end

  def segment(type, %{} = m) when type in ~w(track identify page screen group alias),
    do: {:ok, [segment_event(type, m)]}

  def segment(_, _), do: :error

  defp segment_event(type, m) do
    props = if is_map(g(m, "properties")), do: g(m, "properties"), else: %{}
    traits = if is_map(g(m, "traits")), do: g(m, "traits"), else: %{}

    base = %{
      "app_user_id" => g(m, "userId"),
      "anonymous_id" => g(m, "anonymousId"),
      "ts" => g(m, "timestamp"),
      "uuid" => g(m, "messageId"),
      "context" => if(is_map(g(m, "context")), do: g(m, "context")),
      "properties" => props
    }

    Map.merge(base, segment_fields(type, m, props, traits))
  end

  defp segment_fields("track", m, _, _), do: %{"event" => g(m, "event")}

  defp segment_fields("identify", _, _, traits), do: %{"event" => "$identify", "set" => traits}

  defp segment_fields("page", m, props, _) do
    page = %{
      "$current_url" => g(props, "url"),
      "$title" => g(props, "title"),
      "$referrer" => g(props, "referrer"),
      "name" => g(m, "name")
    }

    %{"event" => "$pageview", "properties" => Map.merge(props, reject_nil(page))}
  end

  defp segment_fields("screen", m, props, _),
    do: %{"event" => "$screen", "properties" => Map.put(props, "$screen_name", g(m, "name"))}

  defp segment_fields("group", m, _, traits) do
    %{
      "event" => "$groupidentify",
      "properties" => %{"$group_type" => "group", "$group_key" => g(m, "groupId")},
      "set" => traits
    }
  end

  defp segment_fields("alias", m, _, _),
    do: %{"event" => "$create_alias", "properties" => %{"$previous_id" => g(m, "previousId")}}

  defp reject_nil(map), do: for({k, v} <- map, v != nil, into: %{}, do: {k, v})
end
