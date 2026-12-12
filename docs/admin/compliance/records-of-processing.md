<!-- ket: aliases=compliance/records-of-processing.md -->
# Records of processing (GDPR Art 30) — template

**Template, not legal advice.** One record per processing activity that uses Ket. The rows below are pre-filled
with what Ket does; complete the italic parts and remove activities you do not use. Use the second table if you
run Ket as a processor for customers (Art 30(2)). Last reviewed: 2026-11-24.

Controller: _name, address, contact_ · DPO: _name, contact_ · Representative (Art 27): _if any_

## As controller (Art 30(1))

| Activity | Purpose | Lawful basis | Data subjects | Personal data | Recipients | Transfers | Retention | Security |
|---|---|---|---|---|---|---|---|---|
| Product analytics | understand and improve product usage | _consent (EEA, cookies/device access) / legitimate interests_ | app users, website visitors | ids, events, sessions, approximate location, device info | _subprocessors_ | _see transfers_ | events _N_ days (`retention_policies`) | [toms.md](toms.md) |
| Crash reporting | detect and fix errors | _legitimate interests_ | app users | ids (if consented), crash reports, breadcrumbs, attachments | | | crash occurrences _90_ days, attachments _30_ days | |
| Feedback and surveys | collect and act on user feedback | _consent / legitimate interests_ | app users who submit feedback | feedback text, rating, optional e-mail, screenshots | | | feedback _730_ days, media _365_ days | |
| Feature flags and experiments | roll out features, run experiments | _legitimate interests_ | app users | ids, flag assignments, exposures | | | exposures _90_ days | |
| Session replay | reproduce usability issues | _consent_ | website visitors | masked DOM recordings, interactions | | | _30_ days | |
| AI features | provide AI functionality through the AI proxy | _contract / consent_ | app users using AI features | prompts, completions, files (if `ai_logging` consented), metadata | AI providers | _provider regions_ | AI requests _90_ days | |
| Satisfaction estimation | estimate satisfaction with AI answers (profiling) | _consent (`personalization`)_ | AI feature users | interaction signals, text | | | | |
| Messaging | _send product messages_ | _consent (`marketing`)_ | app users | ids, contact data, deliveries | _e-mail provider_ | | deliveries _180_ days | |
| Consent records | prove consent | legal obligation (Art 7(1)) | app users | consent choices, policy versions | | | _5 years_ | |
| Data subject requests | answer rights requests | legal obligation | requesters | request records (subject value encrypted) | | | _3 years_ | |
| Dashboard and audit log | operate the service securely | legitimate interests | staff | e-mail, name, IP, user agent, actions | audit sinks | | audit _365_ days | |

## As processor (Art 30(2))

| Controller (customer) | Categories of processing | Subprocessors | Transfers and safeguards | Security |
|---|---|---|---|---|
| _name, contact_ | _activities above you run for them_ | Op `compliance.subprocessors` | _SCC Module 2/3, IDTA_ | [toms.md](toms.md) |

Retention values: take the current ones from `retention_policies.list` for each environment, or from the
evidence pack's `retention.json`.
