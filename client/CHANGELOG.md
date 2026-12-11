# Changelog

Versions follow [Semantic Versioning](https://semver.org). While the version carries a `-beta` suffix,
configuration options and the wire format may change from one beta to the next.

## 0.1.0-beta.1

First public beta.

- A `:logger` handler that queues each line and sends batches to a low_telemetry collector over HTTPS:
  every second, or sooner once 500 lines have gathered.
- Masks emails, Chilean RUTs, bearer tokens, JWTs, `password=`-style pairs and card numbers before anything
  leaves the app. More patterns can be added with `redact:`.
- Holds up to 10 000 lines while the collector is away; past that it drops and counts.
- Off unless both `url` and `token` are configured.
- A client that keeps crashing stops itself and leaves the app running.
