# Data request forms

A data request form lets the people who use your app ask for their data, its correction or deletion, or an opt-out,
without an account in Ket. Ket checks who asks, files a [data subject request](../admin/compliance/dsr-api.md) with the
deadline of their jurisdiction, runs it, and writes to the requester when it is done.

The defaults on this page are defaults, not legal advice. Which requests you must take, from whom and by when depends
on where you and your users are: check them with your counsel.

## Setting one up

In the dashboard, open **Compliance > Data requests > Forms** and create a form. The builder shows the page next to its
settings while you change them, and says what is missing before you can publish. **Get code** has the snippets for your
site.

With the API:

1. Make sure Ket can send email in the environment: a default email connection (`channel_connections`), else
   `KET_SMTP_URL`. Set `KET_PUBLIC_URL`, since the emails link to it.
2. Create a draft. Only a name and a slug are needed:

   ```sh
   curl -X POST "$KET/api/v1/environments/$ENV/dsr_forms" \
     -H "Authorization: Bearer $KEY" -H "content-type: application/json" \
     -d '{"name": "Privacy requests", "slug": "privacy"}'
   ```

3. Read `problems` and `missing` in the answer, change what you need with `dsr_forms.update`, and look at the result
   with `dsr_forms.preview`: the page as HTML in each language, and every email with sample values. Its `draft` input
   tries changes without saving them.
4. `dsr_forms.publish`. The public gets the published copy; later edits stay in the draft until you publish again.

Publishing is refused while something would break for the requester: no request type, nothing that identifies a person,
no way to send the confirmation, or a captcha or notification integration that does not exist.

`dsr_forms.close` stops new requests and shows the `closed_md` text instead. Say there how to reach you: closing the form
does not end anybody's right to ask.

## Putting it on your site

Every form has a page at `https://<ket>/p/v1/dsr/<org>/<project>/<form>`. It works without JavaScript, so link to it from
your privacy policy in any case. `?type=erase` preselects a request type and `?lang=de` a language.

`dsr_forms.embed_code` returns ready code for the rest:

```html
<!-- the form where the tag is -->
<script src="https://ket.example.com/p/v1/dsr/widget.js"
  data-form="https://ket.example.com/p/v1/dsr/acme/shop/privacy" async></script>

<!-- a dialog, opened by your own link; without JavaScript the link is the page -->
<a id="privacy-request" href="https://ket.example.com/p/v1/dsr/acme/shop/privacy">Privacy request</a>
<script src="https://ket.example.com/p/v1/dsr/widget.js"
  data-form="https://ket.example.com/p/v1/dsr/acme/shop/privacy" data-trigger="#privacy-request" async></script>
```

```tsx
import { DataRequestForm } from '@ket/ui/dsr/react'

<DataRequestForm
  url="https://ket.example.com/p/v1/dsr/acme/shop/privacy"
  userToken={() => fetch('/api/ket-token').then((r) => r.text())}
  type="access"
/>
```

`createDataRequestForm` from `@ket/ui/dsr` is the same without React. For a site that allows no script, put the page in
an `<iframe>`.

- Everything but a link needs your site in `protection.allowed_origins`, then a publish. The browser blocks the form
  elsewhere.
- With a Content Security Policy, allow your Ket address in `script-src` and `connect-src`, or in `frame-src` for the
  frame.
- The pinned snippet has the integrity hash of the script. Replace it after every update of Ket: the browser refuses a
  changed file.
- Pass a [user token](../recipes/identity-verification/README.md) only when the form accepts one (`verification.user_token`).

## Look

The form takes three colors and derives the rest, with readable contrast in light and dark:

```json
{"theme": {"scheme": "auto", "accent": "#047857", "background": "#ffffff", "contrast": 30, "radius": 8}}
```

`theme.logo_data` takes a logo as base64 PNG, WebP or SVG, at most 256 KB. Ket stores it and sets `theme.logo`.

## Request types

| Type | What runs | Filed without a member |
|---|---|---|
| `access` | an export of everything stored about the person, as a download | yes |
| `erase` | deletes them from every store | no |
| `rectify` | sets the profile properties its fields map to (`maps_to`); any other answer is manual work | no |
| `object`, `restrict` | drops their new data until the request is withdrawn | yes |
| `opt_out_sale` | records marketing consent as denied and applies it: no marketing messages, no CRM or audience sync, no click ids on their events | yes |
| `limit_sensitive` | erases the properties you tagged `special` or `sensitive` from their events and profile, and drops them from now on | yes |
| `appeal`, `manual` | a tracked request your team works; off by default | yes |

`auto_create` on a type changes the last column. `routing.auto_create: false` sends everything to a member.

`limit_sensitive` clears the property columns of events, crashes, feedback, AI requests and revenue events, and the
profile. Free text, crash payloads and AI prompts are not searched for such values.

## Deadlines

| Jurisdiction | Default |
|---|---|
| `gdpr`, `uk_gdpr`, `ch_fadp`, `pipeda`, `other` | 30 days |
| `ccpa`, `us_state` | 45 days |
| `lgpd` | 15 days |
| `opt_out_sale` and `limit_sensitive`, everywhere | 15 business days |
| `appeal`, everywhere | 45 days |

They count from the submission, not from the moment it was confirmed or accepted. Business days skip Saturday and Sunday
but no holidays. Change one with `jurisdictions.deadlines`, for example
`{"appeal": {"us_state": {"days": 60}}}`.

By default the form preselects the jurisdiction of the visitor's location, and they can change it
(`selector: "geo"`). `ask` preselects nothing; `fixed` uses one for everybody.

The webhook and [alert event](../admin/alerts.md) `dsr.overdue` fires 7 days before a deadline and at it, also for a
submission nobody has decided on.

## Who is asking

- **Email** (`verification.email`: `link`, the default, or `code`). A link works for 24 hours, a code for 15 minutes and
  5 attempts. Unconfirmed submissions expire after 7 days.
- **User token** (`verification.user_token`: `optional` or `required`). Your app passes the same signed token it gives
  the SDK. It proves the user id, and the messages go to the address on their profile. If they type an address, that
  address must still be confirmed.
- **Your backend** (`dsr_submissions.create` with `verified: "app"`): for people you signed in yourself.
- **A member** (`verification.manual: true`, or any uploaded document): nothing runs before somebody accepts it.

`opt_out_sale` asks for no confirmation. The California rules do not let you require a verifiable request for it. Set
`email` on the type if you want one anyway.

A submission becomes a request by itself when what the person proved names exactly one of your users. It waits for a
member when nobody was found, when the address and the user id belong to different people, or when only an unproven id
matches. The same goes for an address or user id that belongs to nobody next to one that does belong to a user, unless
your backend vouched for the person.

The public answer is always the same, whether the person exists or not. That also holds for people over their limit and
for submissions held as spam.

## Working the inbox

**Compliance > Data requests > Inbox** lists what waits for a decision, with the days left. Open one to accept it, reject
it or ask for more; the next one follows. `J` and `K` move through the list. With the API:

- `dsr_submissions.list` with `undecided: true` shows what waits: `needs_review` (with `reason`) and `verified`.
- `dsr_submissions.get` shows what they typed, for members with `pii:read`, and in `fields` what the form calls each
  answer and choice. Every read is in the audit log.
- `accept` files the request. Pass `subject` when the submission names nobody or different people.
- `reject` tells the requester why. `mark_spam` tells nobody.
- `request_info` emails a question. They answer on their status page, and the submission comes back as `needs_review`.
- `dsr.update_status` moves a `manual` or `appeal` request, with a `note` for the requester.

To hear about them, name a notification integration in `routing.notify`:
`[{"integration": "privacy-slack", "on": ["needs_review", "verified"]}]`. The message never names the requester. The
webhooks are `dsr_submission.received`, `dsr_submission.verified` and `dsr_submission.needs_review`.

## What the requester gets

`verify`, `received`, `needs_info`, `accepted`, `rejected`, `completed`, and for an export `export_ready` and
`export_code`: the link and the code to open it travel in two emails. An export can be downloaded 5 times until it is
deleted after 7 days.

Every text and email has an English default. Replace any of them per language in `content`, and list the languages in
`locales` (the first is the default):

```json
{
  "locales": ["en", "de"],
  "content": {
    "de": {
      "strings": {"title": "Datenschutzanfrage", "submit": "Absenden"},
      "emails": {"received": {"subject": "Ihre Anfrage", "body": "Wir antworten bis {{ deadline }}.\n{{ status_url }}"}}
    }
  }
}
```

Emails are Liquid templates with `app`, `request`, `type`, `deadline`, `status_url`, `verify_url`, `code`, `valid`,
`message`, `reason`, `note`, `no_data` and `download_url`, where they apply.

## Abuse limits

| `protection` | Default |
|---|---|
| `rate.ip_per_hour`, `rate.ip_per_day` | 5, 20 |
| `rate.subject_open`, `rate.subject_per_30_days` | 3, 10 per person, counting only submissions they confirmed (over it: held as spam) |
| `rate.form_per_hour` | 500 (over it: `dsr.form_flood` fires) |
| `rate.emails_per_submission`, `rate.emails_per_address_day` | 3, 10 |
| `min_fill_s`, `form_ttl_s` | 3 (faster is held as spam), 24 hours (a form left open longer must be loaded again) |
| `max_answer_bytes`, `max_file_bytes`, `max_files` | 64 KiB, 10 MiB, 3 |
| `max_downloads`, `download_link_ttl_s` | 5, 15 minutes (the link to the zip, given for the emailed link and code) |
| `captcha` | off; with a `cap` integration `suspicious` (automated clients, addresses near their limit) or `always` |

An IPv6 client counts as one address per /64 network. A closed form takes no new submissions, but people who submitted
before can still confirm.

If the captcha server does not answer, the submission is refused, not let through.

Documents may be PDF, PNG, JPEG or WebP, recognised by their content. They are stored encrypted and deleted when the
request ends or is rejected.

## Your own form

The published form is JSON at `<url>.json`, and a browser on one of `protection.allowed_origins` can use it directly:

```js
const base = 'https://ket.example.com/p/v1/dsr/acme/shop/privacy'
const res = await fetch(`${base}.json?lang=en`)
const form = await res.json()
const formToken = res.headers.get('ket-form-token')

const answer = await fetch(`${base}/submit`, {
  method: 'POST',
  headers: { 'content-type': 'application/json' },
  body: JSON.stringify({
    type: 'access',
    jurisdiction: res.headers.get('ket-form-jurisdiction'),
    identity: { email: 'ann@example.com' },
    form_token: formToken,
  }),
})
// 202 {"status": "check_email", "verify": "link", "submission": "dss_…", "status_url": null, "message": "…"}
```

- A wrong field answers 400 with `details.fields`, such as `{"email": "invalid_email"}`; the matching text is the string
  `error.invalid_email`.
- `details.reason: "form_token"` means the form was open for over a day or was published again: load `<url>.json` again
  and send with `details.form_token`, which keeps the time the person already spent.
- With `verify: "code"`, send `{submission, code}` to `<url>/verify`. `<url>/resend` sends another one.
- Add a hidden field named `website` and leave it empty: whatever fills it is held as spam.
- Send documents as `multipart/form-data`, in `files[<field key>]`. Any other name answers 400.

The emailed links open pages at `/p/v1/dsr/verify/…`, `/status/…` and `/download/…` on your Ket address, in the form's
look and language. A link confirms nothing by itself: the page has a button for it, because mail scanners open links. The endpoints behind them
are in the API reference: `POST /p/v1/dsr/verify/{token}`, `GET /p/v1/dsr/status/{token}.json`,
`POST /p/v1/dsr/status/{token}/reply` and `POST /p/v1/dsr/download/{token}`.

## What Ket keeps

What a requester types is encrypted, and their IP address is stored only as a keyed hash. Spam goes after 7 days
(`dsr_submissions_spam`), expired and rejected submissions after 90 (`dsr_submissions`). Accepted ones lose identity and
answers with the request record (`dsr_records`, 3 years), and the type, jurisdiction, dates and outcome stay as your
log. Change the periods with `retention_policies.update`. An erasure also clears the person's earlier submissions.

Looking a person up needs ClickHouse as the analytics database. On another one, every submission waits for a member, and
only `appeal` and `manual` requests can be filed.
