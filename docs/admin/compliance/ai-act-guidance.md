<!-- ket: aliases=compliance/ai-act-guidance.md -->
# EU AI Act guidance for apps using the AI proxy

Last reviewed: 2026-11-24. Not legal advice. The Digital Omnibus (Regulation (EU) 2026/1744) moved several dates
and commentary differs; check the current text before relying on a date.

## Roles

Ket is infrastructure: the AI proxy forwards your app's requests to the providers you configure. When your app
puts an AI system in front of people, **you** are the deployer (and possibly the provider of that AI system) and
the transparency duties are yours. The model providers carry the general-purpose AI model duties.

## Article 50 transparency

| Duty | What it means for your app | Ket helps with |
|---|---|---|
| Art 50(1): tell people they are interacting with an AI system, unless obvious | a visible notice in chat and assistant UIs | `<AIDisclosure/>` in `@ket/react` (planned, 06 §5.10) |
| Art 50(2): machine-readable marking of synthetic audio, image, video and text (providers) | marking generated content | the `ket-ai-generated: 1` response header and an SSE comment line on streams (planned, 06 §5.10), so your client can label output |
| Art 50(3): inform people exposed to emotion recognition or biometric categorisation | not applicable to Ket's satisfaction estimate (see below) | |
| Art 50(4): disclose deep fakes and AI-generated text published to inform the public | label such content | the same header |

Art 50(1), (3) and (4) apply from 2026-08-02.

## Satisfaction estimation

Ket's satisfaction estimate uses text and interaction signals, not biometric data, so it is not an "emotion
recognition system" in the AI Act's sense. It is still profiling under the GDPR: it runs only with the
`personalization` purpose and belongs in your privacy notice (Op `compliance.privacy_notice`) and DPIA
([dpia-templates.md](dpia-templates.md)).

## AI literacy (Art 4)

Staff who operate or use AI systems need sufficient AI literacy. This is your organisational duty; record the
training you give.

## Checklist

- [ ] Each AI feature shows a disclosure where it is not obvious.
- [ ] Clients label generated content (with `ket-ai-generated` once it ships).
- [ ] Providers per environment and their regions are reviewed ([subprocessors.md](subprocessors.md)).
- [ ] `ai_logging` consent and log modes match what your notice says is stored.
- [ ] High-risk uses (Annex III, e.g. employment, credit, education) are assessed separately; Ket does not make
      a use case compliant.
