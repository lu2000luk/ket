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

| Item | Description |
|---|---|
| Processing | operation and improvement of our apps and websites |
| Purposes | {% for p in generated.purposes %}{{ p.name }}: {{ p.description }}<br>{% endfor %}security and support of the services |
| Data subjects | {{ generated.processing.data_subjects | join: ", " }} |
| Categories of data | {{ generated.processing.data_categories | join: ", " }} |
| Consent | {{ generated.consent.description }} |
| Recipients | {% for s in recipients %}{{ s.name }}{% if s.host %} ({{ s.host }}){% endif %}{% unless forloop.last %}, {% endunless %}{% else %}none{% endfor %} |
| Transfers to third countries | {{ vars.transfers }} |
{% if vars.activities.size > 0 %}

Other activities:

| Activity | Purpose | Data subjects | Data | Recipients | Kept for |
|---|---|---|---|---|---|
{%- for a in vars.activities %}
| {{ a.name }} | {{ a.purpose }} | {{ a.data_subjects }} | {{ a.data }} | {{ a.recipients | default: "none" }} | {{ a.retention | default: "not recorded" }} |
{%- endfor %}
{% endif %}
{% if vars.processor %}

## 3. Processing as processor (Art 30(2))

| Item | Description |
|---|---|
| Controllers | {{ vars.controllers }} |
| Categories of processing | {{ generated.processing.nature }} |
| Transfers to third countries | {{ vars.transfers }} |
| Sub-processors | {% for s in recipients %}{{ s.name }}{% if s.host %} ({{ s.host }}){% endif %}{% unless forloop.last %}, {% endunless %}{% else %}none{% endfor %} |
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
