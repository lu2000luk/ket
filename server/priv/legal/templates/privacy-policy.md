---
name: Privacy policy
title: Privacy Policy
type: privacy_policy
audience: public
locale: en
---
<!--
Template, not legal advice: have your counsel adapt it. It covers GDPR Art 13 and 14 for the data this installation
collects. Add what you collect elsewhere (payments, accounts, support tools) in other_processing.
-->
# {{ doc.title }}

Last updated {{ doc.date }}.

This policy explains what personal data {{ owner.legal_name }} ("we") processes when you use {{ vars.service_name }} (the "service"), why, and which rights you have.

## Who is responsible

{{ owner.legal_name }}<br>{{ owner.address }}<br>{{ owner.privacy_email | default: owner.email }}
{% if owner.dpo_name %}

Data protection officer: {{ owner.dpo_name }}{% if owner.dpo_email %}, {{ owner.dpo_email }}{% endif %}
{% endif %}
{% if owner.eu_representative %}

Representative in the EU: {{ owner.eu_representative }}
{% endif %}
{% if owner.uk_representative %}

Representative in the UK: {{ owner.uk_representative }}
{% endif %}

## What we process and how long we keep it

| Data | Kept for |
|---|---|
{%- for r in generated.retention %}
| {{ r.label }} | {% if r.days %}{{ r.days }} days{% else %}until deleted{% endif %} |
{%- endfor %}

We receive this data from the devices you use the service with and from what you send us.
{% if vars.other_processing %}

{{ vars.other_processing }}
{% endif %}

## Why we process it

| Purpose | Legal basis (GDPR) |
|---|---|
| Providing the service and support | performance of a contract, Art 6(1)(b) |
| Keeping the service secure and finding errors | legitimate interest in a safe and working service, Art 6(1)(f) |
{%- for p in generated.purposes %}
| {{ p.name }}: {{ p.description }} | {{ p.legal_basis }} |
{%- endfor %}
| Meeting legal obligations | legal obligation, Art 6(1)(c) |

Consent: {{ generated.consent.description }}. You can withdraw consent at any time with effect for the future.

## Who receives it

{% assign recipients = generated.subprocessors | concat: generated.infrastructure %}
{% if recipients.size > 0 %}
Service providers process data on our behalf, under contract and only on our instructions:

| Provider | Purpose | Location |
|---|---|---|
{%- for s in recipients %}
| {{ s.name }}{% if s.host and s.category != "infrastructure" and s.category != "key_management" %} ({{ s.host }}){% endif %} | {{ s.purpose }} | {{ s.location | default: "on request" }} |
{%- endfor %}
{% else %}
We do not share this data with service providers.
{% endif %}

We disclose data to authorities only where the law requires it.

## Transfers to other countries

{{ vars.transfers }}
{% if generated.transfers.size > 0 %}

| Provider | Country | Safeguard |
|---|---|---|
{%- for t in generated.transfers %}
| {{ t.name }} | {{ t.country }} | {{ t.safeguard }} |
{%- endfor %}
{% endif %}

## Your rights

Depending on where you live, you can ask us for access to your data, a copy in a portable format, correction, deletion or restriction, object to processing based on legitimate interests, and withdraw consent. {% if generated.data_request %}Use our [request form]({{ generated.data_request.url }}) or write to{% else %}Write to{% endif %} {{ owner.privacy_email | default: owner.email }}. We answer within the time the law sets.

You can complain to a data protection authority{% if owner.supervisory_authority %}, for example {{ owner.supervisory_authority }}{% endif %}.

You do not have to give us your data, but parts of the service do not work without it. We make no decisions about you based solely on automated processing that have legal or similarly significant effects.
{% if vars.sells_data == false %}

We do not sell your personal data or share it for cross-context behavioural advertising. We honour the Global Privacy Control signal.
{% endif %}

## Children

The service is not meant for children under {{ vars.minimum_age }}. If you believe a child has given us data, tell us and we delete it.

## Changes

We publish changes here with a new date, and tell you about important changes before they apply.
