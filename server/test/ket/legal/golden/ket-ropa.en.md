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

### Product analytics

| Item | Description |
|---|---|
| Purpose | to measure how the product is used and improve it |
| Legal basis | consent, Art 6(1)(a) |
| Data subjects | end users of our apps and websites |
| Categories of data | usage events, sessions, device and approximate location; personal properties: email (stored as a hash) |
| Recipients | Object storage |
| Transfers to third countries | none |
| Kept for | 365 days |

### Payroll

| Item | Description |
|---|---|
| Purpose | to pay our staff |
| Legal basis | legal obligation, Art 6(1)(c) |
| Data subjects | employees |
| Categories of data | bank details, salaries |
| Recipients | none |
| Transfers to third countries | none |
| Kept for | 10 years |

Consent: what applies depends on where you are.

## 3. Processing as processor (Art 30(2))

| Item | Description |
|---|---|
| Controllers | the customers with a data processing agreement, listed in the register of agreements |
| Categories of processing | collection, storage, analysis, display and deletion of data about the use of the services |
| Transfers to third countries | Example \| AI \*Inc\* (US): EU-US Data Privacy Framework (Art 45 GDPR) |
| Sub-processors | Example \| AI \*Inc\* (api.ai.example), Mail Relay GmbH (smtp.relay.example), Object storage (s3.eu-central-1.example) |

## Recipients

| Recipient | Purpose | Personal data | Location | Transfer safeguard |
|---|---|---|---|---|
| Example \| AI \*Inc\* (api.ai.example) | AI features | prompts and answers | US | EU-US Data Privacy Framework (Art 45 GDPR) |
| Mail Relay GmbH (smtp.relay.example) | message delivery | email addresses and message text | not recorded | not needed |
| Object storage (s3.eu-central-1.example) | attachments and exports | content and attachments | eu-central-1 | not needed |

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