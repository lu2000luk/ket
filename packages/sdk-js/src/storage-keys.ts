/**
 * What the browser SDK stores on a device, for a cookie policy or a consent banner of your own. The same list as
 * `server/priv/legal/sdk-storage.json`, which the cookie policy of `legal_documents` prints: change both.
 */
export interface StorageKey {
  /** `*` stands for an identifier of the site (a hash of the key and the host). */
  name: string;
  type: "cookie" | "localStorage" | "sessionStorage" | "IndexedDB";
  purpose: string;
  lifetime: string;
  /** Works without consent: it keeps a choice of the visitor. */
  necessary: boolean;
  /** Only stored with this `init` option. */
  option?: string;
}

/** Nothing of it is stored with `cookieless: true`. */
export const STORAGE_KEYS: readonly StorageKey[] = [
  {
    name: "ket:*:s",
    type: "localStorage",
    purpose: "remembers this browser with a random id, the signed-in user and the privacy choice",
    lifetime: "until deleted",
    necessary: false,
  },
  {
    name: "ket:*:ses",
    type: "sessionStorage",
    purpose: "groups what happens in one visit",
    lifetime: "until the tab is closed",
    necessary: false,
  },
  {
    name: "ket_ses_*",
    type: "cookie",
    purpose: "continues a visit in another tab",
    lifetime: "1 day",
    necessary: false,
  },
  {
    name: "ket-*",
    type: "IndexedDB",
    purpose: "holds measurements until they are sent (localStorage where there is no IndexedDB)",
    lifetime: "until sent, 7 days at most",
    necessary: false,
  },
  {
    name: "ket:*:flags",
    type: "localStorage",
    purpose: "shows the same features while the current settings load",
    lifetime: "until deleted",
    necessary: false,
  },
  {
    name: "ket:*:crashes",
    type: "localStorage",
    purpose: "keeps an error report until it is sent",
    lifetime: "until sent",
    necessary: false,
  },
  {
    name: "ket_iam_dismissed",
    type: "localStorage",
    purpose: "remembers which messages were closed",
    lifetime: "until deleted",
    necessary: true,
  },
  {
    name: "ket_consent_*",
    type: "cookie",
    purpose: "remembers the privacy choice",
    lifetime: "1 year",
    necessary: true,
    option: 'persistence: "cookie"',
  },
  {
    name: "ket_aid",
    type: "cookie",
    purpose:
      "tells the site's server which random id the browser has, so both show the same features",
    lifetime: "1 year",
    necessary: false,
    option: "anonymousIdCookie",
  },
];
