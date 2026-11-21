# @ket/react

React bindings for `@ket/js` (roadmap #39): `<KetProvider>`, `useKet`, `useFlag`, `useFlagInt`, `useFlagEnum`, `useFlagPayload`, `<KetFeature>`, `<KetErrorBoundary>`, `useAIMessage` and `<KetAIMessage>`.

```tsx
<KetProvider apiKey="ket_pk_…" options={{ host: "https://ket.example.com", bootstrap }}>
  <KetFeature flag="new-checkout" fallback={<OldCheckout />}><NewCheckout /></KetFeature>
</KetProvider>
```

Reading a flag in a component logs its exposure after commit. On the server (no `window`) the provider gives hooks a stub that reads the `bootstrap.flags` payload, so SSR and hydration agree and nothing is sent. Hydration always reads that same `bootstrap` (from `options`; pass `options` next to `client` when you hydrate), and the client's own values take over right after. `<KetErrorBoundary>` renders its fallback and reports through `ket.captureException` when the SDK has one (crash plan).

AI interaction capture (04 §13.2, see `@ket/js` README "AI interaction capture"): `useAIMessage({ messageId, conversationId })` returns `{ ref, thumbs, rate, regenerated, edited, stopped }`; put `ref` on the message element to capture copy, dwell and abandon (on unmount). `<KetAIMessage messageId conversationId>` is a `<div>` that does the same for its children.

```tsx
function Answer({ id, cnv, text }) {
  const ai = useAIMessage({ messageId: id, conversationId: cnv });
  return <div ref={ai.ref}>{text}<button onClick={() => ai.thumbs("up")}>👍</button></div>;
}
```
