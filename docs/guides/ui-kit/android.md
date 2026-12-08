# Android webview host

The Kotlin SDK (`packages/sdk-kotlin`) shows custom UIs in `KetUiHost`, a transparent view with a `WebView`. It
loads the **same compiled chunks** as the web from `/u/v1/`, so one source serves both. Items opt in with
`ui.json` `"platforms": ["web", "android"]` (the default is `["web"]`, since a webview is heavier than native views).
Android clients ask with `ui_platform: "android"` and get only the items whose `platforms` include it.

```kotlin
val host = KetUiHost(activity, ket)          // transparent, fills its parent: add it over your content
root.addView(host)
host.showConsentBanner(fallback = { showOwnBanner() })    // grantAll / denyAll / save record the decision
thread { ket.ui.checkSurvey()?.let { s -> host.post { host.showSurvey(s) } } }  // answers go out as ket.feedback
host.show("in_app:welcome", UiShowOptions(props = mapOf("message" to msg), actions = mapOf("click" to UiAction { args -> open(args[0]); null })))
ket.ui.prefetch("survey")                     // download a UI's files ahead of its show
```

- Every file is checked against the sha256 in its name and its SRI on download and on every cache read, and cached
  on disk by hash (`cacheDir/ket-ui`); a bad entry is deleted. Descriptors are cached per identity, so a UI shown
  once shows offline.
- The host page is a local shell (`ket-ui/shell.html`) under `<host>/u/v1/<pk>/`; every other request is refused
  and links open in the browser.
- Props and actions go over a `@JavascriptInterface` bridge. The UI gets the env's look tokens (the web `derive`,
  ported to Kotlin), its strings, and `env.platform = "android"`, dark mode, font scale (also the WebView text
  zoom), reduced motion and `mobile` or `tablet` from the system.
- Default actions: the consent banner records the decision (source `banner`); the survey keeps `answer`, `next`,
  `back` state and `submit` sends a `ket.feedback` item (source `survey`); the feedback widget and crash dialog
  submit feedback. Your `actions` add to or replace them.
- A UI that is not bound for Android, fails to load, fails a check or does not mount within 3 s runs your
  `fallback`. Events are the web's `$ui_*` events.
- Survey kits are not loaded by the host: an Android survey template renders its own inputs.

Write UIs that work in both: read `env.platform` and `env.device`, avoid hover-only interactions, and keep touch
targets at least 24 px.
