// The people of an envelope while it is written (22 §14.1): who signs, in the order they are asked, and how they and
// their boxes go to `legal_envelopes.create` and `.update`.
import type { Envelope, PlacedField } from "@/lib/legal";

export interface EditSigner {
  /** of this page until it is saved, then the server's */
  id: string;
  role: "party" | "owner" | "witness" | "cc";
  /** a member signs in the dashboard, everybody else by email */
  member_id: string | null;
  name: string;
  email: string;
  title: string;
  /** the member's stored signature, without asking them */
  auto: boolean;
  /** "" follows the settings */
  verification: "" | "link_and_code" | "link";
  access_code: string;
  /** the saved one has a code, which the server never shows again */
  had_code: boolean;
}

let made = 0;
export const newSigner = (p: Partial<EditSigner> = {}): EditSigner => ({
  id: `new-${++made}`,
  role: "party",
  member_id: null,
  name: "",
  email: "",
  title: "",
  auto: false,
  verification: "",
  access_code: "",
  had_code: false,
  ...p,
});

/** The order the server gives them: who signs by themselves after the others, copies last. */
export const signerOrder = <S extends Pick<EditSigner, "role" | "auto">>(signers: S[]): S[] => {
  const rank = (s: S) => (s.role === "cc" ? 2 : s.auto ? 1 : 0);
  return signers
    .map((s, i) => ({ s, i }))
    .sort((a, b) => rank(a.s) - rank(b.s) || a.i - b.i)
    .map(({ s }) => s);
};

export const signersInput = (signers: EditSigner[]) =>
  signers.map((s) => ({
    role: s.role,
    ...(s.member_id && s.role !== "cc"
      ? { member_id: s.member_id, ...(s.name.trim() && { name: s.name.trim() }) }
      : { name: s.name.trim(), email: s.email.trim() }),
    ...(s.title.trim() && { title: s.title.trim() }),
    ...(s.auto && { auto: true }),
    ...(!s.member_id && s.role !== "cc" && s.verification && { verification: s.verification }),
    ...(!s.member_id &&
      s.role !== "cc" &&
      s.access_code.trim() && { access_code: s.access_code.trim() }),
  }));

/** The boxes with their signer as its place in the server's order; those of a removed signer or a copy are dropped. */
export function fieldsInput(fields: PlacedField[], signers: EditSigner[]) {
  const order = signerOrder(signers);
  return fields.flatMap(({ key: _, signer, label, ...f }) => {
    const n = order.findIndex((s) => s.id === signer);
    if (n < 0 || order[n].role === "cc") return [];
    return [
      {
        ...f,
        signer: n + 1,
        ...(f.kind === "text" && { label: label?.trim() ?? "" }),
      },
    ];
  });
}

export const signersOf = (e: Envelope): EditSigner[] =>
  [...e.signers]
    .sort((a, b) => a.position - b.position)
    .map((s) => ({
      id: s.id,
      role: s.role,
      member_id: s.member_id,
      name: s.name ?? "",
      email: s.email ?? "",
      title: s.title ?? "",
      auto: s.auto,
      verification:
        s.verification === "link" || s.verification === "link_and_code" ? s.verification : "",
      access_code: "",
      had_code: s.access_code,
    }));

const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

export type SignerProblem = "name" | "email" | "code" | "code_again";
/** What still keeps `s` from being saved; `changed`: the signers are sent again, and codes go with them. */
export function signerProblem(s: EditSigner, changed: boolean): SignerProblem | null {
  if (s.member_id && s.role !== "cc") return null;
  if (!s.name.trim()) return "name";
  if (!EMAIL.test(s.email.trim())) return "email";
  const code = s.access_code.trim();
  if (code && (code.length < 4 || code.length > 64)) return "code";
  if (!code && s.had_code && changed) return "code_again";
  return null;
}
