defmodule Ket.Ingest.Compat do
  @moduledoc """
  PostHog and Segment payloads (02 §5.1) rewritten to the Ket JSON batch (02 §5.2), so they share its limits, uuids
  and warnings. Both return `{:ok, token | nil, events}` with the key found in the body.

  PostHog: an event with `$anon_distinct_id`, `$identify` or `properties.$is_identified == true` (what posthog-js sends
  on every event after `identify`) names an identified user, its `distinct_id` is the `app_user_id`; any other
  `distinct_id` is the `anonymous_id` (a client that identifies without these markers is split per kind). The key is
  `api_key` or `token`. Segment: `userId` / `anonymousId`. Numeric ids are stringified.
  """

  alias Ket.Ingest.JSON

  defp g(map, key), do: JSON.get(map, key)

  @posthog_drop ~w($set $set_once $anon_distinct_id distinct_id token)

  @spec posthog(term()) :: {:ok, String.t() | nil, [map()]} | :error
  def posthog(%{"batch" => batch} = body) when is_list(batch),
    do: {:ok, key(body), Enum.map(batch, &posthog_event/1)}

  def posthog(%{} = body), do: {:ok, key(body), [posthog_event(body)]}
  def posthog(_), do: :error

  defp key(body), do: g(body, "api_key") || g(body, "token")

  defp posthog_event(%{} = e) do
    props = if is_map(g(e, "properties")), do: g(e, "properties"), else: %{}
    anon = id(g(props, "$anon_distinct_id"))
    did = id(g(e, "distinct_id") || g(props, "distinct_id"))

    ids =
      if anon != nil or g(e, "event") == "$identify" or g(props, "$is_identified") == true,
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

  defp posthog_event(other), do: other

  defp id(n) when is_integer(n), do: Integer.to_string(n)
  defp id(v), do: v

  @segment_types ~w(track identify page screen group alias)

  @doc "Segment call `type` (`track`, `identify`, `page`, `screen`, `group`, `alias`, `batch`) with an sk as write key."
  @spec segment(String.t(), term()) :: {:ok, [map()]} | :error
  def segment("batch", %{"batch" => batch}) when is_list(batch) do
    # a malformed entry stays in place (rejected `invalid_event`), so `rejected[].index` is the client's index
    {:ok,
     Enum.map(batch, fn
       %{"type" => t} = m when t in @segment_types -> segment_event(t, m)
       _ -> :invalid
     end)}
  end

  def segment(type, %{} = m) when type in @segment_types,
    do: {:ok, [segment_event(type, m)]}

  def segment(_, _), do: :error

  defp segment_event(type, m) do
    props = if is_map(g(m, "properties")), do: g(m, "properties"), else: %{}
    traits = if is_map(g(m, "traits")), do: g(m, "traits"), else: %{}

    base = %{
      "app_user_id" => id(g(m, "userId")),
      "anonymous_id" => id(g(m, "anonymousId")),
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
