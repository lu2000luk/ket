# Legal documents

Ket writes the agreements, records and policies a company that handles personal data needs, and fills them with what
your install knows: the third parties your data reaches, retention periods, consent settings and security measures.
Every version is stored with its PDF and the facts it was made from.

**The templates are not legal advice.** Have your counsel review a text before you use it.

| Built-in template | Document |
|---|---|
| `ket-dpa` | data processing agreement (GDPR Art 28) with annexes, the EU Standard Contractual Clauses, the UK Addendum and the Swiss adaptations |
| `ket-baa` | HIPAA business associate agreement (45 CFR 164.504(e)) |
| `ket-subprocessors` | public list of sub-processors |
| `ket-ropa` | record of processing activities (GDPR Art 30) |
| `ket-privacy-policy`, `ket-cookie-policy`, `ket-terms` | public policies |

Org owners and admins can do everything here; project admins read and write but cannot publish, notify, delete or
change the company facts. Other roles have no access. Names, emails and phone numbers of your customers' people read as `•••` without
`pii:read`.

Customers can ask for a DPA or BAA themselves on a [legal request page](legal-request-page.md).

## In the dashboard

Everything below is under **Privacy & compliance > Legal**:

| Tab | What you do there |
|---|---|
| Documents | issue a document from a template or an uploaded PDF, compare versions, see when a fact of your install changed since one was rendered, send it for signature |
| Templates | write the text in Markdown with completion for variables and signature fields; mistakes are marked in the text, the filled document or its PDF is beside it for any counterparty and language |
| Signatures | every envelope with its signers and [trail](e-signature.md#the-evidence) |
| Counterparties | your customers' companies, who signs and who gets notices |
| Sub-processors, Processing record | what Ket found in your install, your corrections and additions, **Publish and notify** |
| Policies | the public documents: publish, address, ask for consent again |
| Request pages, Requests | the [page where customers ask](legal-request-page.md) and what waits for you |
| Settings | your company, who may sign, the seal, cookies, legal bases, look and texts of the public pages |

A built-in template cannot be edited: **Duplicate to edit** makes your own copy. **Write with AI** in the editor's "…"
menu lets the [legal helper](#ask-the-legal-helper) draft or change the text; you see the difference before you use it.

## Issue a DPA for a customer

The examples use the REST API with a personal access token; every call is also an MCP tool and a CLI command.

1. Enter your company once. Templates print these facts as `owner.*`:

   ```sh
   curl -X PATCH "$KET_URL/api/v1/projects/$PROJECT/legal/settings" \
     -H "Authorization: Bearer $KET_TOKEN" -H "Content-Type: application/json" \
     -d '{"company": {"legal_name": "Acme Ltd", "address": "1 Main Street, Dublin 1, Ireland",
          "privacy_email": "privacy@acme.example", "governing_law": "the law of Ireland",
          "jurisdiction": "the courts of Dublin", "signatory_name": "Ada Owner"}, "paper": "a4"}'
   ```

2. Create the document with a new counterparty. `render` lays out the PDF at once:

   ```sh
   curl -X POST "$KET_URL/api/v1/projects/$PROJECT/legal/documents" \
     -H "Authorization: Bearer $KET_TOKEN" -H "Content-Type: application/json" \
     -d '{"template": "ket-dpa", "effective_at": "2027-01-01", "render": true,
          "party": {"legal_name": "Example GmbH", "address": "Beispielstr. 1, 10115 Berlin", "country": "DE",
                    "signatory": {"name": "Max Muster", "title": "CEO", "email": "max@example.com"}},
          "vars": {"breach_hours": 24, "scc_member_state": "Ireland"}}'
   ```

   It gets a number such as `DPA-2027-0001`, which works in place of its id. When the text prints a fact nobody filled,
   the call fails, names it (`owner.address`, `party.legal_name`…) and stores nothing.

3. Download it. The link works for five minutes:

   ```sh
   curl "$KET_URL/api/v1/projects/$PROJECT/legal/documents/DPA-2027-0001/download" \
     -H "Authorization: Bearer $KET_TOKEN"
   ```

To issue another document for the same customer, pass `party_id` instead of `party`. A PDF drafted elsewhere becomes a
document with `legal_documents.create_from_pdf`.

To have it signed, see [E-signature](e-signature.md).

## Change a document

`legal_documents.update` changes variables, dates, the party or the locale; the document is a draft again until
`legal_documents.render` makes the next version. Versions never change: `legal_documents.versions` lists them with their
SHA-256, `legal_documents.diff` compares two.

A document keeps the template version it was issued from. Pass `update_template: true` to move a draft to the
latest one. `legal_facts.diff` shows what changed in your install since a document was rendered, for example a new AI
provider that is missing from a signed DPA.

With `expires_at` and `renewal_days`, the webhook `legal_document.expiring` is sent that many days before the end.

## Publish a policy

`legal_documents.publish` puts a rendered policy or record at a public address:

```sh
curl -X POST "$KET_URL/api/v1/projects/$PROJECT/legal/documents/PRIV-2026-0001/publish" \
  -H "Authorization: Bearer $KET_TOKEN" -H "Content-Type: application/json" \
  -d '{"note": "New section about AI features", "reprompt": true}'
```

The page is `https://<your Ket>/p/v1/legal/<org>/<project>/privacy`. It works without JavaScript and shows the published
version with its changelog. The same address serves other forms:

| Address | Content |
|---|---|
| `…/privacy.md`, `.json`, `.pdf` | the text, the data with HTML, and the PDF; `.json` can be read from any website |
| `…/privacy/v/2`, `/v/2.pdf` | any version that was ever published |
| `…/privacy?lang=de` | another language: a second document with the same slug and the locale `de` |

- Slugs default to `privacy`, `cookies`, `terms`, `subprocessors` and `ropa`. Pass `slug` for another one.
- A change stays private until you render and publish it. `legal_documents.unpublish` takes the address down.
- `reprompt: true` on a privacy or cookie policy asks every visitor for [consent](../admin/consent.md) again: it sets the cookie
  banner's `policyVersion`. Leave it out when only the wording changed. The banner's policy link is set for you.
- `legal_documents.public_url` returns every address and an `<iframe>` snippet. `page.allowed_origins` of
  `legal_settings.update` limits which sites may frame the page.
- `page.theme` (colors, corner radius, font, logo) and `page.texts` (every sentence of the pages and mails, per language)
  change how it looks and reads. Without your own texts, pages and mails around a document are in its language for
  English, German, French and Spanish, and in English for any other.
- Each client address can read `KET_LEGAL_PAGES_PER_SECOND` pages a second (default 20, ten times that at once), then
  gets status 429. Raise it when one server of yours fetches the `.json` for many visitors, or cache the answer there.

Every day Ket compares published documents with the install. When facts a document prints have changed, org owners and
admins get an email, the webhook `legal_document.facts_changed` is sent, and `legal_documents.get` lists the
`facts_changes`. Nothing is published by itself.

## Sub-processors

`subprocessors.list` shows the third parties your install sends personal data to: AI and search providers, integrations
(alert channels, observability vendors, connected Ket installs, backups, form platforms), message channels, CRMs, export
destinations, webhook endpoints, the mail server, and a hosted database, ClickHouse or object storage. Ket knows the
company, the country, the transfer mechanism and the DPA of common vendors as of its release: check them against your
contracts.

- Hosts such as `localhost` or `postgres` are the install itself and are left out.
- An AI provider is named after the company behind its address, otherwise by the name you gave it.
- `missing` names what a complete entry still needs: `location` or `mechanism`.
- `subprocessors.update_entry` corrects an entry, hides it (a test install), or adds a company Ket cannot see, such as
  your hosting provider:

  ```sh
  curl -X PATCH "$KET_URL/api/v1/projects/$PROJECT/legal/subprocessors" \
    -H "Authorization: Bearer $KET_TOKEN" -H "Content-Type: application/json" \
    -d '{"name": "Example Hosting GmbH", "category": "hosting", "purpose": "servers",
         "data": "all data of the service", "location": "Falkenstein", "country": "DE"}'
  ```

### Tell customers about a change

Most DPAs promise customers notice before a new sub-processor starts (GDPR Art 28(2)).

1. Publish the `ket-subprocessors` document once. Visitors of the page can subscribe with their email address and a
   confirmation link. An address gets at most 3 confirmation emails, 10 minutes apart, and is deleted after 7 days
   without an answer: `page.confirmations_per_address`, `confirmation_resend_minutes`, `confirmation_days` and
   `confirmations_per_hour` (100 for the project) of `legal_settings.update` change that.
2. After you add an integration, the daily check renders the next version and emails the owners and admins.
3. See who would be told with `dry_run`, then send:

   ```sh
   curl -X POST "$KET_URL/api/v1/projects/$PROJECT/legal/subprocessors/notice" \
     -H "Authorization: Bearer $KET_TOKEN" -H "Content-Type: application/json" \
     -d '{"note": "We add an AI provider for support answers.", "dry_run": true}'
   ```

The changes are those since the last notice, so a version you published without one is included. This publishes the
version and emails the changes, the effective date and an objection link to every confirmed
subscriber and to the contacts of every counterparty with a DPA. The date is `notice_days` of the legal settings away
(default 30): keep it equal to your DPA. Switch a counterparty off with `legal_parties.update` and `notices: false`.

Every contact gets a link of their own. Objections arrive in `legal_requests.list` and as the webhook `legal_request.received`, until the change takes effect.
`legal_requests.approve` or `legal_requests.reject` records the decision, and `answer` is emailed to the customer.
Accepting an objection changes nothing in your install: turn the integration off yourself.

Emails go through the environment's default email connection, else `KET_SMTP_URL`. Links need `KET_PUBLIC_URL`.

## Record of processing

`ropa.get` builds the record under GDPR Art 30 from what an environment uses: analytics (naming the properties your event
catalog marks as personal), crashes, feedback, AI features, messages, privacy requests, agreements and team accounts,
each with purpose, legal basis, recipients, transfers and retention. Ket does not know your payroll or accounting: add
such activities, or correct a generated one, with `ropa.update_manual`.

`ropa.export` returns an Excel workbook or a CSV file. The document `ket-ropa` is the dated PDF.

Pick the legal basis per purpose in the legal settings. Without one, documents say "consent where it is required,
otherwise legitimate interests":

```json
{ "legal_bases": { "analytics": "consent", "crashes": "legitimate_interests" } }
```

## Cookie policy

`ket-cookie-policy` prints the purposes of your consent banner, what applies in which region, and what the JavaScript SDK
stores in the browser. Add the cookies of your own site to the settings:

```json
{ "cookies": [{ "name": "session", "purpose": "keeps you signed in", "lifetime": "30 days", "necessary": true }] }
```

- In cookieless mode the SDK stores nothing, and the list has only your own entries.
- Two SDK cookies exist only with an option, so Ket cannot tell whether you use them. Add `ket_consent_*` when you set
  `persistence: "cookie"`, and `ket_aid` when you set `anonymousIdCookie`.
- The same list is exported for your own pages: `import { STORAGE_KEYS } from "@ket/js/storage-keys"`.

## Write your own templates

Copy a built-in template with `legal_templates.duplicate`, or start from an empty one with `legal_templates.create`. A template
is Markdown with [Liquid](https://shopify.github.io/liquid/):

```markdown
# {{ doc.title }}

Between {{ owner.legal_name }} and {{ party.legal_name }}, for {{ vars.months }} months.

{% if party.vat_number %}VAT number: {{ party.vat_number }}{% endif %}

{% signature "party" %}
{% date_signed "party" %}

{% signature "owner", "For Acme" %}
```

| Names | Content |
|---|---|
| `owner.*` | your company facts |
| `party.*` | `legal_name`, `address`, `country`, `registration_number`, `vat_number`, `website`, `signatory_name`, `signatory_title`, `signatory_email`, `contact_name`, `contact_email`, `contacts` |
| `doc.*` | `number`, `title`, `type`, `version`, `locale`, `date`, `effective_at`, `expires_at` |
| `generated.*` | `subprocessors`, `infrastructure`, `transfers`, `activities`, `toms`, `processing`, `retention`, `purposes`, `consent`, `cookies`, `data_request`, `notice`, `env` (see `legal_facts.get`) |
| `vars.*` | variables of the template, declared in `vars_schema` (JSON Schema) |

- An unknown name, a Liquid error or a signature tag with a wrong role is refused when you save.
- Printing an empty value stops the render. Allow it with `{{ x | default: "none" }}` or `{% if x %}`.
- Values are printed as text. Markdown or HTML a customer typed into a name does not change the document.
- `{% signature %}`, `{% initials %}` and `{% date_signed %}` take the role `owner`, `party` or `witness` and an
  optional caption. They become boxes in the PDF.
- `<!-- pagebreak -->` on its own line starts a new page; other comments are left out.
- The body can exist in several locales. A document uses the one you ask for, else the project's default.

`legal_templates.preview` fills a template without saving anything. Saving edits a draft; `legal_templates.publish` makes the next
version, which new documents use.

### Templates in the repository

Put templates in `legal/` of the project's repository:

```markdown
---
name: Mutual NDA
title: Mutual Non-Disclosure Agreement
type: custom
locale: en
---
# {{ doc.title }}
…
```

`legal/nda.md` is the template `nda`, `legal/nda.de.md` its German text (front matter `title`), and `legal/nda.json` its variables:

```json
{
  "vars_schema": {
    "type": "object",
    "properties": { "months": { "type": "integer", "default": 12, "minimum": 1 } }
  }
}
```

A push to an environment branch checks the files. Documents use the text of the commit that is deployed to their
environment, so a deploy is the review. When environments hold different texts, `legal_templates.list` shows the one of
the first production environment.

## Ask the legal helper

`legal_assist.run` drafts, explains, reviews and checks legal texts with your own AI provider. Every answer carries
"Not legal advice": show it, and have a lawyer check what you sign. It never sends, signs, approves or publishes.

| `task` | You pass | You get |
|---|---|---|
| `draft` | `prompt`; `template_id` to change one, or `clause: true` for a single clause | `content` that passes the same checks as `legal_templates.create`, a `diff` against the old text, `change_summary` |
| `explain` | `document_id`, `template_id`, `file` or `text`; optional `reader`, `selection` | `explanation`: each clause in plain words with the quote it is about |
| `review` | the counterparty's `file` or `text`, and your `document_id` or `template_id` | `deviations`: clause, both wordings, `risk` (high, medium, low), a suggested answer |
| `check` | `document_id`, or `file`/`text` with `type` | `findings`: where the text and the installation disagree |
| `fill` | `document_id` or `template_id`; `prompt` with what the customer asked for | `vars` that fit the template, and `ask` for what nobody told |
| `summarize` | nothing, or the sub-processor document | `text` for the `note` of `subprocessors.publish_notice` |

Check a privacy policy that was written by hand:

```bash
curl -X POST https://ket.example.com/api/v1/projects/$PROJECT/legal/assist \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"task": "check", "type": "privacy_policy", "text": "# Privacy Policy\n\nWe use no AI providers."}'
```

```json
{
  "task": "check",
  "status": "ok",
  "disclaimer": "Not legal advice: have a lawyer check it before you rely on it.",
  "risk": "high",
  "findings": [
    {
      "kind": "missing_recipient",
      "severity": "high",
      "source": "facts",
      "message": "The document names no AI provider, but the environment Production uses 2: OpenAI, Mistral AI."
    }
  ]
}
```

Findings with `source: "facts"` are compared without a model: recipients the text does not name or that are gone,
other retention periods (or ones that cannot be read), transfers without a safeguard, places nobody recorded, purposes without a legal basis. They are
returned even when no model answers. Findings with `source: "model"` are statements that contradict the facts.

Review what a customer sent back:

```bash
jq -n --arg data "$(base64 -w0 redline.docx)" \
  '{task: "review", document_id: "DPA-2026-0001", file: {name: "redline.docx", data: $data}}' |
curl -X POST https://ket.example.com/api/v1/projects/$PROJECT/legal/assist \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" -d @-
```

A DOCX is read with its tracked changes and comments (`revisions` counts the changes), so changes nobody tracked stand
out. Footnotes and endnotes are read at their place. Not read are headers and footers, automatic clause numbers, diagrams,
charts and inserted files: `warnings` names what the file has of these. Pictures are not read either, without a
warning: look at them yourself. A scanned PDF has no text: run text recognition first, or paste the text. An old `.doc`
has to be saved as `.docx`.

- **Quotes.** Every quote is looked up in its text. A wrong one is sent back to the model once; `verified: false` marks
  one that is still not there.
- **`save: true`** stores a draft in the template (`key` for a new one, or `template_id`) without publishing it, and the
  change summary becomes the note of its next version. For `fill` it stores the values in the document without rendering
  it. When somebody changed the template or the document while the model worked, nothing is stored and `errors` says so.
  It needs `legal:write`. The dashboard agent shows an approval card first, an MCP client gets
  `confirmation_required`.
- **Warnings.** `warnings` lists what the answer leaves out: parts of a file that were not read, the other locales of a
  template that a draft did not change, values `fill` kept because your `prompt` does not name the variable.
- **Status.** `low_confidence` is usable but needs a closer look, `failed` lists what was wrong in `errors`.
- **Personal data.** Names, titles and emails of the counterparty's people are hidden from the model. `include_personal:
  true` shows them and needs `pii:read`; so does reading a stored PDF that was uploaded. Files you send are not kept, but
  your AI provider receives the text.
- **Models.** `model_mode` is `smart` (default) or `fast`, as set in the agent settings of the environment. The call needs
  `agent:read` there, shows up in AI observability as an agent call and is audited without the texts.
- **Limits.** `KET_LEGAL_ASSIST_MAX_KB` (400 KiB of text per document), `KET_LEGAL_ASSIST_MAX_PAGES` (500 pages of a PDF),
  `KET_LEGAL_ASSIST_DOCX_MAX_MB` (16 MiB, the text parts of a DOCX unpacked), `KET_LEGAL_ASSIST_PER_MINUTE` (10 calls per
  member) and `KET_LEGAL_ASSIST_TIMEOUT_S` (300 seconds per model answer). A document over a limit is refused, never cut.

## From a script

```ts
capabilities({ legal: "write" });

events.event("company_signed_up").trigger.background = async (ctx) => {
  const dpa = await utils.legal.issue("ket-dpa", {
    party: { legalName: String(ctx.event.props.company), address: String(ctx.event.props.address) },
  });
  console.log(`issued ${dpa.number}, sha256 ${dpa.sha256}`);
};
```

`utils.legal.documents({ type: "dpa", party })` lists documents and `utils.legal.status(number)` reads one with its
newest signing request. `utils.legal.send(number, { signers })` sends a document for signature when a member approved its
template for it (see [E-signature](e-signature.md#send-from-a-script)). Scripts cannot sign or delete.

## Storage and fonts

Contacts, signatories, document texts, PDFs, subscriber addresses and objections are encrypted at rest when a keyring or KMS is configured
(`KET_ENCRYPTION_KEYS`, `KET_KMS_URI`). `vault.rewrap` moves them to a new key too. Deleting a counterparty erases its
people; archived documents keep their text. Unsubscribing erases the address, `subprocessor_subscribers.remove` the whole
entry, and an address nobody confirmed is deleted after `page.confirmation_days` (7). The text of a published version is stored readable,
because it is public. The `vars` and the title of a document are stored and shown as they are,
also without `pii:read`: put people into the counterparty, not into variables.

PDFs use the Inter font, which covers Latin, Greek and Cyrillic. For other scripts, put TrueType fonts into a
directory and set `KET_RENDER_FONTS_DIR` on every node that runs scripts. `KET_LEGAL_TEMPLATE_MAX_KB` and
`KET_LEGAL_PDF_MAX_MB` set the size limits of a template and of an uploaded PDF.
