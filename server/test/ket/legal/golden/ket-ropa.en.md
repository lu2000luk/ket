# Record of Processing Activities

Kept under Article 30 GDPR. Status: 2026-12-10. Environment: Production.

## 1. Organisation

| Item | Details |
|---|---|
| Name | Acme Ltd |
| Address | 1 Main Street<br>Dublin 1, Ireland |
| Contact | privacy@acme.example |
| Data protection officer | not appointed |
| Representative in the EU | not applicable |
| Representative in the UK | not applicable |
| Supervisory authority | not recorded |

## 2. Processing as controller (Art 30(1))

| Item | Description |
|---|---|
| Processing | operation and improvement of our apps and websites |
| Purposes | Analytics: to measure how the product is used and improve it<br>security and support of the services |
| Data subjects | end users of the apps and websites that use the services |
| Categories of data | product usage events and sessions, feedback sent by users |
| Consent | nothing beyond strictly necessary data is collected before you consent |
| Recipients | Example \| AI \*Inc\* (api.ai.example), Mail Relay GmbH (smtp.relay.example), Object storage (s3.eu-central-1.example) |
| Transfers to third countries | none other than those of the recipients listed here, under an adequacy decision or the EU Standard Contractual Clauses |

## 3. Processing as processor (Art 30(2))

| Item | Description |
|---|---|
| Controllers | the customers with a data processing agreement, listed in the register of agreements |
| Categories of processing | collection, storage, analysis, display and deletion of data about the use of the services |
| Transfers to third countries | none other than those of the recipients listed here, under an adequacy decision or the EU Standard Contractual Clauses |
| Sub-processors | Example \| AI \*Inc\* (api.ai.example), Mail Relay GmbH (smtp.relay.example), Object storage (s3.eu-central-1.example) |

## Time limits for erasure

| Data | Kept for |
|---|---|
| product usage events and sessions | 365 days |
| feedback sent by users | until deleted |

## Security measures (Art 32(1))

**Encryption** (Art 32(1)(a))

- TLS on public listeners
- personal data encrypted at rest

**Integrity** (Art 32(1)(b))

- changes are written to an audit log