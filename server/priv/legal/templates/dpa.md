---
name: Data processing agreement
title: Data Processing Agreement
type: dpa
audience: customer
locale: en
---
<!--
Template, not legal advice: have your counsel adapt it. For you as processor and your customer as controller (or as
processor for its own customers). It follows GDPR Art 28(3) point by point. Set include_scc, include_uk and
include_swiss to match where the parties are and where the data goes.
-->
# {{ doc.title }}

{% if doc.number %}Agreement {{ doc.number }}, version {{ doc.version }}. {% endif %}Dated {{ doc.date }}.

**Between**

(1) **{{ party.legal_name }}**, {{ party.address | newline_to_br | replace: "<br />", ", " | strip_newlines }}{% if party.registration_number %}, registration number {{ party.registration_number }}{% endif %} (the "**Controller**"); and

(2) **{{ owner.legal_name }}**, {{ owner.address | newline_to_br | replace: "<br />", ", " | strip_newlines }}{% if owner.registration_number %}, registration number {{ owner.registration_number }}{% endif %} (the "**Processor**"),

each a "**party**" and together the "**parties**".

## 1. Definitions and scope

1.1 This agreement (the "**DPA**") forms part of {{ vars.main_agreement }} (the "**Main Agreement**") and applies to all personal data the Processor processes on behalf of the Controller to provide {{ vars.services }} (the "**Services**").

1.2 "**Data Protection Law**" means Regulation (EU) 2016/679 ("**GDPR**"), the GDPR as it forms part of the law of the United Kingdom together with the Data Protection Act 2018 ("**UK GDPR**"), the Swiss Federal Act on Data Protection ("**FADP**"), and other data protection laws, each as far as it applies to the processing. "Controller", "processor", "data subject", "personal data", "personal data breach", "processing" and "supervisory authority" have the meaning the GDPR gives them. "**Personal Data**" means the personal data described in Annex I.

1.3 Where the Controller itself acts as a processor for another controller, it confirms that its instructions and the engagement of the Processor are authorised by that controller, and the Processor is its sub-processor under this DPA.

1.4 This DPA applies from {% if doc.effective_at %}{{ doc.effective_at }}{% else %}the date of the last signature{% endif %} for as long as the Processor processes Personal Data.

## 2. Instructions

2.1 The Processor processes Personal Data only on documented instructions from the Controller, including with regard to transfers of Personal Data to a third country or an international organisation, unless Union or Member State law to which the Processor is subject requires it to do otherwise. In that case the Processor informs the Controller of the legal requirement before processing, unless that law prohibits it on important grounds of public interest.

2.2 This DPA, the Main Agreement and the Controller's use and configuration of the Services are the Controller's complete documented instructions. Further instructions are given in writing.

2.3 The Processor immediately informs the Controller if, in its opinion, an instruction infringes Data Protection Law, and may suspend the instruction until the Controller confirms or changes it.

2.4 The Controller is responsible for the lawfulness of the processing it instructs, including the legal basis, the information given to data subjects and any consent.

## 3. Confidentiality

The Processor ensures that the persons it authorises to process Personal Data have committed themselves to confidentiality or are under an appropriate statutory obligation of confidentiality, and that they access Personal Data only as far as they need it for the Services.

## 4. Security

4.1 The Processor takes all measures required by Article 32 GDPR. The measures in place at the date of this DPA are described in Annex II.

4.2 The Processor may change those measures as technology develops, provided the level of protection does not decrease.

## 5. Sub-processors

5.1 The Controller gives the Processor general written authorisation to engage other processors ("**Sub-processors**"). Those engaged at the date of this DPA are listed in Annex III.

5.2 The Processor informs the Controller of any intended addition or replacement of a Sub-processor at least {{ vars.subprocessor_notice_days }} days before it takes effect, so that the Controller can object.

5.3 If the Controller objects within that period on reasonable data protection grounds, the parties look for a solution in good faith. If they find none before the change takes effect, the Controller may terminate the affected Services and receives a refund of prepaid fees for the time after termination.

5.4 The Processor imposes on each Sub-processor, by contract, the same data protection obligations as in this DPA, in particular sufficient guarantees to implement appropriate technical and organisational measures. If a Sub-processor fails to fulfil its obligations, the Processor remains fully liable to the Controller for them.

## 6. Data subject rights

6.1 Taking into account the nature of the processing, the Processor assists the Controller by appropriate technical and organisational measures, as far as possible, in responding to requests to exercise the rights of data subjects under Chapter III GDPR.

6.2 If a data subject contacts the Processor directly, the Processor forwards the request to the Controller without undue delay and does not answer it without the Controller's instruction, unless the law requires it to.

## 7. Personal data breaches

7.1 The Processor notifies the Controller without undue delay, and no later than {{ vars.breach_hours }} hours after becoming aware of it, of a personal data breach affecting Personal Data.

7.2 The notification contains, as far as known, the nature of the breach, the categories and approximate number of data subjects and records concerned, the likely consequences, the measures taken or proposed, and a contact point. Information not available at first is provided in phases without further undue delay.

7.3 The Processor takes reasonable steps to contain and remedy the breach and to limit its effects. A notification is not an admission of fault.

## 8. Assistance

The Processor assists the Controller in ensuring compliance with Articles 32 to 36 GDPR (security, notification of breaches to the supervisory authority and to data subjects, data protection impact assessments and prior consultation), taking into account the nature of the processing and the information available to the Processor.

## 9. Deletion and return

9.1 At the choice of the Controller, the Processor deletes or returns all Personal Data after the end of the provision of the Services, and deletes existing copies, unless Union or Member State law requires storage of the Personal Data.

9.2 If the Controller makes no choice within {{ vars.deletion_days }} days after the end of the Services, the Processor deletes the Personal Data. Copies in backups are deleted when the backups expire and are protected under this DPA until then.

9.3 The Processor confirms the deletion in writing on request.

## 10. Information and audits

10.1 The Processor makes available to the Controller all information necessary to demonstrate compliance with Article 28 GDPR and this DPA, and allows for and contributes to audits, including inspections, conducted by the Controller or another auditor mandated by the Controller.

10.2 The Controller first uses the documents and reports the Processor provides. If they are not sufficient, an inspection takes place during business hours, with at least {{ vars.audit_notice_days }} days' written notice, under an obligation of confidentiality and without unreasonable disruption, no more than once a year unless a supervisory authority requires it or a personal data breach gives reason for it.

## 11. International transfers

11.1 The Processor transfers Personal Data to a third country only on the Controller's documented instructions and where Chapter V GDPR (or the corresponding rules of the UK GDPR or the FADP) is complied with, in particular on the basis of an adequacy decision or of appropriate safeguards.
{% if vars.include_scc %}

11.2 Where the Controller transfers Personal Data to the Processor in a third country without an adequacy decision, the Standard Contractual Clauses apply as set out in Annex IV and form part of this DPA.
{% endif %}

## 12. Liability and precedence

12.1 Each party's liability under this DPA is subject to the limitations of the Main Agreement, as far as Data Protection Law allows. Nothing limits the rights of data subjects under Article 82 GDPR.

12.2 If provisions conflict, {% if vars.include_scc %}the Standard Contractual Clauses prevail over the rest of this DPA, and {% endif %}this DPA prevails over the Main Agreement for the processing of Personal Data.

12.3 This DPA is governed by {{ owner.governing_law | default: "the law that governs the Main Agreement" }}, and {{ owner.jurisdiction | default: "the courts named in the Main Agreement" }} have jurisdiction{% if vars.include_scc %}, except where Annex IV says otherwise{% endif %}.

## Signatures

By signing, each party agrees to this DPA and its annexes.

**For the Controller, {{ party.legal_name }}**

Name: {{ party.signatory_name | default: "____________________" }}<br>Title: {{ party.signatory_title | default: "____________________" }}

{% signature "party" %}

{% date_signed "party" %}

**For the Processor, {{ owner.legal_name }}**

Name: {{ owner.signatory_name | default: "____________________" }}<br>Title: {{ owner.signatory_title | default: "____________________" }}

{% signature "owner" %}

{% date_signed "owner" %}

<!-- pagebreak -->

# Annex I: Parties and processing

## A. Parties

| | Controller (data exporter) | Processor (data importer) |
|---|---|---|
| Name | {{ party.legal_name }} | {{ owner.legal_name }} |
| Address | {{ party.address }} | {{ owner.address }} |
| Contact | {{ party.contact_name | default: "see the Main Agreement" }}{% if party.contact_email %}, {{ party.contact_email }}{% endif %} | {{ owner.privacy_email | default: owner.email }} |
| Data protection officer | as notified to the Processor | {% if owner.dpo_name %}{{ owner.dpo_name }}{% if owner.dpo_email %}, {{ owner.dpo_email }}{% endif %}{% else %}not appointed{% endif %} |
| Role | controller, or processor for its own customers | processor |

## B. Description of the processing

| Item | Description |
|---|---|
| Subject matter | {{ vars.services }} |
| Nature | {{ generated.processing.nature }} |
| Purpose | providing the Services under the Main Agreement |
| Data subjects | {{ generated.processing.data_subjects | join: ", " }}; {{ vars.other_data_subjects }} |
| Personal data | {{ generated.processing.data_categories | join: ", " }} |
| Special categories | {{ vars.special_categories }} |
| Frequency | continuous, for as long as the Services are used |
| Duration | the term of the Main Agreement, then until deletion under section 9 |

Retention during the term:

| Data | Kept for |
|---|---|
{%- for r in generated.retention %}
| {{ r.category }} | {% if r.days %}{{ r.days }} days{% else %}until deleted{% endif %} |
{%- endfor %}

## C. Competent supervisory authority

{{ vars.scc_supervisory_authority }}

<!-- pagebreak -->

# Annex II: Technical and organisational measures

{% for m in generated.toms %}
**{{ m.title }}** ({{ m.gdpr }})

{% for line in m.measures %}- {{ line }}
{% endfor %}
{% endfor %}
{% if vars.organisational_measures.size > 0 %}
**Organisational measures**

{% for line in vars.organisational_measures %}- {{ line }}
{% endfor %}
{% endif %}
For transfers to Sub-processors, the Processor requires measures that give at least the same level of protection, and assists the Controller by the means described in sections 6 to 8.

<!-- pagebreak -->

# Annex III: Sub-processors

{% assign recipients = generated.subprocessors | concat: generated.infrastructure %}
{% if recipients.size > 0 %}
| Sub-processor | Purpose | Personal data | Location |
|---|---|---|---|
{%- for s in recipients %}
| {{ s.name }}{% if s.host %} ({{ s.host }}){% endif %} | {{ s.purpose }} | {{ s.data }} | {{ s.location | default: "on request" }} |
{%- endfor %}

Each Sub-processor processes Personal Data for as long as the Processor uses it to provide the Services.
{% else %}
The Processor engages no Sub-processors at the date of this DPA.
{% endif %}
{% if vars.include_scc %}

<!-- pagebreak -->

# Annex IV: Standard Contractual Clauses

1\. **Incorporation.** The "**Standard Contractual Clauses**" are the clauses in the Annex to Commission Implementing Decision (EU) 2021/914 of 4 June 2021. They are incorporated by reference and apply to transfers of Personal Data from the Controller (data exporter) to the Processor (data importer) in a third country without an adequacy decision. **Module Two** (controller to processor) applies where the Controller is a controller; **Module Three** (processor to processor) applies where it is a processor for another controller. Signing this DPA counts as signing the Standard Contractual Clauses and their annexes.

2\. **Selections.** For both modules:

| Clause | Selection |
|---|---|
| Clause 7 (docking clause) | applies |
| Clause 9(a) (sub-processors) | Option 2, general written authorisation, with at least {{ vars.subprocessor_notice_days }} days' notice |
| Clause 11(a) (redress) | the optional wording does not apply |
| Clause 13 and Annex I.C (supervision) | {{ vars.scc_supervisory_authority }} |
| Clause 17 (governing law) | Option 1, the law of {{ vars.scc_member_state }} |
| Clause 18(b) (courts) | the courts of {{ vars.scc_member_state }} |

3\. **Annexes.** Annex I.A and I.B of the Standard Contractual Clauses are completed by Annex I of this DPA, their Annex II by Annex II, and their Annex III by Annex III. The audits of Clause 8.9 are carried out as described in section 10, and the certification of deletion of Clause 8.5 and Clause 16(d) is given on request.

4\. **No change of the clauses.** Nothing in this DPA or the Main Agreement is meant to modify or contradict the Standard Contractual Clauses or to reduce the rights of data subjects under them.
{% if vars.include_uk %}

## UK Addendum

For transfers subject to the UK GDPR, the parties enter into the International Data Transfer Addendum to the EU Commission Standard Contractual Clauses, version B1.0, issued by the Information Commissioner under section 119A of the Data Protection Act 2018 and in force from 21 March 2022 (the "**UK Addendum**"):

| Table | Completed by |
|---|---|
| 1: Parties | the parties, contacts and signatures of this DPA and Annex I.A; the start date is the date this DPA applies from |
| 2: Selected SCCs, modules and clauses | the Approved EU SCCs with the modules and selections of this Annex IV |
| 3: Appendix information | Annex I (parties, description of transfer), Annex II (measures) and Annex III (Sub-processors) of this DPA |
| 4: Ending the Addendum when the Approved Addendum changes | neither party |

Part 2 of the UK Addendum is the Mandatory Clauses of the Approved Addendum, being the template Addendum B.1.0 issued by the ICO and laid before Parliament in accordance with s119A of the Data Protection Act 2018 on 2 February 2022, as it is revised under Section 18 of those Mandatory Clauses.
{% endif %}
{% if vars.include_swiss %}

## Switzerland

For transfers subject to the FADP, the Standard Contractual Clauses apply under Article 16(2)(d) FADP with these adaptations:

- the competent supervisory authority under Clause 13 is the Swiss Federal Data Protection and Information Commissioner (FDPIC), alongside the authority named above where the GDPR also applies;
- references to the GDPR are read as references to the FADP as far as the transfer is subject to it;
- the term "Member State" does not exclude data subjects in Switzerland from enforcing their rights at their place of habitual residence (Clause 18(c)).
{% endif %}
{% endif %}
