defmodule Ket.Legal.Copy do
  @moduledoc """
  The texts of the public legal pages and notice mails (22 §13), in English here and in German, French and Spanish in
  `priv/legal/pages/<language>.json`; `legal_settings.page.texts` replaces them per locale. `%{name}` prints a value. A
  key ending in `_subject` or `_mail` is mailed.
  """
  @texts [
    versions: "Versions",
    version: "Version %{version}",
    current: "current",
    published: "Published %{date}",
    effective: "This version takes effect on %{date}.",
    past: "This is an earlier version. Read the [current version](%{url}).",
    pdf: "PDF",
    markdown: "Markdown",
    languages: "Languages",
    changes: "Changes",
    change_added: "Added: %{name}",
    change_removed: "Removed: %{name}",
    change_changed: "Changed: %{name}",
    not_found: "Page not found",
    not_found_text: "There is no published document at this address.",
    dead_link: "Link not valid",
    dead_link_text:
      "This link is incomplete or was used up. Open the link from the latest email.",
    rate_limited: "Too many requests",
    rate_limited_text: "Wait a few minutes and try again.",
    unavailable: "Not available",
    unavailable_text:
      "This did not work because the server has a problem. Try again in a few minutes.",
    subscribe: "Get notified about changes",
    subscribe_text: "We email you before a sub-processor is added or replaced.",
    email: "Email address",
    email_invalid: "Enter an email address, for example name@example.com.",
    subscribe_button: "Subscribe",
    subscribed: "Check your email",
    subscribed_text:
      "If the address can receive notices, a message with a confirmation link is on its way.",
    confirm: "Confirm your subscription",
    confirm_text: "We will email %{email} about sub-processor changes of %{company}.",
    confirm_button: "Confirm",
    confirmed: "Subscription confirmed",
    confirmed_text:
      "You will get an email before a sub-processor changes. Every email has a link to unsubscribe.",
    unsubscribe: "Unsubscribe",
    unsubscribe_text: "Stop sending sub-processor notices of %{company} to %{email}?",
    unsubscribe_button: "Unsubscribe",
    unsubscribed: "Unsubscribed",
    unsubscribed_text: "You will get no more sub-processor notices from %{company}.",
    objection: "Object to a sub-processor change",
    objection_text:
      "The change takes effect on %{date}. Tell %{company} which part of it you object to and why.",
    objection_reason: "Your objection",
    objection_reason_missing: "Write what you object to and why.",
    objection_name: "Your name and company",
    objection_button: "Send objection",
    objected: "Objection received",
    objected_text: "%{company} reviews it and answers you.",
    objection_closed: "The time to object is over",
    objection_closed_text: "The change took effect on %{date}. Contact %{company} at %{contact}.",
    confirm_subject: "Confirm your subscription to sub-processor notices of %{company}",
    confirm_mail:
      "Confirm that you want an email before %{company} adds or replaces a sub-processor:\n\n%{confirm_url}\n\n" <>
        "If you did not ask for this, ignore this message: nothing else is sent.",
    notice_subject: "%{company} changes its sub-processors on %{date}",
    notice_mail:
      "%{company} changes the sub-processors that handle personal data on its behalf.\n\n%{changes}\n\n%{note}\n\n" <>
        "The change takes effect on %{date}.\n\nThe full list: %{url}\n\n" <>
        "If you object, tell us before that day: %{objection_url}\n\n%{reason}",
    notice_reason_party:
      "You receive this because %{party} has a data processing agreement with %{company}.",
    notice_reason_subscriber: "You subscribed to these notices. Unsubscribe: %{unsubscribe_url}",
    answer_subject: "Your objection to a sub-processor change of %{company}",
    answer_mail: "%{answer}\n\n%{company}"
  ]
  @keys Enum.map(@texts, &to_string(elem(&1, 0)))
  @default Map.new(@texts, fn {k, v} -> {to_string(k), v} end)
  @files Path.wildcard(Path.expand("../../../priv/legal/pages/*.json", __DIR__))
  for path <- @files, do: @external_resource(path)

  @languages Map.new(
               @files,
               &{Path.basename(&1, ".json"), &1 |> File.read!() |> Jason.decode!()}
             )
  @names Map.new(@default, fn {k, v} ->
           {k,
            ~r/%\{(\w+)\}/
            |> Regex.scan(v, capture: :all_but_first)
            |> List.flatten()
            |> Enum.uniq()}
         end)
  # a mail without its link would be useless, or an unsubscribe that is missing unlawful
  @required %{
    "confirm_mail" => ~w(confirm_url),
    "notice_mail" => ~w(changes date objection_url reason),
    "notice_reason_subscriber" => ~w(unsubscribe_url),
    "answer_mail" => ~w(answer)
  }

  @doc "The keys, in the order of the pages."
  def keys, do: @keys

  @doc "The English texts."
  def default, do: @default

  @doc "The texts per language besides English."
  def languages, do: @languages

  @doc "What is wrong with `text` for `key`, or nil."
  @spec problem(String.t(), term()) :: String.t() | nil
  def problem(key, text) do
    used =
      if is_binary(text),
        do: ~r/%\{(\w+)\}/ |> Regex.scan(text, capture: :all_but_first) |> List.flatten(),
        else: []

    cond do
      not is_binary(text) or String.trim(text) == "" or String.length(text) > 5000 ->
        "must be a text of 1..5000 characters"

      bad = Enum.find(used, &(&1 not in @names[key])) ->
        "uses %{#{bad}}, which it does not have (it has: #{names(@names[key])})"

      gone = Enum.find(@required[key] || [], &(&1 not in used)) ->
        "must contain %{#{gone}}"

      true ->
        nil
    end
  end

  defp names([]), do: "none"
  defp names(l), do: Enum.map_join(l, ", ", &"%{#{&1}}")

  @doc "The text `key` in `locale` (its language, else English; the project's own first) with `values`; `page` is `legal_settings.page`."
  @spec text(map(), String.t() | nil, String.t(), map()) :: String.t()
  def text(page, locale, key, values \\ %{}) do
    texts = page["texts"] || %{}
    language = locale && locale |> String.split("-") |> hd()

    raw =
      get_in(texts, [locale, key]) || get_in(texts, [language, key]) ||
        get_in(@languages, [language, key]) || Map.fetch!(@default, key)

    Regex.replace(~r/%\{(\w+)\}/, raw, fn _, name -> to_string(values[name] || "") end)
  end
end
