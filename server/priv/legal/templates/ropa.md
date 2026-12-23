---
name: Record of processing activities
title: Record of Processing Activities
type: ropa
audience: own
locale: en
---
<!-- Template, not legal advice. Records under GDPR Art 30(1) (controller) and Art 30(2) (processor). -->
# {{ doc.title }}

Kept under Article 30 GDPR. Status: {{ doc.date }}. Environment: {{ generated.env.name }}.

## 1. Organisation

| Item | Details |
|---|---|
| Name | {{ owner.legal_name }} |
| Address | {{ owner.address }} |
| Contact | {{ owner.privacy_email | default: owner.email }} |
| Data protection officer | {% if owner.dpo_name %}{{ owner.dpo_name }}{% if owner.dpo_email %}, {{ owner.dpo_email }}{% endif %}{% else %}not appointed{% endif %} |
| Representative in the EU | {{ owner.eu_representative | default: "not applicable" }} |
| Representative in the UK | {{ owner.uk_representative | default: "not applicable" }} |
| Supervisory authority | {{ owner.supervisory_authority | default: "not recorded" }} |

{% assign recipients = generated.subprocessors | concat: generated.infrastructure %}
## 2. Processing as controller (Art 30(1))

{% for a in generated.activities %}
### {{ a.name }}

| Item | Description |
|---|---|
| Purpose | {{ a.purpose }} |
| Legal basis | {{ a.legal_basis }} |
| Data subjects | {{ a.data_subjects }} |
| Categories of data | {{ a.data }} |
| Recipients | {{ a.recipients }} |
| Transfers to third countries | {{ a.transfers }} |
| Kept for | {{ a.retention }} |

{% endfor %}
Consent: {{ generated.consent.description }}.
{% if vars.processor %}

## 3. Processing as processor (Art 30(2))

| Item | Description |
|---|---|
| Controllers | {{ vars.controllers }} |
| Categories of processing | {{ generated.processing.nature }} |
| Transfers to third countries | {% for t in generated.transfers %}{{ t.name }} ({{ t.country }}): {{ t.safeguard }}{% unless forloop.last %}<br>{% endunless %}{% else %}none{% endfor %} |
| Sub-processors | {% for s in recipients %}{{ s.name }}{% if s.host %} ({{ s.host }}){% endif %}{% unless forloop.last %}, {% endunless %}{% else %}none{% endfor %} |
{% endif %}

## Recipients

{% if recipients.size > 0 %}
| Recipient | Purpose | Personal data | Location | Transfer safeguard |
|---|---|---|---|---|
{%- for s in recipients %}
| {{ s.name }}{% if s.host %} ({{ s.host }}){% endif %} | {{ s.purpose }} | {{ s.data }} | {{ s.location | default: "not recorded" }} | {{ s.safeguard | default: "not needed" }} |
{%- endfor %}
{% else %}
None.
{% endif %}

## Time limits for erasure

| Data | Kept for |
|---|---|
{%- for r in generated.retention %}
| {{ r.category }} | {% if r.days %}{{ r.days }} days{% else %}until deleted{% endif %} |
{%- endfor %}

## Security measures (Art 32(1))

{% for m in generated.toms %}
**{{ m.title }}** ({{ m.gdpr }})

{% for line in m.measures %}- {{ line }}
{% endfor %}
{% endfor %}
