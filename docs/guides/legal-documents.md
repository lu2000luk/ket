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

Org owners and admins can do everything here; project admins read and write but cannot delete or change the company
facts. Other roles have no access. Names, emails and phone numbers of your customers' people read as `•••` without
`pii:read`.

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

Sub-processor lists name every host outside the install that receives personal data: AI and search providers, webhook
endpoints, export destinations, and also a hosted database, ClickHouse or object storage. An AI provider is named after
the company behind its address, otherwise by the name you gave it, so give an OpenAI-compatible provider the name of its
company. Hosts such as `localhost` or `postgres` are the install itself and are left out. Check the list before you send
it.

With `expires_at` and `renewal_days`, the webhook `legal_document.expiring` is sent that many days before the end.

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
| `generated.*` | `subprocessors`, `infrastructure`, `toms`, `processing`, `retention`, `purposes`, `consent`, `cookies`, `env` (see `legal_facts.get`) |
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

Contacts, signatories, document texts and PDFs are encrypted at rest when a keyring or KMS is configured
(`KET_ENCRYPTION_KEYS`, `KET_KMS_URI`). `vault.rewrap` moves them to a new key too. Deleting a counterparty erases its
people; archived documents keep their text. The `vars` and the title of a document are stored and shown as they are,
also without `pii:read`: put people into the counterparty, not into variables.

PDFs use the Inter font, which covers Latin, Greek and Cyrillic. For other scripts, put TrueType fonts into a
directory and set `KET_RENDER_FONTS_DIR` on every node that runs scripts. `KET_LEGAL_TEMPLATE_MAX_KB` and
`KET_LEGAL_PDF_MAX_MB` set the size limits of a template and of an uploaded PDF.
