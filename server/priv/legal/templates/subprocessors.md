---
name: Sub-processor list
title: Sub-processors
type: subprocessors
audience: public
locale: en
---
<!-- Template, not legal advice. The list comes from the configuration of this installation: check that it is complete. -->
# {{ doc.title }}

{{ owner.legal_name }} uses the third parties below to process personal data on behalf of its customers. Last updated {{ doc.date }}.

{% if generated.subprocessors.size > 0 %}
| Sub-processor | Purpose | Personal data | Location | Transfer safeguard |
|---|---|---|---|---|
{%- for s in generated.subprocessors %}
| {{ s.name }}{% if s.host %} ({{ s.host }}){% endif %} | {{ s.purpose }} | {{ s.data }} | {{ s.location | default: "on request" }} | {{ s.safeguard | default: "not needed" }} |
{%- endfor %}
{% elsif generated.infrastructure.size == 0 %}
We currently use no sub-processors.
{% endif %}
{% if generated.infrastructure.size > 0 %}

## Infrastructure

| Component | Purpose | Location |
|---|---|---|
{%- for s in generated.infrastructure %}
| {{ s.name }} | {{ s.purpose }} | {{ s.location | default: "on request" }} |
{%- endfor %}
{% endif %}

## Changes

We tell customers about a new or replaced sub-processor at least {{ generated.notice.days }} days before it takes effect, so that they can object under their data processing agreement.

## Contact

Questions: {{ owner.privacy_email | default: owner.email }}
