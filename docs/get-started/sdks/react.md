# React (`@ket/react`)

React bindings for the [browser SDK](browser.md): a provider, hooks for flags, identity and computed values, and
an error boundary. It needs React 18.2 or later and is safe in server rendering.

```sh
npm i @ket/js @ket/react
```

```tsx
import { KetFeature, KetProvider } from "@ket/react";

export function App() {
  return (
    <KetProvider apiKey="ket_pk_…" options={{ host: "https://ket.example.com" }}>
      <KetFeature flag="new-checkout" fallback={<p>Old checkout</p>}>
        <p>New checkout</p>
      </KetFeature>
    </KetProvider>
  );
}
```

## Hooks

```tsx
import { useFlag, useFlagsReady, useKet, useKetIdentify } from "@ket/react";

export function Checkout({ userId }: { userId: string | null }) {
  useKetIdentify(userId); // identify on sign-in, reset on sign-out (null)
  const ket = useKet();
  const ready = useFlagsReady();
  const newCheckout = useFlag("new-checkout", false);
  const size = useFlag("button-size", "medium");

  if (!ready) return null;
  return (
    <button type="button" data-size={size} onClick={() => ket.track("checkout_clicked", { newCheckout })}>
      Pay
    </button>
  );
}
```

- `useFlag(key, default)` re-renders when the flag changes and logs the exposure after commit. `useFlagInt`,
  `useFlagEnum` and `useFlagPayload` add the typed checks; `useFlags()` reads every flag without exposures.
- `useKetPageview(path)` records page views for routers the autocapture does not follow.
- `useComputed(key)` subscribes to a computed value.

## Errors

```tsx
import { KetErrorBoundary } from "@ket/react";

export function Page() {
  return (
    <KetErrorBoundary fallback={<p>Something went wrong.</p>}>
      <p>Content</p>
    </KetErrorBoundary>
  );
}
```

The boundary reports render errors as handled crashes. For uncaught errors in a React 19 root, pass
`ketRootErrorHandlers(ket)` as the options of `createRoot`.

## Server rendering

On the server the provider reads flags only from `options.bootstrap`, so the first render and hydration agree and
nothing is sent. With Next.js, [`@ket/next`](nextjs.md) fills `bootstrap` for you.

More in the [package README](../../../packages/sdk-react/README.md): the AI message hooks, the feedback button and
the in-app message host.
