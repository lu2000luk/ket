/** Every text the survey shows besides the survey's own (prompts, labels, choices). */
export interface SurveyStrings {
  next: string;
  back: string;
  submit: string;
  sending: string;
  thanks: string;
  close: string;
  dismiss: string;
  required: string;
  other: string;
  otherPlaceholder: string;
  none: string;
  answer: string;
  /** "{n}" and "{total}" are replaced. */
  progress: string;
  /** "{n}" is replaced: the accessible name of a star. */
  stars: string;
  failed: string;
  rateLimited: string;
}

const en: SurveyStrings = {
  next: "Next",
  back: "Back",
  submit: "Submit",
  sending: "Sending…",
  thanks: "Thank you for your answers!",
  close: "Close",
  dismiss: "Dismiss survey",
  required: "Please answer this question.",
  other: "Other",
  otherPlaceholder: "Please specify",
  none: "None of these",
  answer: "Your answer",
  progress: "Question {n} of {total}",
  stars: "{n} stars",
  failed: "Your answers could not be sent. Please try again.",
  rateLimited: "Too many submissions. Please try again in a minute.",
};

const de: SurveyStrings = {
  next: "Weiter",
  back: "Zurück",
  submit: "Absenden",
  sending: "Wird gesendet…",
  thanks: "Vielen Dank für Ihre Antworten!",
  close: "Schließen",
  dismiss: "Umfrage schließen",
  required: "Bitte beantworten Sie diese Frage.",
  other: "Sonstiges",
  otherPlaceholder: "Bitte angeben",
  none: "Nichts davon",
  answer: "Ihre Antwort",
  progress: "Frage {n} von {total}",
  stars: "{n} Sterne",
  failed: "Ihre Antworten konnten nicht gesendet werden. Bitte erneut versuchen.",
  rateLimited: "Zu viele Antworten. Bitte in einer Minute erneut versuchen.",
};

const fr: SurveyStrings = {
  next: "Suivant",
  back: "Retour",
  submit: "Envoyer",
  sending: "Envoi…",
  thanks: "Merci pour vos réponses !",
  close: "Fermer",
  dismiss: "Fermer le questionnaire",
  required: "Veuillez répondre à cette question.",
  other: "Autre",
  otherPlaceholder: "Veuillez préciser",
  none: "Aucune de ces réponses",
  answer: "Votre réponse",
  progress: "Question {n} sur {total}",
  stars: "{n} étoiles",
  failed: "Vos réponses n’ont pas pu être envoyées. Veuillez réessayer.",
  rateLimited: "Trop d’envois. Veuillez réessayer dans une minute.",
};

const es: SurveyStrings = {
  next: "Siguiente",
  back: "Atrás",
  submit: "Enviar",
  sending: "Enviando…",
  thanks: "¡Gracias por tus respuestas!",
  close: "Cerrar",
  dismiss: "Cerrar encuesta",
  required: "Responde a esta pregunta.",
  other: "Otro",
  otherPlaceholder: "Especifica",
  none: "Ninguna de estas",
  answer: "Tu respuesta",
  progress: "Pregunta {n} de {total}",
  stars: "{n} estrellas",
  failed: "No se pudieron enviar tus respuestas. Inténtalo de nuevo.",
  rateLimited: "Demasiados envíos. Inténtalo de nuevo en un minuto.",
};

const it: SurveyStrings = {
  next: "Avanti",
  back: "Indietro",
  submit: "Invia",
  sending: "Invio…",
  thanks: "Grazie per le tue risposte!",
  close: "Chiudi",
  dismiss: "Chiudi il sondaggio",
  required: "Rispondi a questa domanda.",
  other: "Altro",
  otherPlaceholder: "Specifica",
  none: "Nessuna di queste",
  answer: "La tua risposta",
  progress: "Domanda {n} di {total}",
  stars: "{n} stelle",
  failed: "Non è stato possibile inviare le risposte. Riprova.",
  rateLimited: "Troppi invii. Riprova tra un minuto.",
};

export const SURVEY_BUNDLES: Record<string, SurveyStrings> = { en, de, fr, es, it };

/** The bundle of `locale` (primary subtag; English when unknown) with `overrides` on top. */
export function surveyStrings(
  locale: string | undefined,
  overrides?: Partial<SurveyStrings>,
): SurveyStrings {
  return {
    ...(SURVEY_BUNDLES[(locale ?? "en").toLowerCase().split(/[-_]/)[0]] ?? en),
    ...overrides,
  };
}
