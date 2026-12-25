---
name: Business associate agreement
title: Business Associate Agreement
type: baa
audience: customer
locale: en
---
<!--
Template, not legal advice: have your counsel adapt it. For a customer that is a HIPAA covered entity (or a business
associate of one) and you as its business associate. It follows 45 CFR 164.504(e) and 164.314(a).
-->
# {{ doc.title }}

{% if doc.number %}Agreement {{ doc.number }}, version {{ doc.version }}. {% endif %}Dated {{ doc.date }}.

**Between**

(1) **{{ party.legal_name }}**, {{ party.address | newline_to_br | replace: "<br />", ", " | strip_newlines }} ("**Covered Entity**"); and

(2) **{{ owner.legal_name }}**, {{ owner.address | newline_to_br | replace: "<br />", ", " | strip_newlines }} ("**Business Associate**").

## 1. Background and definitions

1.1 Business Associate provides {{ vars.services }} to Covered Entity under {{ vars.main_agreement }} (the "**Main Agreement**") and may create, receive, maintain or transmit protected health information on its behalf.

1.2 This agreement (the "**BAA**") is the contract required by 45 CFR 164.502(e), 164.504(e), 164.308(b) and 164.314(a). Terms used and not defined here have the meaning given in the HIPAA Privacy, Security, Breach Notification and Enforcement Rules at 45 CFR Parts 160 and 164 (the "**HIPAA Rules**"). "**PHI**" means protected health information that Business Associate creates, receives, maintains or transmits on behalf of Covered Entity.

1.3 If Covered Entity is itself a business associate of another covered entity, this BAA applies to Business Associate as its subcontractor.

## 2. Permitted uses and disclosures

2.1 Business Associate may use and disclose PHI only as necessary to provide the services under the Main Agreement, as permitted or required by this BAA, or as required by law.

2.2 Business Associate may not use or disclose PHI in a manner that would violate Subpart E of 45 CFR Part 164 if done by Covered Entity, except as sections 2.3 and 2.4 allow.

2.3 Business Associate may use PHI for its own proper management and administration and to carry out its legal responsibilities. It may disclose PHI for those purposes if the disclosure is required by law, or if it obtains reasonable assurances from the recipient that the PHI will be held confidentially and used or further disclosed only as required by law or for the purposes for which it was disclosed, and that the recipient will notify Business Associate of any breach of confidentiality it becomes aware of.
{% if vars.data_aggregation %}

2.4 Business Associate may provide data aggregation services relating to the health care operations of Covered Entity.
{% else %}

2.4 Business Associate does not provide data aggregation services.
{% endif %}
{% if vars.de_identification %}

2.5 Business Associate may de-identify PHI in accordance with 45 CFR 164.514(a) to (c) and use the de-identified information as the law allows.
{% else %}

2.5 Business Associate may de-identify PHI only on the written instruction of Covered Entity.
{% endif %}

2.6 Uses, disclosures and requests are limited to the minimum necessary, as 45 CFR 164.502(b) requires.

## 3. Obligations of Business Associate

Business Associate will:

(a) not use or further disclose PHI other than as permitted or required by this BAA or as required by law;

(b) use appropriate safeguards and comply, where applicable, with Subpart C of 45 CFR Part 164 with respect to electronic PHI, to prevent use or disclosure of PHI other than as provided for by this BAA;

(c) report to Covered Entity any use or disclosure of PHI not provided for by this BAA of which it becomes aware, including breaches of unsecured PHI as required by 45 CFR 164.410, and any security incident of which it becomes aware;

(d) in accordance with 45 CFR 164.502(e)(1)(ii) and 164.308(b)(2), ensure that any subcontractors that create, receive, maintain or transmit PHI on its behalf agree to the same restrictions, conditions and requirements that apply to Business Associate with respect to that information;

(e) make PHI in a designated record set available to Covered Entity within {{ vars.access_days }} days of a request, as necessary to satisfy 45 CFR 164.524;

(f) make PHI in a designated record set available for amendment, and incorporate amendments directed or agreed to by Covered Entity, within {{ vars.access_days }} days of a request, in accordance with 45 CFR 164.526;

(g) maintain, and make available to Covered Entity within {{ vars.access_days }} days of a request, the information required to provide an accounting of disclosures in accordance with 45 CFR 164.528;

(h) to the extent it is to carry out an obligation of Covered Entity under Subpart E of 45 CFR Part 164, comply with the requirements of Subpart E that apply to Covered Entity in the performance of that obligation; and

(i) make its internal practices, books and records relating to the use and disclosure of PHI available to the Secretary of the U.S. Department of Health and Human Services for purposes of determining compliance with the HIPAA Rules.

## 4. Reports

4.1 Business Associate reports a use or disclosure not provided for by this BAA, a security incident that led to unauthorised access, use, disclosure, modification or destruction of PHI, and a breach of unsecured PHI without unreasonable delay and no later than {{ vars.breach_days }} days after discovery.

4.2 The report of a breach includes, to the extent possible, the identification of each individual whose unsecured PHI has been or is reasonably believed to have been affected, and any other available information Covered Entity must include in its notification to individuals under 45 CFR 164.404(c).

4.3 This section is notice of the ongoing occurrence of unsuccessful security incidents, such as pings, port scans and failed log-on attempts, for which no further report is made as long as no PHI is accessed, used or disclosed.

## 5. Obligations of Covered Entity

Covered Entity will notify Business Associate of any limitation in its notice of privacy practices, any change in or revocation of an individual's permission, and any restriction it has agreed to, as far as they may affect the use or disclosure of PHI by Business Associate. Covered Entity will not ask Business Associate to use or disclose PHI in a manner that Subpart E of 45 CFR Part 164 would not permit Covered Entity itself, except as sections 2.3 and 2.4 allow.

## 6. Term and termination

6.1 This BAA applies from {% if doc.effective_at %}{{ doc.effective_at }}{% else %}the date of the last signature{% endif %} until all PHI is returned or destroyed.

6.2 Covered Entity may terminate this BAA, and the Main Agreement as far as it involves PHI, if it determines that Business Associate has violated a material term of this BAA. Covered Entity may first give Business Associate {{ vars.cure_days }} days to cure the violation.

6.3 At termination, Business Associate returns or destroys, if feasible, all PHI it still maintains in any form, including PHI held by its subcontractors, and retains no copies. If return or destruction is not feasible, Business Associate extends the protections of this BAA to that PHI and limits further uses and disclosures to the purposes that make return or destruction infeasible.

## 7. General

7.1 The parties will amend this BAA as necessary for Covered Entity to comply with the HIPAA Rules. A reference to a section of the HIPAA Rules is to the section as in effect or as amended.

7.2 An ambiguity is resolved in favour of a meaning that permits compliance with the HIPAA Rules. If this BAA and the Main Agreement conflict about PHI, this BAA prevails.

7.3 Nothing in this BAA gives rights to anyone other than the parties. Sections 6.3 and 7 survive termination.

7.4 This BAA is governed by {{ owner.governing_law | default: "the law that governs the Main Agreement" }}, to the extent federal law does not apply.

## Signatures

**For Covered Entity, {{ party.legal_name }}**

Name: {{ party.signatory_name | default: "____________________" }}<br>Title: {{ party.signatory_title | default: "____________________" }}

{% signature "party" %}

{% date_signed "party" %}

**For Business Associate, {{ owner.legal_name }}**

Name: {{ owner.signatory_name | default: "____________________" }}<br>Title: {{ owner.signatory_title | default: "____________________" }}

{% signature "owner" %}

{% date_signed "owner" %}
