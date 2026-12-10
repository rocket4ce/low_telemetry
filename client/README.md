# low_telemetry_client

*[Español](README_es.md)*

Sends a Phoenix app's logs to the low_telemetry collector. It is a `:logger` handler: the app keeps using `Logger` as always.

## Installation

```elixir
# mix.exs
{:low_telemetry_client, git: "<url of the low_telemetry repo>", sparse: "client"}

# config/runtime.exs (production)
config :low_telemetry_client,
  url: System.get_env("LT_URL"),
  token: System.get_env("LT_TOKEN"),
  metadata: [:request_id, :client_ip]
```

`LT_URL` is `https://logs.<domain>/api/ingest` and `LT_TOKEN` is that app's token (a SECRET variable in App Platform).

- With neither `url` nor `token`: off, nothing is installed.
- With only one of them, or with an `http://` URL that is not local: the app does not boot. Better that than losing logs without noticing.

## What it does

- Sends only the metadata listed in `metadata` (plus `mfa`, `line` and `crash_reason`). `metadata: :all` is not accepted.
- Masks before sending: emails, Chilean RUTs, `Bearer …`, JWTs, values of `password=`, `token:`, `api_key=` and the like, and valid card numbers.
  They show up as `[REDACTED:email]`, `[REDACTED:rut]`, …
- Batches lines and sends them every second, or sooner once 500 have gathered.
- Never slows the app down: if the collector does not answer it keeps up to 10 000 lines; past that it drops and counts.
  When the collector is back it sends what it kept, and a line `low_telemetry dropped N log events`.
- Sends one last batch when the app shuts down.
- If the client itself keeps crashing, it stops and leaves a report on the console. It does not take the app down.

## Options

| Option | Default | |
|---|---|---|
| `metadata` | `[:request_id]` | Metadata keys that are sent |
| `redact` | `[]` | Extra patterns: `[account: ~r/ACC-\d+/]` |
| `host` | the node name | Value of the `host` column |
| `flush_interval_ms` | `1000` | How often it sends |
| `batch_size` | `500` | Lines per request |
| `max_buffer` | `10000` | Lines waiting before it starts dropping |
| `max_message_bytes` | `32000` | Longest message |
| `receive_timeout_ms` | `10000` | Longest wait for the collector's answer |

To keep a line from being sent: `Logger.info("…", low_telemetry_skip: true)`.
