# Form platforms

A Ket survey can take its questions and responses from a form you already run on Typeform, Google Forms, Tally,
Jotform, SurveyMonkey, Formbricks, LimeSurvey or Fillout, or from any tool that can POST JSON (Microsoft Forms
through Power Automate, Zapier, Make). Responses land in the feedback inbox as survey responses: results, NPS and
CSAT, AI triage, `feedback.surveyResponse` hooks and the `$survey_response` event work as for Ket's own widget.

## Linking a form

1. Add an integration of the platform's kind (settings → integrations, capability `survey_source`).
2. On the survey's **Source** tab pick the integration and the form. Ket reads the form and proposes a mapping:
   NPS questions → `nps`; scales and ratings → `rating` (pick `csat` for a 5-point or `ces` for a 7-point scale);
   choices → `single_choice` / `multi_choice`; text, email, number, date → `open_text`; matrix, ranking, file
   uploads and payments → `skip` (their answers are kept raw on the response, not counted).
3. Save. Ket registers the platform's webhook where it can and imports past responses in every environment where
   the survey is active or paused. Past responses fire no hooks.

Ops: `forms.list`, `forms.preview_mapping`, `surveys.link_form`, `surveys.update_mapping`, `surveys.unlink_form`,
`surveys.import_now`, `surveys.import_runs`, `surveys.link`.

Each response is stored once: a webhook, a poll and a re-import of the same response collapse on one row, and an
edited response updates it. Polls run every 5 minutes (SurveyMonkey hourly, Jotform every 15 minutes) as a safety
net next to webhooks. When the platform's form changes, new questions show as pending on the Source tab and
changed ones stop importing until you confirm the mapping.

## Linking responses to users

Put a hidden field named `ket_respondent` on the form (Typeform, Tally, Jotform, Formbricks, SurveyMonkey custom
variable, Fillout URL parameter) and send each user their own link:

- `surveys.link {survey_id, app_user_id}` (or `anonymous_id`) returns the form URL with a respondent token;
- scripts: `await ket.utils.surveys.link("nps-q4", { userId })`;
- messages and journeys: `{{ survey_link.nps-q4 }}`;
- the SDK: an active linked survey comes back from evaluate with `kind: "external"` and the user's `url`.

The token is the user id encrypted for that environment and survey: it cannot be edited into another user and
does not show the id. A response with a valid token is linked to the user (identity verified); one without is
imported unlinked. To trust a raw id instead, set the respondent kind to `app_user_id` or `distinct_id` with
`signed: false`.

Google Forms has no hidden fields: add a short-answer question titled "Respondent ID", open "Get pre-filled link",
type `ket-respondent` in it and paste the link on the Source tab. Ket learns the `entry.<n>` parameter from it.

## Platforms

| Kind | Credentials | Push | Notes |
|---|---|---|---|
| `typeform` | Personal or OAuth access token; region `eu` for EU accounts | Webhook registered by Ket, signed (`Typeform-Signature`) | The respondent field goes in the URL hash |
| `google_forms` | OAuth client + refresh token, or a service account key (scopes forms.body.readonly, forms.responses.readonly, drive.metadata.readonly) | Forms watches on a Pub/Sub topic (`pubsub_topic`); point a push subscription at the integration's URL | Watches expire after 7 days and are renewed; set `push_service_account` to check the push OIDC token |
| `tally` | API key | Webhook registered by Ket, signed (`Tally-Signature`) | |
| `jotform` | API key; region `eu` or `hipaa` | Webhook registered by Ket; unsigned, so the URL carries a key and Ket re-fetches the submission | Daily API limits: polled every 15 minutes |
| `surveymonkey` | App access token; app client ID and secret for signed webhooks | Webhook registered by Ket, signed (`Sm-Signature`) | Polled hourly (per-app daily limits) |
| `formbricks` | API key; `api_url` for a self-hosted instance | Webhook registered by Ket, Standard Webhooks signature | |
| `limesurvey` | `api_url`, username, password (RemoteControl JSON-RPC enabled) | None: polled every 5 minutes from the last response id | Short-text questions coded `ket…` / `respondent…` are the respondent field |
| `fillout` | API key; region `eu` | Webhook registered by Ket; unsigned, re-fetched by id | |
| `form_webhook` | None | Any POST to the integration's URL (`url_secret` key, `bearer` or `standard_webhooks`) | Declare the questions and the JSON paths in the settings |

Webhooks need `KET_PUBLIC_URL`; without it the Source tab shows the URL to register by hand.

## Microsoft Forms through Power Automate

Microsoft Forms has no API for responses. A Power Automate flow forwards each response to a `form_webhook`
integration:

1. Add a **Form webhook** integration. Settings:
   - `form_id` `msforms-nps`, `title`, `url` (the form's share link);
   - `questions`: one entry per question, `ref` the name you use in the flow (`r1`, `r2`, ...), `type` the Ket
     type, `title`;
   - `id_path` `responseId`, `submitted_at_path` `submitDate`, `answers_path` `answers`,
     `respondent_path` `respondent`.
2. In Microsoft Forms add a question "Respondent ID" and get a pre-filled link (or append a URL parameter) carrying
   the `surveys.link` token.
3. In Power Automate: trigger **When a new response is submitted**, action **Get response details**, then
   **HTTP** POST to the integration's URL (copy it from the integration page; it ends with `?key=…`) with body:

   ```json
   {
     "responseId": "@{outputs('Get_response_details')?['body/responder']}-@{triggerOutputs()?['body/resourceData/responseId']}",
     "submitDate": "@{outputs('Get_response_details')?['body/submitDate']}",
     "answers": [
       { "question": "r1", "answer": "@{outputs('Get_response_details')?['body/r1a2b3c']}" },
       { "question": "r2", "answer": "@{outputs('Get_response_details')?['body/r4d5e6f']}" }
     ],
     "respondent": "@{outputs('Get_response_details')?['body/r7g8h9i']}"
   }
   ```

   The `body/r…` keys are the question ids Power Automate shows in the dynamic content panel.
4. Link a survey to the integration's form on the Source tab. Each submission now arrives as one response.
