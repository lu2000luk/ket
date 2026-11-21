# @ket/react

React bindings for `@ket/js` (roadmap #39): `<KetProvider>`, `useKet`, `useFlag`, `useFlagPayload`, `<KetFeature>` and `<KetErrorBoundary>`.

```tsx
<KetProvider apiKey="ket_pk_…" options={{ host: "https://ket.example.com", bootstrap }}>
  <KetFeature flag="new-checkout" fallback={<OldCheckout />}><NewCheckout /></KetFeature>
</KetProvider>
```

Reading a flag in a component logs its exposure after commit. On the server (no `window`) the provider gives hooks a stub that reads the `bootstrap.flags` payload, so SSR and hydration agree and nothing is sent. `<KetErrorBoundary>` renders its fallback and reports through `ket.captureException` when the SDK has one (crash plan).
