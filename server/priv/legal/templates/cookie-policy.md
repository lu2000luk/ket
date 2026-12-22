---
name: Cookie policy
title: Cookie Policy
type: cookie_policy
audience: public
locale: en
---
<!-- Template, not legal advice. Check the list against the cookies and storage your sites really use. -->
# {{ doc.title }}

Last updated {{ doc.date }}.

This policy describes the cookies and similar storage {{ owner.legal_name }} uses on {{ vars.sites }}.

## Your choice

Consent: {{ generated.consent.description }}. Strictly necessary storage works without consent. You can change your choice at any time{% if vars.settings_link %} in the [privacy settings]({{ vars.settings_link }}){% endif %}, and delete cookies in your browser.

## Purposes

| Purpose | What it is for |
|---|---|
| Strictly necessary | to provide the site, keep it secure and remember your privacy choice |
{%- for p in generated.purposes %}
| {{ p.name }} | {{ p.description }} |
{%- endfor %}
{% if generated.cookies.size > 0 or vars.cookies.size > 0 %}

## Cookies and storage

| Name | Provider | Purpose | Lifetime |
|---|---|---|---|
{%- for c in generated.cookies %}
| {{ c.name }} | {{ c.provider | default: owner.legal_name }} | {{ c.purpose }} | {{ c.lifetime | default: "session" }} |
{%- endfor %}
{%- for c in vars.cookies %}
| {{ c.name }} | {{ c.provider | default: owner.legal_name }} | {{ c.purpose }} | {{ c.lifetime | default: "session" }} |
{%- endfor %}
{% endif %}

## Contact

Questions: {{ owner.privacy_email | default: owner.email }}
