<!-- ket: aliases=compliance/dpia-templates.md -->
# Data protection impact assessments — templates

**Templates, not legal advice.** Art 35 GDPR requires a DPIA where processing is likely to result in a high risk;
systematic monitoring of behaviour (analytics, replay) and profiling (satisfaction estimation) are common
triggers. Each template lists what Ket does and which controls reduce the risk; you add the context, the
necessity assessment and your decision. Last reviewed: 2026-11-24.

Every DPIA records: owner, date, DPO advice, review date, and sign-off.

## Common structure

1. **Description**: purpose, scope (apps, environments), data, data subjects, retention, recipients.
2. **Necessity and proportionality**: lawful basis, why less data would not do, how data subjects are informed,
   how they exercise their rights.
3. **Risks**: likelihood and severity for data subjects.
4. **Measures**: controls that reduce each risk, with residual risk.
5. **Decision**: accept, change, or consult the supervisory authority (Art 36).

## 1. Product analytics

| Risk | Ket controls | Your measures | Residual |
|---|---|---|---|
| tracking without valid consent | consent enforced at the edge, `auto` mode by region, opt-in for EEA/UK/CH/BR, GPC honoured | banner texts, policy version | |
| re-identification of pseudonymous ids | server-derived person ids, cookieless daily ids, IP used for geolocation then discarded | no free-text PII in properties | |
| excessive retention | retention per data kind, TTLs and purge jobs | set periods per environment | |
| unauthorised access | RBAC, 2FA, key grants, audit log | access reviews | |
| inability to honour rights | DSR access and erasure across every store, edge suppression, `reapply_erasures` after restores | request intake process | |

## 2. Session replay

| Risk | Ket controls | Your measures | Residual |
|---|---|---|---|
| capture of typed or displayed personal data | mask-everything defaults, `replay` purpose required | review unmasked elements | |
| capture of special-category or children's data | replay off for child-directed apps (children's mode) | exclude sensitive pages | |
| long-lived recordings | `replay` retention (default 30 days) | | |

## 3. AI proxy

| Risk | Ket controls | Your measures | Residual |
|---|---|---|---|
| personal data sent to third-country AI providers | provider registry with region tags; providers per environment; subprocessor list | transfer assessment, provider terms (no training, ZDR) | |
| storage of prompts and completions | bodies stored only with the `ai_logging` purpose; per-request log modes; redaction | log mode per script | |
| inaccurate or harmful output affecting users | guardrails, evals | human review where decisions matter | |
| lack of transparency | `ket-ai-generated` header, `<AIDisclosure/>` helper ([ai-act-guidance.md](ai-act-guidance.md)) | disclosure in the UI | |

## 4. Satisfaction estimation (profiling)

| Risk | Ket controls | Your measures | Residual |
|---|---|---|---|
| profiling without a basis | gated by the `personalization` purpose | notice text | |
| use for decisions with significant effects | estimate is a score for product analytics only | do not use it for decisions about individuals | |
| inference of emotions | text and interaction signals, no biometric data (not "emotion recognition" under the AI Act) | | |
