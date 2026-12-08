# Preview on your site

See a UI version on your real page before you bind or deploy it, without affecting anyone else.

1. Create a link: ui_kit.preview_link (`ui:write`, `POST /api/v1/environments/<env_id>/ui-kit/preview-links`)
   with `{item, version?, variant?, ttl_minutes?}`. The version defaults to the one the env runs, else the item's
   newest; the link lives 24 h by default (1 to 1440 minutes). The answer holds the `uip_…` token, the query
   `param` and a `bookmarklet`.
2. Open your page with `?ket_ui_preview=uip_…`, or run the bookmarklet on any page that already runs the SDK with
   `ui` enabled.

The SDK keeps the token for the tab (sessionStorage), shows that version in its slot, ignoring eligibility and
caps, and sends no `$ui_*` events. A small pill offers Replay and Close. The server checks the token whenever the
SDK asks for descriptors or props: an expired or revoked link shows nothing.

ui_kit.preview_links lists the live links; ui_kit.revoke_preview_link deletes one. Creating and revoking are
audited.

## Previews in the dashboard

ui_kit.preview_files returns descriptors for up to 10 items (the env's version, else the newest) and a one-hour
signed base path that serves the project's compiled files. The survey editor's preview uses it to render a survey
with its template and kit; ui_kit.compile compiles unsaved files and returns the build and diagnostics.
