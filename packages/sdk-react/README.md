# @ket/react

React bindings for `@ket/js` (roadmap #39): `<KetProvider>`, `useKet`, `useFlag`, `useFlagInt`, `useFlagEnum`, `useFlagPayload`, `useFlags`, `useFlagsReady`, `<KetFeature>`, `useKetIdentify`, `useKetPageview`, `useComputed`, `<KetErrorBoundary>`, `ketRootErrorHandlers`, `useAIMessage` and `<KetAIMessage>`.

```tsx
<KetProvider apiKey="ket_pk_…" options={{ host: "https://ket.example.com", bootstrap }}>
  <KetFeature flag="new-checkout" fallback={<OldCheckout />}><NewCheckout /></KetFeature>
</KetProvider>
```

- `useFlags()`: every flag's details, live, without exposures. `useFlagsReady()`: false until the first values (true from the first render when `bootstrap.flags` is set, on the server too).
- `<KetFeature flag variant? fallback? loading?>`: children when the flag is on (or on `variant`), else `fallback`; `loading` is shown until the first values. It reads one flag per render (no scan of all flags).
- `useKetIdentify(appUserId, { set, setOnce, userToken })`: `identify` when the id is set or changes, `reset()` when it goes from a user to `null` (logout); `undefined` means not known yet.
- `useKetPageview(path, props?)`: one `$pageview` per path, for routers without autocapture.
- `useComputed(key, { user? })`: a computed value, null on the server and until the first value, then live from `/c/v1/stream` (or polling).
- Crashes: `<KetErrorBoundary>` reports caught render errors with `ket.captureException` (handled, `extra.$component_stack`). For React 19 roots, `createRoot(el, ketRootErrorHandlers(ket))` reports uncaught errors as unhandled and boundary-caught ones as handled (the crash client drops a repeat of the same error within 5 s, so a `<KetErrorBoundary>` under such a root reports once).

Reading a flag in a component logs its exposure after commit. On the server (no `window`) the provider gives hooks a stub that reads the `bootstrap.flags` payload, so SSR and hydration agree and nothing is sent. Hydration always reads that same `bootstrap` (from `options`; pass `options` next to `client` when you hydrate), and the client's own values take over right after. `bootstrap` can be the blob of the server client's `ket.flags.bootstrap(ctx)` (`@ket/js/node` or `/edge`, 05 §6.5): pass the same JSON to `options.bootstrap` on the server render and in the browser. Typed reads follow `@ket/js` (`TYPE_MISMATCH`, `FLAG_NOT_FOUND`; enum members from the blob's `enum`). `<KetErrorBoundary>` renders its fallback and reports through `ket.captureException`.


AI interaction capture (04 §13.2, see `@ket/js` README "AI interaction capture"): `useAIMessage({ messageId, conversationId })` returns `{ ref, thumbs, rate, regenerated, edited, stopped }`; put `ref` on the message element to capture copy, dwell and abandon (on unmount). `<KetAIMessage messageId conversationId>` is a `<div>` that does the same for its children.

```tsx
function Answer({ id, cnv, text }) {
  const ai = useAIMessage({ messageId: id, conversationId: cnv });
  return <div ref={ai.ref}>{text}<button onClick={() => ai.thumbs("up")}>👍</button></div>;
}
```

Feedback (06 §3.1, see `@ket/js` README "Feedback"): `<FeedbackButton options? openWith?>` is a button that opens its own feedback widget (`@ket/ui`, loaded on the first click, removed on unmount) sending through the provider's client; `openWith={{ mode: "crash", links: { crashId } }}` makes it the crash report dialog. `useFeedback()` returns `{ send, config, open, close, showReportDialog }` of the client (`open` shows the client's own widget).

```tsx
<FeedbackButton options={{ locale: "fr", options: ["positive", "negative"] }}>Avis</FeedbackButton>
const { showReportDialog } = useFeedback(); // in a KetErrorBoundary fallback: showReportDialog()
```
