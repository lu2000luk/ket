/** Every text the widget shows; `kinds` labels the built-in kinds (others show their value). */
export interface Strings {
  trigger: string;
  title: string;
  subtitle: string;
  crashTitle: string;
  crashSubtitle: string;
  kind: string;
  sentiment: string;
  message: string;
  placeholder: string;
  email: string;
  screenshot: string;
  taking: string;
  preview: string;
  annotate: string;
  remove: string;
  cancel: string;
  send: string;
  sending: string;
  thanks: string;
  close: string;
  loading: string;
  needMessage: string;
  badEmail: string;
  needConsent: string;
  shotFailed: string;
  failed: string;
  rateLimited: string;
  markup: string;
  draw: string;
  arrow: string;
  blur: string;
  undo: string;
  done: string;
  /** The "Powered by" line (look `branding`). */
  by: string;
  kinds: Record<string, string>;
}

const en: Strings = {
  trigger: "Feedback",
  title: "Send feedback",
  subtitle: "Tell us what works and what does not.",
  crashTitle: "It looks like something went wrong",
  crashSubtitle: "Our team has been notified. To help, tell us what happened.",
  kind: "Type",
  sentiment: "How do you feel about it?",
  message: "Message",
  placeholder: "What happened? What did you expect?",
  email: "Email (optional)",
  screenshot: "Include a screenshot",
  taking: "Taking a screenshot…",
  preview: "Screenshot preview",
  annotate: "Mark up",
  remove: "Remove screenshot",
  cancel: "Cancel",
  send: "Send",
  sending: "Sending…",
  thanks: "Thank you! Your feedback was sent.",
  close: "Close",
  loading: "Loading…",
  needMessage: "Please write a message.",
  badEmail: "Please enter a valid email address.",
  needConsent: "Please accept to send.",
  shotFailed: "The screenshot could not be taken.",
  failed: "Your feedback could not be sent. Please try again.",
  rateLimited: "Too many messages. Please try again later.",
  markup: "Mark up the screenshot",
  draw: "Draw",
  arrow: "Arrow",
  blur: "Blur box",
  undo: "Undo",
  done: "Done",
  by: "Powered by Ket",
  kinds: { bug: "Bug", idea: "Idea", praise: "Praise", question: "Question", other: "Other" },
};

const de: Strings = {
  trigger: "Feedback",
  title: "Feedback senden",
  subtitle: "Sagen Sie uns, was funktioniert und was nicht.",
  crashTitle: "Da ist etwas schiefgelaufen",
  crashSubtitle: "Unser Team wurde benachrichtigt. Beschreiben Sie bitte, was passiert ist.",
  kind: "Art",
  sentiment: "Wie finden Sie es?",
  message: "Nachricht",
  placeholder: "Was ist passiert? Was haben Sie erwartet?",
  email: "E-Mail (optional)",
  screenshot: "Screenshot anhängen",
  taking: "Screenshot wird erstellt…",
  preview: "Screenshot-Vorschau",
  annotate: "Markieren",
  remove: "Screenshot entfernen",
  cancel: "Abbrechen",
  send: "Senden",
  sending: "Wird gesendet…",
  thanks: "Danke! Ihr Feedback wurde gesendet.",
  close: "Schließen",
  loading: "Wird geladen…",
  needMessage: "Bitte schreiben Sie eine Nachricht.",
  badEmail: "Bitte geben Sie eine gültige E-Mail-Adresse ein.",
  needConsent: "Bitte stimmen Sie zu, um zu senden.",
  shotFailed: "Der Screenshot konnte nicht erstellt werden.",
  failed: "Ihr Feedback konnte nicht gesendet werden. Bitte versuchen Sie es erneut.",
  rateLimited: "Zu viele Nachrichten. Bitte versuchen Sie es später erneut.",
  markup: "Screenshot markieren",
  draw: "Zeichnen",
  arrow: "Pfeil",
  blur: "Unkenntlich machen",
  undo: "Rückgängig",
  done: "Fertig",
  by: "Bereitgestellt von Ket",
  kinds: { bug: "Fehler", idea: "Idee", praise: "Lob", question: "Frage", other: "Sonstiges" },
};

const fr: Strings = {
  trigger: "Avis",
  title: "Envoyer un avis",
  subtitle: "Dites-nous ce qui fonctionne et ce qui ne fonctionne pas.",
  crashTitle: "Un problème est survenu",
  crashSubtitle: "Notre équipe a été prévenue. Pour nous aider, décrivez ce qui s'est passé.",
  kind: "Type",
  sentiment: "Qu'en pensez-vous ?",
  message: "Message",
  placeholder: "Que s'est-il passé ? À quoi vous attendiez-vous ?",
  email: "E-mail (facultatif)",
  screenshot: "Joindre une capture d'écran",
  taking: "Capture en cours…",
  preview: "Aperçu de la capture",
  annotate: "Annoter",
  remove: "Retirer la capture",
  cancel: "Annuler",
  send: "Envoyer",
  sending: "Envoi…",
  thanks: "Merci ! Votre avis a été envoyé.",
  close: "Fermer",
  loading: "Chargement…",
  needMessage: "Veuillez écrire un message.",
  badEmail: "Veuillez saisir une adresse e-mail valide.",
  needConsent: "Veuillez accepter pour envoyer.",
  shotFailed: "La capture d'écran a échoué.",
  failed: "Votre avis n'a pas pu être envoyé. Veuillez réessayer.",
  rateLimited: "Trop de messages. Veuillez réessayer plus tard.",
  markup: "Annoter la capture",
  draw: "Dessiner",
  arrow: "Flèche",
  blur: "Flouter",
  undo: "Annuler le dernier",
  done: "Terminé",
  by: "Propulsé par Ket",
  kinds: { bug: "Bug", idea: "Idée", praise: "Compliment", question: "Question", other: "Autre" },
};

const es: Strings = {
  trigger: "Opinión",
  title: "Enviar opinión",
  subtitle: "Cuéntanos qué funciona y qué no.",
  crashTitle: "Parece que algo salió mal",
  crashSubtitle: "Nuestro equipo ha sido avisado. Para ayudarnos, cuéntanos qué pasó.",
  kind: "Tipo",
  sentiment: "¿Qué te parece?",
  message: "Mensaje",
  placeholder: "¿Qué pasó? ¿Qué esperabas?",
  email: "Correo (opcional)",
  screenshot: "Incluir una captura de pantalla",
  taking: "Tomando la captura…",
  preview: "Vista previa de la captura",
  annotate: "Marcar",
  remove: "Quitar la captura",
  cancel: "Cancelar",
  send: "Enviar",
  sending: "Enviando…",
  thanks: "¡Gracias! Tu opinión se ha enviado.",
  close: "Cerrar",
  loading: "Cargando…",
  needMessage: "Escribe un mensaje.",
  badEmail: "Introduce un correo válido.",
  needConsent: "Acepta para enviar.",
  shotFailed: "No se pudo tomar la captura.",
  failed: "No se pudo enviar tu opinión. Inténtalo de nuevo.",
  rateLimited: "Demasiados mensajes. Inténtalo más tarde.",
  markup: "Marcar la captura",
  draw: "Dibujar",
  arrow: "Flecha",
  blur: "Difuminar",
  undo: "Deshacer",
  done: "Listo",
  by: "Con la tecnología de Ket",
  kinds: { bug: "Error", idea: "Idea", praise: "Elogio", question: "Pregunta", other: "Otro" },
};

const it: Strings = {
  trigger: "Feedback",
  title: "Invia un feedback",
  subtitle: "Dicci cosa funziona e cosa no.",
  crashTitle: "Sembra che qualcosa sia andato storto",
  crashSubtitle: "Il nostro team è stato avvisato. Per aiutarci, descrivi cosa è successo.",
  kind: "Tipo",
  sentiment: "Cosa ne pensi?",
  message: "Messaggio",
  placeholder: "Cosa è successo? Cosa ti aspettavi?",
  email: "Email (facoltativa)",
  screenshot: "Includi uno screenshot",
  taking: "Screenshot in corso…",
  preview: "Anteprima dello screenshot",
  annotate: "Annota",
  remove: "Rimuovi lo screenshot",
  cancel: "Annulla",
  send: "Invia",
  sending: "Invio…",
  thanks: "Grazie! Il tuo feedback è stato inviato.",
  close: "Chiudi",
  loading: "Caricamento…",
  needMessage: "Scrivi un messaggio.",
  badEmail: "Inserisci un indirizzo email valido.",
  needConsent: "Accetta per inviare.",
  shotFailed: "Non è stato possibile fare lo screenshot.",
  failed: "Non è stato possibile inviare il feedback. Riprova.",
  rateLimited: "Troppi messaggi. Riprova più tardi.",
  markup: "Annota lo screenshot",
  draw: "Disegna",
  arrow: "Freccia",
  blur: "Sfoca",
  undo: "Annulla",
  done: "Fatto",
  by: "Offerto da Ket",
  kinds: { bug: "Bug", idea: "Idea", praise: "Complimento", question: "Domanda", other: "Altro" },
};

/** The built-in bundles, by primary language subtag. */
export const BUNDLES: Record<string, Strings> = { en, de, fr, es, it };

/** The bundle of `locale` (primary subtag; English when unknown) with `overrides` on top. */
export function strings(locale: string | undefined, overrides?: Partial<Strings>): Strings {
  const base = BUNDLES[(locale ?? "en").toLowerCase().split(/[-_]/)[0]] ?? en;
  return { ...base, ...overrides, kinds: { ...base.kinds, ...overrides?.kinds } };
}

/** A kind's label: the bundle's, else the value with `_` as spaces, capitalized. */
export const kindLabel = (s: Strings, kind: string): string =>
  s.kinds[kind] ?? kind.charAt(0).toUpperCase() + kind.slice(1).replace(/_/g, " ");
