// `@ket/ui/consent-banner`: importing it registers <ket-consent-banner> (a lazy chunk: import it when
// `ket.consent.needsPrompt` is true, or always for the persistent "Privacy settings" button).
import { define } from "./element.ts";

export { type ConsentLike, define, KetConsentBanner, TEXTS, texts } from "./element.ts";

define();
