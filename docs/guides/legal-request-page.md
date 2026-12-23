# Legal request page

Customers who need a DPA, a BAA or another agreement of yours ask for it on a public page of your install: they enter
their company, prove their email address, read the filled document and [sign it](e-signature.md). You approve each
request, or let Ket issue the document at once. Nothing on the page needs JavaScript.

**This is not legal advice.** The built-in templates are starting points for your counsel to complete and review. With
automatic approval, people you do not know get agreements that bind you: decide with your counsel which documents are
fit for that.

## Set it up

In the dashboard, **Privacy & compliance > Legal > Request pages** creates a page and opens its builder: the documents,
questions, texts, look and limits on the left, the page as visitors see it on the right, for every step, on desktop and
phone. The number on **Publish** counts what still stops it; each problem has a **Fix** that opens the right tab. **Requests**
beside it lists what waits for you, with **Approve** and **Reject**.

With the API:

1. Fill in your company and say who may sign, see [legal documents](legal-documents.md) and
   [e-signature](e-signature.md). `KET_PUBLIC_URL` and an email connection (or `KET_SMTP_URL`) are needed too.
2. Create the page. Without `documents` it offers the built-in DPA and leaves every request to you:

   ```sh
   curl -X POST "$KET_URL/api/v1/projects/$PROJECT/legal/request_pages" \
     -H "Authorization: Bearer $KET_TOKEN" -H "Content-Type: application/json" \
     -d '{"name": "DPA requests", "slug": "dpa"}'
   ```

3. Look at it. `legal_request_pages.preview` returns the HTML of any step and lists what would stop publishing, for
   example a fact of your company that the document prints and that is empty:

   ```sh
   curl -X POST "$KET_URL/api/v1/projects/$PROJECT/legal/request_pages/dpa/preview" \
     -H "Authorization: Bearer $KET_TOKEN" -H "Content-Type: application/json" -d '{"page": "form"}'
   ```

4. Publish it with `legal_request_pages.publish`. The address is
   `<KET_PUBLIC_URL>/p/v1/legal/<org>/<project>/request/<slug>`; `?document=ket-dpa` skips the choice of a document and
   `?lang=de` sets the language. `legal_request_pages.embed_code` returns a link and a frame to paste.

Later changes stay a draft until you publish again. `legal_request_pages.close` stops new requests; the ones there go on.

Creating, publishing and deciding need `legal:admin` (org owners and admins); `legal:read` lists pages and requests,
with names, addresses and answers masked for members without `pii:read`.

## What happens to a request

| Status | Meaning | Who is next |
|---|---|---|
| `unverified` | sent, the email address is not proven | the customer opens the link or enters the code |
| `verified` | the customer reads the filled document and can change the answers | the customer sends it |
| `needs_review` | waits, `reason` says why | you: `legal_requests.approve` or `.reject` |
| `approved` | the document is being made | nobody |
| `signing` | sent for signature | the customer, then you |
| `signed` | everybody has signed | nobody |
| `rejected`, `expired`, `spam` | over | nobody |

The customer follows it on a status page, whose link is in the emails.

A request waits for you for one of these reasons:

- `approval`: the document has `"approval": "review"`, the default.
- `domain`: the email domain could not be tied to the company, see below.
- `party`: the registration number is one of a counterparty you have, but the email domain is another one. The customer
  is not told that you know the company.
- `failed`: the document could not be issued or sent, or the e-signature service refused it; `error` says what to fix.
  Then approve again.
- `voided`: you withdrew the envelope. Approving sends the same document again.

Approving issues the document and emails it for signature; `answer` becomes the message in that email. Rejecting needs
an `answer`: the customer gets it by email and reads it on the status page. `legal_requests.mark_spam` ends a request
without telling anybody, `legal_requests.resend_verification` mails the link or code again.

The document says what the customer typed. A new counterparty is created with it, or the document is filed under the
one with the same registration number (or name) and email domain. The counterparty you had is never changed by a request.

## Issue at once

```json
{
  "documents": [{ "template": "ket-dpa", "approval": "auto" }],
  "verification": { "require_domain_match": true },
  "signing": { "countersign": "auto" }
}
```

- `approval: auto` issues the document when the customer has checked it, and leads straight to its signature page.
- `countersign: auto` signs for you with the stored signature of a signing authority, after the customer. That member
  must have allowed it: `legal_settings.set_signature` with `auto_countersign`. The signing trail names the member and
  this setting. With `manual` the member is asked by email.
- `provider: default` uses the project's default e-signature service instead of the built-in one. The service then mails
  the link to sign; the status page says so, and has the signed PDF at the end.

## Settings

Send any of these parts to `legal_request_pages.create` or `.update`; a part replaces the whole part.

| Part | What it holds |
|---|---|
| `documents` | templates for customers, each with `label`, `help`, `approval` and `vars` |
| `fields` | `address`, `country`, `registration_number`, `vat_number`, `website`, `signatory_title`: `required`, `optional` or `off` |
| `custom_fields` | more questions (`text`, `textarea`, `select`, `checkbox`); the answers are for you, not for the document |
| `verification` | `email` (`link` or `code`), their lifetimes, `code_attempts`, `expires_days`, the domain match |
| `protection` | Cap, limits, `allowed_origins`, form times, `retention_days` |
| `signing` | `provider`, `countersign`, `member_id`, `expiry_days` |
| `content` | your own texts per language, for the page and its emails |
| `locales` | languages, the first is the default |
| `theme` | colours, font, radius, logo and scheme, as for [data request forms](data-request-form.md) |
| `notify` | notification integrations (by name) told when a request waits |

### Questions from the template

The page asks for every template variable whose `filled_by` is `public`. The type decides the field: a text, a number, a
choice (`enum`), a checkbox or a list with one entry per line; the description is the help text and the default is filled
in. To ask for other variables name them in `vars` of the document; they must be `public` or `party`. Variables of the
`owner` are never asked for nor accepted.

### Who works for the company

With `require_domain_match` the email address must be at the domain of the website the customer enters, or below it.
Addresses of free mail services are refused. Two more sources count, and the page does not reveal either:

- `allowed_domains`: domains you trust anyway.
- `group_type` (and `group_property`, default `domain`): a group (an account in your analytics) whose property
  is the email domain. A new counterparty is linked to that group.

When one of the two is set, an address that fits nothing is not refused on the page: the request waits for you with the
reason `domain`.

### Abuse

| Setting of `protection` | Default |
|---|---|
| `rate.ip_per_hour`, `rate.ip_per_day` | 5 and 20 requests per address |
| `rate.page_per_hour` | 200 requests on the page |
| `rate.address_open` | 3 proven requests of one email address at a time |
| `rate.emails_per_request`, `rate.emails_per_address_day` | 3 and 5 verification emails |
| `min_fill_s` | a form sent within 3 seconds is spam |
| `form_ttl_s` | a loaded form works for 86400 seconds |
| `captcha` | off; name a `cap` integration to turn it on (`suspicious` or `always`) |

A hidden field catches simple bots. What is caught is stored as `spam` with the reason and answered like any other
request, so nobody learns that it was caught. Cap needs JavaScript in the visitor's browser.

The page may be shown in a frame only on the sites in `allowed_origins`.

## Webhooks

- `legal_request.received`: the email address is proven.
- `legal_request.needs_review`: a request waits for you.
- `legal_document.signed`: everybody has signed.

They carry ids, the template and the reason, never names or addresses.

## Privacy

Answers are encrypted at rest when a keyring or KMS is configured. The client address is stored as a keyed hash, for the
limits. Requests that never led to a signature are erased `retention_days` (90) after they ended, with the counterparty
they created and the document, its PDF and its unfinished envelopes. Nothing the customer typed is in the first email, so the page cannot be used to send texts to strangers,
and tokens in addresses name no person.

## Sub-processor changes

Two more public forms belong to the published [sub-processor list](legal-documents.md): `…/subprocessors/subscribe`,
where anybody can ask for notices (confirmed by email), and the objection link in each notice. Objections are in
`legal_requests.list` with `"type": "objection"`.
