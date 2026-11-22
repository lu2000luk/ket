// @ket/js/feedback: the feedback widget of @ket/ui bound to a client (06 §3.1). The core loads this chunk for
// `ket.feedback.open()` and `ket.showReportDialog()`; import it to run more widgets or use the parts.
import { createFeedbackWidget, type FeedbackWidget, type WidgetOptions } from "@ket/ui/feedback";
import type { Ket } from "./types.ts";

export * from "@ket/ui/feedback";

/** A widget that sends through `ket.feedback` (separate from the one `ket.feedback.open()` shows). */
export const feedbackWidget = (ket: Ket, o?: WidgetOptions): FeedbackWidget =>
  createFeedbackWidget(ket.feedback, o);
