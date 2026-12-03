// @ket/ui/feedback: the framework-free feedback widget (06 §3.1) and its parts.
export {
  derive,
  type Look,
  lookCss,
  lookStrings,
  mergeLook,
  type Tokens,
  type TriggerLook,
} from "../look.ts";
export { type Annotator, annotate, type Shape, type Tool } from "./annotate.ts";
export { BUNDLES, kindLabel, type Strings, strings } from "./i18n.ts";
export {
  BLOCK,
  captureElement,
  captureScreenshot,
  MASK,
  MAX_BYTES,
  MAX_WIDTH,
  markRedactions,
  redactClone,
  type ScreenshotOptions,
} from "./screenshot.ts";
export {
  DEFAULT_CONFIG,
  DEFAULT_SENTIMENT_OPTIONS,
  type FeedbackClient,
  type FeedbackConfig,
  FeedbackError,
  type FeedbackInput,
  type FeedbackLinks,
  type FeedbackResult,
  type SentimentOption,
} from "./types.ts";
export {
  createFeedbackWidget,
  type FeedbackWidget,
  iconOf,
  type OpenOptions,
  type WidgetOptions,
} from "./widget.ts";
