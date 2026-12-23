<!-- ket: aliases=compliance/README.md -->
# Compliance kit

Starting points for the records, contracts and audits of an organisation that runs Ket. Ket is self-hosted only:
the Ket project never receives your data, so there is no DPA, SCC or subprocessor relationship with the project,
and Ket holds no certifications. You are the controller for your app's end users, or the processor when you run
Ket for your own business customers.

**The templates are not legal advice.** They are drafts for your counsel to complete and review. Dated legal
claims carry a "last reviewed" date; check them before you rely on them.

Last reviewed: 2026-11-24.

| File | What it is | Kind |
|---|---|---|
| [self-hosted-guide.md](self-hosted-guide.md) | roles, residency checklist, backups and `reapply_erasures`, encryption and keys, patching | guide |
| [security-overview.md](security-overview.md) | how an install protects data, for security questionnaires | guide |
| [control-mapping.md](control-mapping.md) | SOC 2 Trust Services Criteria and ISO 27001:2022 Annex A mapping with evidence files | generated |
| [toms.md](toms.md) | technical and organisational measures (GDPR Art 32) | generated template |
| [dpa-template.md](dpa-template.md) | Art 28 data processing agreement for when you are the processor, with SCC / UK IDTA guidance | template |
| [records-of-processing.md](records-of-processing.md) | Art 30 records of processing | template |
| [dpia-templates.md](dpia-templates.md) | DPIAs for analytics, session replay, the AI proxy and satisfaction estimation | template |
| [subprocessors.md](subprocessors.md) | how to generate your subprocessor list, and what Ket can connect to | guide + template |
| [cookie-consent-guide.md](cookie-consent-guide.md) | consent modes, `auto` regions, banner, GPC, TCF, Consent Mode | guide |
| [ai-act-guidance.md](ai-act-guidance.md) | EU AI Act transparency duties for apps that use the AI proxy | guide |
| [Data request forms](../../guides/data-request-form.md) | the public form for access, deletion and opt-out requests | guide |
| [dsr-api.md](dsr-api.md) | the DSR and compliance Ops and webhook events | generated |

Generated files are written by `mix ket.gen.compliance` (in `server/`) from the control catalog
(`Ket.Compliance.Controls`) and the Op registry; the server test suite fails when they are stale, so they follow
the code.

## Generated from your install

These come from the running install, so they describe your configuration rather than a template:

- **Legal documents**: DPA, BAA, sub-processor list, record of processing and policies as numbered PDFs filled with
  this install's facts, public policy pages and notices about sub-processor changes, see
  [Legal documents](../../guides/legal-documents.md), signed with the
  [built-in e-signature](../../guides/e-signature.md). Customers ask for them on a
  [legal request page](../../guides/legal-request-page.md).
- **Evidence pack**: `POST /api/v1/orgs/<org>/compliance/evidence` (Op `compliance.evidence_export`,
  `compliance:admin`) returns a 15-minute link to a zip with the files `control-mapping.md` cites.
- **Subprocessor list**: `GET /api/v1/orgs/<org>/compliance/subprocessors` (Op `compliance.subprocessors`) as JSON
  and markdown, across all projects. `subprocessors.list` is the corrected list of one project that documents print.
- **Privacy-notice snippet**: `GET /api/v1/environments/<env>/compliance/privacy-notice` (Op
  `compliance.privacy_notice`): what the environment keeps, for how long, and who receives it.
