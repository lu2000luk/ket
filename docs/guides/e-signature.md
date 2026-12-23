# E-signature

Ket sends a [legal document](legal-documents.md) to its signers by email, takes their signatures on a page of your own
install, and returns one PDF with every signature, a certificate of completion and a trail that shows later changes.
No other service is involved.

**This is not legal advice.** A signature made this way is an electronic signature with evidence, in the sense of the US
ESIGN Act and UETA, and a *simple* electronic signature under the EU eIDAS regulation. It is not an advanced or
qualified one. Some documents need more (in many countries wills, land transfers, some employment and consumer credit
contracts) or cannot be signed electronically at all. Ask your counsel which of yours do.

## Before the first document

1. Set `KET_PUBLIC_URL`: signing links start with it.
2. Give the environment something that sends email: a default email connection
   ([channel connections](../reference/api/messaging/README.md)), or `KET_SMTP_URL` for the whole install.
3. Say who may sign for your company. Members sign in the dashboard, not by email:

   ```sh
   curl -X PATCH "$KET_URL/api/v1/projects/$PROJECT/legal/settings" \
     -H "Authorization: Bearer $KET_TOKEN" -H "Content-Type: application/json" \
     -d '{"signing_authorities": ["mem_01h455vb4pex5vsknk084sn02q"]}'
   ```

Preparing, sending and signing need `legal:admin` (org owners and admins).

## Send a document

The document must be `ready`: rendered, with a signature tag for each role that signs, or an uploaded PDF.

```sh
curl -X POST "$KET_URL/api/v1/projects/$PROJECT/legal/envelopes" \
  -H "Authorization: Bearer $KET_TOKEN" -H "Content-Type: application/json" \
  -d '{"document_id": "DPA-2027-0001", "message": "Please sign by Friday.",
       "signers": [
         {"role": "party", "name": "Max Muster", "title": "CEO", "email": "max@example.com"},
         {"role": "owner", "member_id": "mem_01h455vb4pex5vsknk084sn02q"}
       ]}'
```

This makes a draft envelope that nobody hears of. Check it, change it with `legal_envelopes.update`, then send it with
`legal_envelopes.send`. The first signer gets the link; with `"order": "parallel"` everybody does. When the last one has
signed, the signed PDF goes to all of them and to the member who prepared it, the document is `signed` and the webhook
`legal_document.signed` is sent.

| Role | Signs |
|---|---|
| `party` | the boxes of `{% signature "party" %}`; several signers with one role take its boxes in turn |
| `owner` | your side: a member (`member_id`), or somebody by name and email |
| `witness` | the boxes of `{% signature "witness" %}` |
| `cc` | nothing: only gets the signed PDF |

`legal_envelopes.remind` mails the link again, `legal_envelopes.void` withdraws it. A signer can decline with a reason, which
ends the envelope (`legal_document.declined`); change the document and send it again. When time runs out, the document is
`ready` again (`legal_document.signature_expired`).

### Uploaded PDFs

A PDF from `legal_documents.create_from_pdf` has no tags, so the envelope places the boxes. Coordinates are points
(1/72 inch) from the bottom left corner of the page; `signer` is the position of the signer:

```json
{
  "fields": [
    { "signer": 1, "kind": "signature", "page": 3, "x": 60, "y": 120, "w": 200, "h": 40 },
    { "signer": 1, "kind": "date_signed", "page": 3, "x": 280, "y": 120, "w": 90, "h": 20 },
    { "signer": 1, "kind": "text", "page": 1, "x": 60, "y": 600, "w": 160, "h": 18, "label": "Order number" }
  ]
}
```

Kinds are `signature`, `initials`, `date_signed` and `text`. A PDF that is encrypted, damaged or a dynamic XFA form is
refused: print it to a new PDF and upload that.

## How signers are verified

| `verification` | What it proves |
|---|---|
| `link_and_code` (default) | the signer opens the link from the mailbox and enters a 6-digit code mailed to it at that moment, so a forwarded link is not enough |
| `link` | the link alone; for documents where little is at stake |
| member | a dashboard session that entered the password again within the last ten minutes |

Add `access_code` to a signer for a second secret that you tell them another way, such as on the phone. It is asked before
the document shows. Agents cannot set it.

Wrong codes run out (five per code, ten access codes). `legal_envelopes.get` then shows the signer as `locked`, and
`legal_envelopes.remind` lets them try again. After everybody has signed it mails the signed copy again and unlocks whoever
ran out of codes.

The signer reads the document with its SHA-256, agrees to electronic records (the text is yours to replace with
`signing.disclosure`), and types their name in one of three handwritings or draws it. The page needs no JavaScript,
except for drawing. It is in English, German, French or Spanish, after the `locale` of the envelope.

## Members who sign without being asked

A signing authority can store a signature and allow Ket to use it: `legal_settings.set_signature` with
`auto_countersign: true`, in the dashboard with the password entered again. Envelopes where that member has `"auto": true`
are then signed in their name after everybody else. The certificate and the trail say so. When the member withdraws it, they
are asked as usual.

Ket never signs for a member who is disabled, has left the project or is no longer in `signing_authorities`. It then writes
the reason to `error` of the envelope and mails the member who prepared it (or the org's owners and admins). Give the member
access again and Ket signs within the hour, or void the envelope and send the document with another signer.

Agents, MCP clients, API keys and scripts can never sign or store a signature.

## The evidence

- **Trail.** `legal_envelopes.trail` lists every step: sent, opened, code entered, pages viewed, consent, signature, with the
  server's time, browser, country, and with `pii:read` the IP address. Each row holds the hash of the row before it.
- **Check.** `legal_envelopes.verify` recomputes the chain and the hash of the signed file, and names the first row that was
  changed or removed. It compares both with the hashes that the completion wrote to the
  [audit log](../admin/compliance/README.md), which has a chain of its own, so a trail that was rewritten as a whole is found
  too (`reason: "audit"`). The audit log keeps entries for 365 days; after that `audit_log` is `expired`.
- **Certificate of completion.** The last pages of the signed PDF: document, version, hashes, and for each signer the email
  address, the checks, times, IP address and signature.
- **Verification page.** Anybody can drop a PDF on `https://<your install>/p/v1/legal/verify` and learn whether your install
  issued exactly that file, for which document and when. The file stays in the browser. For programs:
  `GET /api/v1/legal/verify/<sha256>`.

### Seal the PDF

With a seal, PDF readers themselves show when a signed file was changed (a PAdES baseline B-B signature):

```sh
curl -X PUT "$KET_URL/api/v1/projects/$PROJECT/legal/settings/seal" \
  -H "Authorization: Bearer $KET_TOKEN" -H "Content-Type: application/json" \
  -d '{"name": "Acme Ltd", "years": 5}'
```

Ket makes a key with a self-signed certificate. Readers then say that the issuer is unknown until somebody trusts the
certificate. To avoid that, send your own certificate as `p12` (base64) with its `password`; RSA and EC keys work. The key is
stored encrypted, so the install needs `KET_ENCRYPTION_KEYS` or a KMS. After the certificate's last day, PDFs are signed
without a seal; set a new one in time.

The seal has no trusted timestamp (PAdES B-T), so its time is your server's.

## Send from a script

A member approves the template once, and scripts can send its documents:

```sh
curl -X PATCH "$KET_URL/api/v1/projects/$PROJECT/legal/templates/ket-dpa" \
  -H "Authorization: Bearer $KET_TOKEN" -H "Content-Type: application/json" -d '{"script_send": true}'
```

```ts
capabilities({ legal: "write" });

events.event("dpa_requested").trigger.background = async (ctx) => {
  const { company, name, email } = ctx.event.props;
  const dpa = await utils.legal.issue("ket-dpa", { party: { legalName: String(company) } });
  await utils.legal.send(dpa.number, {
    signers: [
      { name: String(name), email: String(email) },
      { role: "owner", memberId: "mem_01h455vb4pex5vsknk084sn02q", auto: true },
    ],
  });
};
```

`utils.legal.status(number)` has the state in `envelope`. Over REST the same call is `legal_envelopes.request`.

## Settings

`legal_settings.update` takes them in `signing`; `null` goes back to the default.

| Option | Default | |
|---|---|---|
| `expiry_days` | 30 | days to sign |
| `reminder_days`, `reminder_max` | 3, 3 | reminders to whoever was asked; 0 turns them off |
| `verification` | `link_and_code` | of signers that name none |
| `code_ttl_min`, `code_attempts`, `codes_max` | 15, 5, 10 | emailed codes: minutes, wrong tries, codes a signer can ask for before entering a right one |
| `access_attempts` | 10 | wrong access codes |
| `session_hours` | 12 | how long a browser stays verified |
| `max_signers` | 10 | per envelope |
| `attach_max_mb` | 10 | a larger signed PDF is a link in the email |
| `retention_days` | 365 | voided, declined and expired envelopes are deleted after this |
| `contact` | privacy contact | who gives out paper copies |
| `accent`, `background`, `contrast`, `scheme` | | look of the signing page |
| `disclosure` | built in | consent text per locale, Markdown |

Names, addresses, signatures, IP addresses and signed PDFs are encrypted at rest when a keyring or KMS is configured. Names
in Latin, Greek and Cyrillic letters can be typed; for others the signer draws, and the PDF needs a font for the name
(`KET_RENDER_FONTS_DIR`).
