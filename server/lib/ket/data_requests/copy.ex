defmodule Ket.DataRequests.Copy do
  @moduledoc """
  The English default of every text of a data request form (14 §14.4, §18.2): `strings/0` (page and widget),
  `emails/0` (Liquid subject and body per message). A form's `content.<locale>` replaces any of them; what a locale
  leaves empty falls back to the form's first locale, then to these.

  Email variables: `app` (the project's name), `request` (the request type's label), `verify_url`, `code`,
  `status_url`, `download_url`, `deadline` (date), `reason`, `message`, `note`, `no_data`, `valid`.
  """

  @strings %{
    "title" => "Privacy request",
    "intro_md" => "Ask what we store about you, or ask us to change how we use it.",
    "legal_md" => "",
    "success_md" => "We received your request.",
    "check_email" => "Check your email to confirm your request.",
    "closed_md" => "This form is closed. Contact us directly to make a privacy request.",
    "submit" => "Send request",
    "request_type" => "What would you like to do?",
    "jurisdiction" => "Where do you live?",
    "field.email" => "Email address",
    "field.app_user_id" => "Account or user id",
    "field.account_id" => "Organization or workspace id",
    "field.phone" => "Phone number",
    "field.details" => "Details",
    "field.correction" => "What is wrong, and what is the correct value?",
    "type.access" => "Get a copy of my data",
    "type.erase" => "Delete my data",
    "type.rectify" => "Correct my data",
    "type.object" => "Object to the use of my data",
    "type.restrict" => "Restrict the use of my data",
    "type.opt_out_sale" => "Do not sell or share my personal information",
    "type.limit_sensitive" => "Limit the use of my sensitive personal information",
    "type.appeal" => "Appeal a decision",
    "type.manual" => "Something else",
    "jurisdiction.gdpr" => "European Economic Area",
    "jurisdiction.uk_gdpr" => "United Kingdom",
    "jurisdiction.ch_fadp" => "Switzerland",
    "jurisdiction.ccpa" => "California",
    "jurisdiction.us_state" => "Another US state",
    "jurisdiction.lgpd" => "Brazil",
    "jurisdiction.pipeda" => "Canada",
    "jurisdiction.other" => "Somewhere else",
    "state.unverified" => "Waiting for you to confirm your email address",
    "state.received" => "Received",
    "state.in_review" => "In review",
    "state.needs_info" => "We need more information from you",
    "state.processing" => "In progress",
    "state.completed" => "Completed",
    "state.rejected" => "Declined",
    "state.expired" => "Expired because it was not confirmed",
    "error.required" => "Fill in this field.",
    "error.too_long" => "This is too long.",
    "error.invalid_email" => "Enter a valid email address.",
    "error.invalid_option" => "Choose one of the options.",
    "error.invalid_date" => "Enter a date as YYYY-MM-DD.",
    "error.file_type" => "Upload a PDF or an image.",
    "error.file_size" => "This file is too large.",
    "error.file_count" => "Too many files.",
    "error.code" => "The code is wrong or has expired.",
    "error.link" => "This link is invalid or has expired.",
    "error.rate_limited" => "Too many requests. Try again later.",
    "error.captcha" => "Confirm that you are not a robot.",
    "error.title" => "Check your answers",
    "error.form_token" =>
      "This page was open for too long. Check your answers and send them again.",
    "error.unavailable" => "This did not work. Try again in a few minutes.",
    "error.files_again" => "Choose your files again.",
    "error.not_found" => "There is no form at this address.",
    "error.not_ready" => "This download is no longer available.",
    "optional" => "optional",
    "choose" => "Choose…",
    "language" => "Language",
    "close" => "Close",
    "sign_in" => "Open this form from your account to use it.",
    "captcha_noscript" => "This form needs JavaScript to check that you are not a robot.",
    "code" => "Confirmation code",
    "confirm" => "Confirm",
    "confirm_title" => "Confirm your request",
    "resend" => "Send it again",
    "resent" => "We sent it again. Look in your spam folder too.",
    "follow" => "Follow your request",
    "status_title" => "Your privacy request",
    "status_type" => "Request",
    "status_state" => "Status",
    "status_submitted" => "Sent",
    "status_deadline" => "Answer by",
    "status_reason" => "Reason",
    "status_question" => "Our question",
    "status_reply" => "Your answer",
    "status_files" => "Files",
    "status_send" => "Send answer",
    "status_replied" => "We received your answer.",
    "status_download" => "Your data is ready. Open the link in our email to download it.",
    "download_title" => "Download your data",
    "download_code" => "The code from our second email",
    "download_continue" => "Continue",
    "download" => "Download",
    "download_valid" => "This link works for 15 minutes."
  }

  @emails %{
    "verify" => %{
      "subject" => "Confirm your privacy request to {{ app }}",
      "body" => """
      Someone, hopefully you, sent this request to {{ app }}: {{ request }}.

      {% if code %}Your confirmation code is {{ code }}. It is valid for {{ valid }}.{% else %}Confirm it here within {{ valid }}:
      {{ verify_url }}{% endif %}

      If this was not you, ignore this email. Nothing happens without your confirmation.
      """
    },
    "received" => %{
      "subject" => "We received your privacy request",
      "body" => """
      We received your request to {{ app }}: {{ request }}.

      We will answer by {{ deadline }}. Follow it here:
      {{ status_url }}
      """
    },
    "accepted" => %{
      "subject" => "We are working on your privacy request",
      "body" => """
      We are working on your request to {{ app }}: {{ request }}. We will finish by {{ deadline }}.

      {{ status_url }}
      """
    },
    "needs_info" => %{
      "subject" => "We need more information for your privacy request",
      "body" => """
      We need more information for your request to {{ app }}: {{ request }}.

      {{ message }}

      Reply here:
      {{ status_url }}
      """
    },
    "rejected" => %{
      "subject" => "Your privacy request was declined",
      "body" => """
      We declined your request to {{ app }}: {{ request }}.
      {% if reason %}
      {{ reason }}
      {% endif %}
      {{ status_url }}
      """
    },
    "completed" => %{
      "subject" => "Your privacy request is complete",
      "body" => """
      Your request to {{ app }} is complete: {{ request }}.

      {% if no_data %}We found no personal data for the details you gave.{% elsif type == "access" %}Your data was prepared.{% elsif type == "erase" %}Your data was deleted.{% elsif type == "rectify" %}Your data was corrected.{% elsif type == "object" or type == "restrict" %}We stopped processing your data.{% elsif type == "opt_out_sale" %}Your opt-out is recorded. We no longer sell or share your personal information.{% elsif type == "limit_sensitive" %}We limited the use of your sensitive personal information.{% endif %}
      {% if note %}
      {{ note }}
      {% endif %}
      """
    },
    "export_ready" => %{
      "subject" => "Your data from {{ app }} is ready",
      "body" => """
      The copy of your data from {{ app }} is ready. Download it by {{ deadline }}:
      {{ download_url }}

      The page asks for a code that we sent you in a separate email.
      """
    },
    "export_code" => %{
      "subject" => "Your data from {{ app }} is ready",
      "body" => """
      Your download code is {{ code }}. Enter it on the download page.
      """
    }
  }

  @doc "The page and widget strings."
  @spec strings() :: %{String.t() => String.t()}
  def strings, do: @strings

  @doc "The email templates: a map of `subject` and `body` per kind."
  @spec emails() :: %{String.t() => map()}
  def emails, do: @emails

  @doc "The email kinds."
  @spec email_kinds() :: [String.t()]
  def email_kinds, do: Map.keys(@emails)
end
