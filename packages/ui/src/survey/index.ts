// @ket/ui/survey: the framework-free survey renderer (06 §3.5) that `@ket/js` (`ket.surveys`) and the dashboard's
// preview and "Take test survey" use.

export { SURVEY_BUNDLES, type SurveyStrings, surveyStrings } from "./i18n.ts";
export { builtinKit, type KitHandle, type KitInputProps } from "./kit.ts";
export {
  type Answer,
  type Answers,
  holds,
  type LogicRule,
  nextIndex,
  path,
  pathAnswers,
  type QuestionType,
  type SurveyClient,
  type SurveyDef,
  type SurveyQuestion,
  scaleOf,
} from "./types.ts";
export { createSurvey, type SurveyHandle, type SurveyOptions } from "./widget.ts";
