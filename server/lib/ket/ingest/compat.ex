defmodule Ket.Ingest.Compat do
  @moduledoc """
  PostHog and Segment payloads (02 §5.1) rewritten to the Ket JSON batch (02 §5.2), so they share its limits, uuids
  and warnings. Both return `{:ok, token | nil, events}` with the key found in the body.

  PostHog: an event with `$anon_distinct_id`, `$identify` or `properties.$is_identified == true` (what posthog-js sends
  on every event after `identify`) names an identified user, its `distinct_id` is the `app_user_id`; any other
  `distinct_id` is the `anonymous_id` (a client that identifies without these markers is split per kind). The key is
  `api_key` or `token` of the body, else posthog-js's `properties.token` of the first event; a top-level JSON array
  is a batch (posthog-js `/e/`). `$set`/`$set_once` may be properties or event fields (posthog-python), `$unset`,
  `$groups` and `$session_id` map to `unset`, `groups` and `session_id`.

  PostHog server SDKs (`$lib` `posthog-python`, `posthog-node`, ...) send identified ids without markers, so their
  `distinct_id` is the `app_user_id`.

  Segment: `/v1/<type>` or analytics.js's one-letter paths (`/v1/t`, `/v1/p`, ...), `userId` / `anonymousId`, the write key from Basic auth or the body's `writeKey` (analytics.js);
  `context.page` and `context.library` also fill `$current_url`, `$pathname`, `$referrer`, `$title`, `$lib`,
  `$lib_version`. Numeric ids are stringified. A `uuid` / `messageId` that is not a UUID (Segment's `ajs-…` ids)
  becomes a UUID hashed from it, so a retried message keeps its dedup key.
  """

  alias Ket.Ingest.JSON

  defp g(map, key), do: JSON.get(map, key)

  # server SDKs send no identity markers: their distinct ids are app user ids
  @posthog_server_libs ~w(posthog-python posthog-node posthog-ruby posthog-go posthog-php posthog-java
    posthog-dotnet posthog-elixir posthog-rs)

  @posthog_drop ~w($set $set_once $unset $groups $anon_distinct_id distinct_id token)

  @spec posthog(term()) :: {:ok, String.t() | nil, [map()]} | :error
  def posthog(%{"batch" => batch} = body) when is_list(batch),
    do: {:ok, key(body, batch), Enum.map(batch, &posthog_event/1)}

  def posthog([_ | _] = batch), do: {:ok, key(%{}, batch), Enum.map(batch, &posthog_event/1)}
  def posthog(%{} = body), do: {:ok, key(body, [body]), [posthog_event(body)]}
  def posthog(_), do: :error

  defp key(body, [first | _]) do
    token = with %{} <- first, %{} = props <- g(first, "properties"), do: g(props, "token")
    g(body, "api_key") || g(body, "token") || if(is_binary(token), do: token)
  end

  defp posthog_event(%{} = e) do
    props = if is_map(g(e, "properties")), do: g(e, "properties"), else: %{}
    anon = id(g(props, "$anon_distinct_id"))
    did = id(g(e, "distinct_id") || g(props, "distinct_id"))

    ids =
      if anon != nil or g(e, "event") == "$identify" or g(props, "$is_identified") == true or
           g(props, "$lib") in @posthog_server_libs,
         do: %{"app_user_id" => did, "anonymous_id" => anon},
         else: %{"anonymous_id" => did}

    Map.merge(ids, %{
      "event" => g(e, "event"),
      "ts" => g(e, "timestamp"),
      "uuid" => stable_uuid(g(e, "uuid")),
      "session_id" => g(props, "$session_id"),
      "properties" => Map.drop(props, @posthog_drop),
      "set" => set(e, props),
      "set_once" => g(props, "$set_once") || g(e, "$set_once"),
      "unset" => g(props, "$unset"),
      "groups" => g(props, "$groups")
    })
  end

  defp posthog_event(other), do: other

  # posthog `group_identify` sends the group's properties as `$group_set`
  defp set(e, props) do
    g(props, "$set") || g(e, "$set") ||
      if(g(e, "event") == "$groupidentify", do: g(props, "$group_set"))
  end

  defp id(n) when is_integer(n), do: Integer.to_string(n)
  defp id(v), do: v

  defp stable_uuid(v) when is_binary(v) and v != "" do
    case JSON.uuid(v) do
      {:ok, _} ->
        v

      :error ->
        <<a::48, _::4, b::12, _::2, c::62, _::binary>> = :crypto.hash(:sha256, v)
        {:ok, uuid} = Ecto.UUID.load(<<a::48, 8::4, b::12, 2::2, c::62>>)
        uuid
    end
  end

  defp stable_uuid(_), do: nil

  @segment_types ~w(track identify page screen group alias)
  # analytics.js posts single calls to the one-letter paths
  @segment_short %{
    "t" => "track",
    "i" => "identify",
    "p" => "page",
    "s" => "screen",
    "g" => "group",
    "a" => "alias",
    "b" => "batch"
  }

  @doc "The Segment call type of a URL path segment (`track` or analytics.js's `t`), or nil."
  @spec segment_type(String.t()) :: String.t() | nil
  def segment_type(path) when path in @segment_types or path == "batch", do: path
  def segment_type(path), do: Map.get(@segment_short, path)

  @doc "Segment call `type` (`track`, `identify`, `page`, `screen`, `group`, `alias`, `batch`) with an sk as write key."
  @spec segment(String.t(), term()) :: {:ok, String.t() | nil, [map()]} | :error
  def segment("batch", %{"batch" => batch} = body) when is_list(batch) do
    # a malformed entry stays in place (rejected `invalid_event`), so `rejected[].index` is the client's index
    {:ok, write_key(body),
     Enum.map(batch, fn
       %{"type" => t} = m when t in @segment_types -> segment_event(t, m)
       _ -> :invalid
     end)}
  end

  def segment(type, %{} = m) when type in @segment_types,
    do: {:ok, write_key(m), [segment_event(type, m)]}

  def segment(_, _), do: :error

  defp segment_event(type, m) do
    props = if is_map(g(m, "properties")), do: g(m, "properties"), else: %{}
    traits = if is_map(g(m, "traits")), do: g(m, "traits"), else: %{}

    base = %{
      "app_user_id" => id(g(m, "userId")),
      "anonymous_id" => id(g(m, "anonymousId")),
      "ts" => g(m, "timestamp"),
      "uuid" => stable_uuid(g(m, "messageId")),
      "context" => if(is_map(g(m, "context")), do: segment_context(g(m, "context"))),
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

  defp write_key(body), do: if(is_binary(g(body, "writeKey")), do: g(body, "writeKey"))

  defp segment_context(c) do
    page = if is_map(g(c, "page")), do: g(c, "page"), else: %{}
    lib = if is_map(g(c, "library")), do: g(c, "library"), else: %{}

    mapped = %{
      "$current_url" => g(page, "url"),
      "$pathname" => g(page, "path"),
      "$referrer" => g(page, "referrer"),
      "$title" => g(page, "title"),
      "$lib" => g(lib, "name"),
      "$lib_version" => g(lib, "version")
    }

    Map.merge(c, reject_nil(mapped))
  end

  defp reject_nil(map), do: for({k, v} <- map, v != nil, into: %{}, do: {k, v})
end
