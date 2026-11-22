# Sends python-exception and python-message to SENTRY_DSN (set by ../record.mjs --family python or
# ../smoke.mjs --sdk python); prints one `event_id=<hex>` line per event for the smoke.
import os

import sentry_sdk

sentry_sdk.init(
    dsn=os.environ["SENTRY_DSN"],
    release="app@1.2.3",
    environment="staging",
    server_name="recorder",  # keep the recording machine's hostname out of the fixtures
)
sentry_sdk.set_user({"id": "u_123", "email": "a@example.com", "ip_address": "10.0.0.1"})
sentry_sdk.set_tag("region", "eu-west")
sentry_sdk.set_extra("cart_size", 3)
sentry_sdk.add_breadcrumb(category="auth", message="user signed in", level="info")
sentry_sdk.add_breadcrumb(type="http", category="http", data={"method": "GET", "url": "/api/cart"})

try:
    try:
        raise ConnectionError("database connection refused")
    except ConnectionError as a:
        raise RuntimeError("failed to load dashboard") from a
except RuntimeError as b:
    print(f"event_id={sentry_sdk.capture_exception(b)}")
sentry_sdk.flush()

print(f"event_id={sentry_sdk.capture_message('hello', level='warning')}")
sentry_sdk.flush()
