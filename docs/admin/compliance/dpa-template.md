<!-- ket: aliases=compliance/dpa-template.md -->
# Data processing agreement (GDPR Art 28) — template

**Template, not legal advice.** Use it when **you** run Ket on behalf of a business customer (you are the
processor, the customer is the controller). The Ket project is not a party. Have your counsel adapt it to your
contract, governing law and the services you offer. Last reviewed: 2026-11-24.

Text in _italics_ is for you to fill in or delete.

---

**Between** _Customer legal name, address_ ("Controller") **and** _Your legal name, address_ ("Processor"),
together "the parties". This agreement forms part of _the main agreement, date_ ("Agreement").

## 1. Subject matter and duration

1.1 The Processor processes personal data on behalf of the Controller to provide product analytics, crash
reporting, feedback, feature flags, experimentation, scripting and AI gateway services ("Services") using an
installation of the Ket software operated by the Processor.

1.2 This agreement lasts as long as the Processor processes personal data for the Controller under the Agreement.

## 2. Nature, purpose and categories (Annex 1)

The nature and purpose of processing, the categories of data subjects and personal data, and the retention
periods are in Annex 1. The Processor processes personal data only on the Controller's documented instructions,
including the configuration the Controller sets in the Services (consent modes, retention policies, enabled
features), unless EU or Member State law requires otherwise; in that case the Processor informs the Controller
first, unless the law prohibits it.

## 3. Confidentiality

The Processor ensures that persons authorised to process the personal data are bound by confidentiality.

## 4. Security (Annex 2)

The Processor implements the technical and organisational measures in Annex 2 (start from
[toms.md](toms.md)) and keeps them appropriate to the risk (Art 32).

## 5. Subprocessors (Annex 3)

5.1 The Controller authorises the subprocessors in Annex 3. Generate the list from the installation (Op
`compliance.subprocessors`) so it matches the configuration.

5.2 The Processor informs the Controller of an intended addition or replacement _N_ days in advance; the
Controller may object on reasonable grounds within _N_ days. The Processor imposes data protection obligations on
each subprocessor equivalent to this agreement and remains liable for its subprocessors.

## 6. Data subject rights

The Processor assists the Controller with requests from data subjects (Art 12-22). The Services provide access
and erasure requests through the DSR API ([dsr-api.md](dsr-api.md)); the Controller may file them directly with a
secret key, or the Processor files them within _N_ business days of the Controller's instruction. Deadlines: _30
days (GDPR), 45 days (CCPA), 15 days (LGPD)_ from receipt by the Controller.

## 7. Assistance

The Processor assists the Controller with security, breach notification, DPIAs and prior consultation (Art 32-36),
taking into account the nature of processing and the information available. [dpia-templates.md](dpia-templates.md)
covers the Services' main processing.

## 8. Personal data breaches

The Processor notifies the Controller without undue delay, and in any case within _N_ hours, after becoming aware
of a personal data breach, with the information in Art 33(3) as far as available.

## 9. Deletion or return

At the end of the Services, the Processor, at the Controller's choice, returns the personal data (exports in
open formats: JSON lines, CSV, Parquet) and deletes it, including by deleting the Controller's organisation or
environments (which destroys their encryption keys), and deletes remaining copies in backups by their expiry _N_
days later, unless law requires storage.

## 10. Audits

The Processor makes available the information needed to demonstrate compliance, including the evidence pack (Op
`compliance.evidence_export`) and the control mapping ([control-mapping.md](control-mapping.md)), and allows for
audits by the Controller or its mandated auditor _with N days' notice, at most once a year, at the Controller's
cost_.

## 11. International transfers

11.1 Personal data is processed in _region_. Transfers outside the EEA (or UK, Switzerland) take place only with
a valid transfer mechanism.

11.2 Where the Processor (or a subprocessor) in a third country without an adequacy decision receives personal
data, the parties incorporate the EU Standard Contractual Clauses (Commission Implementing Decision (EU)
2021/914): **Module 2** (controller to processor) between the Controller and the Processor, **Module 3**
(processor to processor) for onward transfers to subprocessors. Fill in Annex I.A-C, II (the TOMs) and III (the
subprocessors) of the SCCs from the annexes of this agreement; choose Clause 7 (docking), Clause 9 option 2
(general authorisation), Clause 11 option, Clause 13 supervisory authority, Clause 17 and 18 governing law and
courts (an EU Member State).

11.3 For transfers from the UK, add the UK International Data Transfer Addendum to the SCCs (or use the UK IDTA),
and for Switzerland the Swiss amendments. Do a transfer impact assessment for each third country. AI providers
are the most common transfer: check `ai_providers` regions and the providers' own terms.

## 12. Liability and order of precedence

Liability follows the Agreement. In a conflict, the SCCs prevail over this agreement, and this agreement over the
Agreement.

---

## Annex 1 — Processing

| Item | Description |
|---|---|
| Data subjects | end users of the Controller's apps and websites; the Controller's staff using the dashboard |
| Categories of data | identifiers (user ids, device ids, IP addresses used for geolocation then discarded or truncated per configuration), usage events, sessions, crash reports and attachments, feedback text and screenshots, feature-flag assignments, AI prompts and completions (if AI logging is enabled), consent records |
| Special categories | none; the Controller must not send them |
| Purposes | product analytics, crash diagnosis, feedback handling, experimentation, AI features, _others_ |
| Retention | per data kind, set in the Services (Op `retention_policies.list`); _list the configured periods_ |
| Location | _hosting region_ |

## Annex 2 — Technical and organisational measures

_Paste [toms.md](toms.md) completed with your hosting and organisational measures._

## Annex 3 — Subprocessors

_Paste the markdown of Op `compliance.subprocessors`, and add your hosting provider and anything outside Ket._
