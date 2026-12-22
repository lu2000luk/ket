---
name: Terms of service
title: Terms of Service
type: terms
audience: public
locale: en
---
<!--
Template, not legal advice: have your counsel adapt it, in particular liability, consumer rights and withdrawal, which
differ by country.
-->
# {{ doc.title }}

Last updated {{ doc.date }}{% if doc.effective_at %}, in effect from {{ doc.effective_at }}{% endif %}.

## 1. Who we are and what this covers

These terms are the agreement between you and {{ owner.legal_name }}, {{ owner.address | newline_to_br | replace: "<br />", ", " | strip_newlines }} ("we"), for the use of {{ vars.service_name }} (the "service"). By creating an account or using the service you accept them. If you use the service for an organisation, you accept them for it and confirm that you may do so.

## 2. Your account

You must be at least {{ vars.minimum_age }} years old. Give correct information, keep your credentials secret, and tell us without delay if someone else uses your account. You are responsible for what happens under your account unless you are not at fault.

## 3. Acceptable use

You may not:

- break the law or the rights of others with the service;
- upload malware, or try to get around security, limits or access controls;
- disrupt the service or use it in a way that harms other users;
- resell or copy the service, or take it apart except where the law allows it.

We may suspend an account that breaks these rules. Where possible, we warn you first.

## 4. Your content

Your content stays yours. You give us the right to host, copy, process and show it as far as needed to run the service for you. You confirm that you have the rights to the content you upload.

## 5. Our service

We own the service and its software, or have the rights to them. You receive a non-exclusive, non-transferable right to use the service while your agreement lasts. We work to keep the service available but do not promise uninterrupted operation, and we may change it for a good reason, such as security, legal requirements or improvement.
{% if vars.paid %}

## 6. Fees

Prices, billing periods and what a plan contains are shown when you order. Fees are due in advance and paid plans renew for the same period until cancelled. If we change prices, we tell you at least {{ vars.notice_days }} days before the next renewal, and you can cancel until then. Consumer rights of withdrawal under the law apply.
{% else %}

## 6. Fees

The service is free of charge.
{% endif %}

## 7. Ending the agreement

You can close your account at any time. We can end the agreement with {{ vars.notice_days }} days' notice, or immediately if you seriously or repeatedly break these terms. Before the agreement ends you can export your content; afterwards we delete it, except where the law requires us to keep it.

## 8. Liability

We are liable without limit for intent and gross negligence, for injury to life, body or health, and wherever the law does not allow a limit. Otherwise we are liable only for the breach of obligations essential to the agreement, and only for foreseeable damage typical for it{% if vars.liability_cap %}, up to {{ vars.liability_cap }}{% endif %}. Mandatory consumer rights are not affected.

## 9. Privacy

How we process personal data is described in our privacy policy{% if vars.privacy_url %}: <{{ vars.privacy_url }}>{% endif %}.

## 10. Changes to these terms

We may change these terms for a good reason. We tell you at least {{ vars.notice_days }} days before a change applies. If you do not agree, you can end the agreement before then.

## 11. Law and disputes

These terms are governed by {{ owner.governing_law }}. If you are a consumer, you keep the protection of the mandatory law of the country you live in. For businesses, {{ owner.jurisdiction | default: "the courts at our registered address" }} have jurisdiction. If a provision is invalid, the others stay in effect.

## 12. Contact

{{ owner.legal_name }}<br>{{ owner.address }}<br>{{ owner.email | default: owner.privacy_email }}{% if owner.registration_number %}<br>Registration number {{ owner.registration_number }}{% endif %}{% if owner.vat_number %}<br>VAT number {{ owner.vat_number }}{% endif %}
