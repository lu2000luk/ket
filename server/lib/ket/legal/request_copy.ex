defmodule Ket.Legal.RequestCopy do
  @moduledoc """
  The English texts of a request page, its status page and its mails (22 §16); `content` of a page replaces them per
  locale (`%{locale => %{key => text}}`). `%{name}` prints a value. A key ending in `_subject` or `_mail` is mailed.
  """
  @texts [
    title: "Request an agreement",
    pick: "Which document do you need?",
    pick_button: "Continue",
    other: "Choose another document",
    company: "Your company",
    legal_name: "Registered company name",
    address: "Registered address",
    country: "Country of registration",
    country_choose: "Choose a country",
    registration_number: "Registration number",
    vat_number: "VAT number",
    website: "Company website",
    signatory: "Who signs",
    signatory_name: "Full name",
    signatory_title: "Job title",
    email: "Work email address",
    email_help: "We send you a message to confirm it, and later the document to sign.",
    details: "Details for the document",
    more: "More questions",
    lines_help: "One per line.",
    choose: "Choose",
    optional: "optional",
    captcha_noscript: "Turn on JavaScript to confirm you are not a robot.",
    legal: "",
    submit: "Continue",
    err_summary: "Check your answers",
    err_required: "Fill this in.",
    err_long: "Use at most %{max} characters.",
    err_email: "Enter an email address, for example name@example.com.",
    err_country: "Choose a country from the list.",
    err_website: "Enter the address of the website, for example example.com.",
    err_choice: "Choose one of the options.",
    err_value: "Check this answer: %{problem}.",
    err_form:
      "The page was open for too long or has changed. Check your answers and send them again.",
    err_captcha: "Confirm that you are not a robot, then send the form again.",
    err_domain:
      "The email address must be at %{domain}, the domain of the website you entered. Correct one of the two.",
    err_free_mail:
      "Use your company address: an address at %{domain} does not show which company you work for.",
    err_domain_needed:
      "Enter the website of your company: your email address must be at its domain.",
    sent: "Check your email",
    sent_text:
      "We sent a link to the address you entered. Open it to go on; it works for %{valid}.",
    code_text: "We sent a 6-digit code to the address you entered. It works for %{valid}.",
    code: "Code",
    code_button: "Continue",
    err_code: "This code is wrong or has expired. Check the latest email, or send a new code.",
    resend: "Send again",
    resent:
      "If the address can still receive messages for this request, a new one is on its way. Check the spam folder too.",
    verify: "Confirm your email address",
    verify_text: "%{company} then shows you the document: %{document}.",
    verify_button: "Confirm",
    dead_link: "Link not valid",
    dead_link_text:
      "This link is incomplete or has expired. Open the link in the latest email, or start again.",
    closed: "Requests are closed",
    closed_text: "%{company} takes no new requests here. Contact them directly.",
    not_found: "Page not found",
    not_found_text: "There is no request page at this address.",
    rate_limited: "Too many requests",
    rate_limited_text: "Wait an hour and try again.",
    unavailable: "Not available",
    unavailable_text:
      "This did not work because the server has a problem. Try again in a few minutes.",
    check: "Check the document",
    check_text: "This is what you will sign. Nothing is sent until you go on.",
    edit: "Change your details",
    save: "Save",
    pdf: "Open as PDF",
    confirm_auto: "Continue to signature",
    confirm_review: "Send to %{company}",
    no_preview:
      "The document cannot be shown yet: %{company} completes it when you send the request.",
    state_document: "Document",
    state_reference: "Reference",
    state_company: "Company",
    state_signatory: "Signs",
    state_reason: "Reason",
    needs_review: "Request sent",
    needs_review_text:
      "%{company} checks it. We email %{email} when the document is ready to sign.",
    approved: "Preparing the document",
    approved_text: "This takes a moment. We email %{email} when it is ready to sign.",
    refresh: "Check again",
    signing: "Ready to sign",
    signing_text: "The document is ready for your signature.",
    signing_service_text:
      "The link to sign comes from %{service}, by email to %{email}. Check the spam folder too.",
    signing_button: "Open the document",
    waiting: "Waiting for %{company}",
    waiting_text:
      "You have signed. We email %{email} the signed document when %{company} has signed too.",
    signed: "Signed by everybody",
    signed_text: "The agreement is in force. Keep the signed document.",
    signed_button: "Download the signed PDF",
    rejected: "Request not accepted",
    rejected_text: "%{company} did not accept the request.",
    declined: "You did not sign",
    declined_text:
      "You declined to sign, so there is no agreement. Start again if you change your mind.",
    expired: "Request expired",
    expired_text: "It was not finished in time. Start again to get a new document.",
    again: "Start again",
    request_link_subject: "Confirm your email address for %{document} of %{company}",
    request_link_mail:
      "Open this link to confirm your email address and go on with %{document}:\n\n%{verify_url}\n\n" <>
        "It works for %{valid}. If you did not ask for this, ignore this message.",
    request_code_subject: "%{code} is your code for %{company}",
    request_code_mail:
      "Your code to go on with %{document}:\n\n%{code}\n\n" <>
        "It works for %{valid}. If you did not ask for this, ignore this message.",
    request_received_subject: "%{company} received your request for %{document}",
    request_received_mail:
      "%{company} checks your request for %{document}. You get another email when it is ready to sign.\n\n" <>
        "See how it stands: %{status_url}",
    request_rejected_subject: "Your request for %{document} of %{company}",
    request_rejected_mail:
      "%{company} did not accept your request for %{document}:\n\n%{answer}\n\nThe request: %{status_url}"
  ]
  @keys Enum.map(@texts, &to_string(elem(&1, 0)))
  @default Map.new(@texts, fn {k, v} -> {to_string(k), v} end)
  @names Map.new(@default, fn {k, v} ->
           {k,
            ~r/%\{(\w+)\}/
            |> Regex.scan(v, capture: :all_but_first)
            |> List.flatten()
            |> Enum.uniq()}
         end)
  @required %{
    "request_link_mail" => ~w(verify_url),
    "request_code_mail" => ~w(code),
    "request_rejected_mail" => ~w(answer)
  }

  @doc "The keys, in the order of the pages."
  def keys, do: @keys

  @doc "What is wrong with `text` for `key`, or nil."
  @spec problem(String.t(), term()) :: String.t() | nil
  def problem(key, text) do
    cond do
      key not in @keys -> "is not a text of the page; use one of #{Enum.join(@keys, ", ")}"
      not is_binary(text) -> "must be a text"
      String.length(text) > 5000 -> "must be a text of at most 5000 characters"
      true -> values_problem(key, scan(text), String.trim(text) == "")
    end
  end

  defp values_problem(key, used, empty?) do
    has = @names[key]
    needed = if empty?, do: [], else: @required[key] || []

    case {used -- has, needed -- used} do
      {[], []} ->
        nil

      {[bad | _], _} ->
        "uses %{#{bad}}, which it does not have (it has: #{Enum.map_join(has, ", ", &"%{#{&1}}")})"

      {[], [gone | _]} ->
        "must contain %{#{gone}}"
    end
  end

  defp scan(text),
    do:
      ~r/%\{(\w+)\}/ |> Regex.scan(text, capture: :all_but_first) |> List.flatten() |> Enum.uniq()

  @doc "The keys a `locale` other than English leaves to a fallback."
  @spec missing(map(), String.t()) :: [String.t()]
  def missing(content, locale), do: @keys -- ["legal" | Map.keys(content[locale] || %{})]

  @doc "What each key says in `locale` without a text of its own: that of its language, else English."
  @spec fallbacks(map(), String.t()) :: %{String.t() => String.t()}
  def fallbacks(content, locale) do
    case locale |> String.split("-") |> hd() do
      ^locale -> @default
      lang -> Map.merge(@default, Map.reject(content[lang] || %{}, &(elem(&1, 1) in [nil, ""])))
    end
  end

  @doc "The text `key` in `locale` (its language, else English) with `values`."
  @spec text(map(), String.t(), String.t(), map()) :: String.t()
  def text(content, locale, key, values \\ %{}) do
    own = for l <- [locale, locale |> String.split("-") |> hd()], do: get_in(content, [l, key])
    raw = Enum.find(own, Map.fetch!(@default, key), &(&1 not in [nil, ""]))
    Regex.replace(~r/%\{(\w+)\}/, raw, fn _, name -> to_string(values[name] || "") end)
  end
end
