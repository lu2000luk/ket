# AI satisfaction estimation

Ket predicts, for each assistant message the AI proxy serves, whether its user would give positive feedback, before
they give any. Estimates rank conversations, feed dashboards and experiments, and pre-fill the feedback widget. They
are a ranking signal, not ground truth: few users click thumbs, and the ones who do are unusually happy or unhappy.
Plan reference: `docs/plan/04-ai-proxy.md` §13.

## What is measured

Every proxied request in a conversation has a message id (`ket-message-id` response header, `msg_…`). Signals for that
message come from three places:

| Source | Signals |
|---|---|
| Server, at the response | `finish_reason` length or content filter, client abort, time to first token over twice the target's average |
| Server, at the next request of the conversation | regenerate (same messages again), edit (same length, different last user message), rephrase (trigram similarity ≥ 0.6 with the previous user message), negative words ("no", "wrong", "still", "doesn't work", …), thanks ("thanks", "perfect", "great", …), a quick negative follow-up (< 20 s) |
| SDK (`$ai_interaction` events) | copy, share, regenerate, edit, stop, abandon, dwell (visible time ≥ half the reading time of the answer) |
| Optional LLM judge | 1..5 rating of (prompt, answer, next user message) by alias `ket.judge` |

Thumbs, ratings and sentiment choices are labels: they train and evaluate the model and never feed the score.

Only numbers are stored (`ai_satisfaction_estimates.features`). Message text is read on the request path of the next
request (at most 1 KB per message) and, when the judge is on, held in memory for the judge call.

## Capturing SDK signals

```ts
import { init } from "@ket/js";
import { message } from "@ket/js/ai";

declare const messageId: string, conversationId: string, element: HTMLElement;
const ket = init("ket_pk_…", { host: "https://ket.example.com" });
const m = message(ket, { messageId, conversationId });
m.streamEnded();
const dispose = m.observe(element); // copy, dwell and abandon, automatically
m.regenerated(); // or edited(), stopped(), shared(), copied({ chars })
```

React: `useAIMessage({ messageId, conversationId })` returns a `ref` for the message element plus the signal
functions, and `<KetAIMessage>` wraps a `<div>`.

## The estimate stages

1. **provisional**: written when the response completes, from the server signals only.
2. **final**: when the window closes, at the next user message of the conversation (the job runs 10 s later so
   SDK events sent just before are queryable) or 10 minutes after the response.
3. **updated**: signals that arrive after the final estimate (a late copy, a thumbs) re-estimate it, at most 3 times.

Each estimate has `score` (probability of positive feedback, 0..1), `predicted_value` (the configured sentiment option
whose score is nearest), `predicted_rating` (`round(1 + 4 × score)`), `confidence` and `top_factors`. Confidence is
`(1 − 0.5^k) × (1 − H(score))`, where `k` counts the informative signals present and `H` is the binary entropy: a
message with no signals, or with signals that disagree, stays low. Final and updated estimates run the script hook
`ai.satisfactionEstimated`.

## Models

### heuristic-1

A logistic function over hand-set weights. Every project starts with it.

| Input | Weight | Input | Weight |
|---|---|---|---|
| bias | +1.0 | regenerate | −2.0 |
| copy | +1.2 | edit | −1.4 |
| share | +1.0 | stop | −1.2 |
| dwell | +0.5 | client abort | −0.8 |
| thanks | +1.8 | abandon | −0.5 |
| judge `(r − 3) / 2` | +2.0 | rephrase | −1.2 |
| slow first token | −0.3 | negative words | −1.6 |
| finish length | −0.7 | quick negative follow-up | −0.6 |
| finish content filter | −1.5 | ended without a reply | 0 |

### Learned model

Every night (03:17 UTC) each project with enough labels trains an L2-regularized logistic regression on the same
inputs: labels of the last 90 days, the last 14 days held out. Labels are binarised at score 0.5, so changing the
sentiment option set does not invalidate history; judge ratings count as weak labels (weight 0.3). Training needs 500
labels with 50 per class. The new version is promoted only if its holdout AUC is at least the current version's minus
0.01 and its expected calibration error is at most 0.05; otherwise the current version stays and the version row says
why (`gate`).

Every night (03:47 UTC) the version in use is evaluated on the last 14 days: AUC-ROC, Brier score, ECE (10 bins),
Spearman ρ of the 1..5 ratings, coverage (share with confidence ≥ the threshold) and precision of negative flags.
The history is kept per version (90 entries).

## Settings and Ops

| Op | What |
|---|---|
| `ai_satisfaction.get_estimates` | estimates by message ids, conversation, stage or time (secret key or member) |
| `ai_satisfaction.summary` | per alias / model / day / stage / version: count, mean score, labels, rating distribution, copy / regenerate / abandon rates, coverage; worst conversations |
| `ai_satisfaction.get_settings`, `ai_satisfaction.update_settings` | `enabled` (default on), `judge_sample` (default 0), `confidence_threshold` (default 0.7) |
| `ai_satisfaction.model_status` | the version in use, its weights, the last 10 versions with metrics and history |
| `ai_satisfaction.retrain`, `ai_satisfaction.evaluate` | the nightly jobs, now |

The LLM judge sends end-user content (the prompt, the answer and the next message) to the model behind `ket.judge`,
so it is off until an admin sets `judge_sample` above 0 (`ai:admin`). Requests whose log mode is `none` or `metadata`
are never judged. Unmapped, `ket.judge` uses the cheapest catalog chat model with structured output among the
environment's providers.

## The prefilled feedback widget

Estimates are never served to publishable or virtual keys. The app's backend reads them with its secret key and
passes them to the widget:

```tsx
import { AIFeedback, type SentimentOption } from "@ket/react";

// from the app backend: ai_satisfaction.get_estimates and the configured options
declare const messageId: string, conversationId: string, sentimentOptions: SentimentOption[];
declare const est: { predicted_value: string | null; predicted_rating: number; confidence: number };

<AIFeedback
  messageId={messageId}
  conversationId={conversationId}
  prediction={{ predictedValue: est.predicted_value, predictedRating: est.predicted_rating, confidence: est.confidence }}
  options={sentimentOptions} // the configured set; default negative / neutral / positive
/>;
```

The option nearest the prediction is marked (`data-predicted`) when confidence is at least `minConfidence` (0.7), and
the copy is a question ("Was this helpful?", or "Was this not helpful?" for a negative prediction). Nothing is sent
until the user picks an option, which sends one `sentiment` signal.

## Privacy

Satisfaction estimation is profiling under GDPR, not emotion recognition (it reads text and interaction, not
biometrics): list it in your notice and records of processing. `enabled: false` per environment stops it. Estimates
are kept 400 days and deleted with the user's other data on an erasure request (`user_id`).
