# low_telemetry_client

*[Español](README_es.md)*

Sends a Phoenix app's logs to the low_telemetry collector. It is a `:logger` handler: the app keeps using `Logger` as always.

> **Beta.** This is a pre-release (`0.1.0-beta.1`), published to be tried in real apps. Options and the format sent to the collector may still change before `0.1.0`, and each beta may need a collector of the same vintage. Hex only hands out a pre-release to those who ask for it by name, as the dependency line below does. Changes are listed in the [changelog](CHANGELOG.md).

## Installation

```elixir
# mix.exs
{:low_telemetry_client, "~> 0.1.0-beta.1"}
```

`mix.lock` pins the exact beta. Move to a newer one with `mix deps.update low_telemetry_client`.

The client needs a running low_telemetry collector to send to. The collector is not a Hex package: it is a service, deployed from [the repository](https://github.com/rocket4ce/low_telemetry).

## How it works

The handler runs inside whichever process is logging and only puts the line in a queue. A separate process does the sending, so a slow or absent collector never slows the app.

```mermaid
flowchart TD
    L["Logger.info, Logger.error, ..."] --> SK{"Marked low_telemetry_skip,<br/>or logged by the client itself?"}
    SK -- yes --> N["Not sent"]
    SK -- no --> FULL{"Queue full?<br/>10 000 lines"}
    FULL -- yes --> DR["Dropped and counted"]
    FULL -- no --> E["Keep the allowed metadata,<br/>mask, encode as JSON"]
    E --> Q[("Queue")]
    Q --> S["Sender: every second,<br/>or at 500 lines"]
    S --> P{"The collector's answer"}
    P -- "200 or 204" --> DEL["Lines leave the queue"]
    P -- "none, or 5xx" --> BO["Lines stay, tried again,<br/>waiting up to 30 s between tries"]
    BO --> S
    P -- "400, 401, 413" --> DIS["Batch discarded,<br/>error on the console"]
```

- Lines are sent every second, or sooner once 500 have gathered.
- If the collector does not answer, up to 10 000 lines wait. Past that, new events are dropped and counted; when the collector is back it gets what waited, plus a line `low_telemetry dropped N log events`.
- One last batch is sent when the app shuts down.
- If the client itself keeps crashing, it stops and leaves a report on the console. It does not take the app down.

## Simple example

```elixir
# mix.exs
{:low_telemetry_client, "~> 0.1.0-beta.1"}

# config/runtime.exs (production)
config :low_telemetry_client,
  url: System.get_env("LT_URL"),
  token: System.get_env("LT_TOKEN")
```

`LT_URL` is `https://logs.<domain>/api/ingest` and `LT_TOKEN` is that app's token (a SECRET variable in App Platform). That is all: every `Logger` call now reaches the collector, with its `request_id`.

- With neither `url` nor `token`: off, nothing is installed. That is how development and test run.
- With only one of them, or with an `http://` URL that is not local: the app does not boot. Better that than losing logs without noticing.

## What gets masked

Before a line leaves the app:

| What the app logs | What is sent |
|---|---|
| `login failed for ana@example.cl` | `login failed for [REDACTED:email]` |
| `quote for RUT 12.345.678-5 created` | `quote for RUT [REDACTED:rut] created` |
| `password=hunter2 rejected` | `password=[REDACTED:secret] rejected` |
| `paid with card 4111 1111 1111 1111` | `paid with card [REDACTED:card]` |
| `session eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.abcDEF123 expired` | `session [REDACTED:jwt] expired` |
| `order 1234567890123456 shipped` | `order 1234567890123456 shipped` |

The last row is not a card: its digits fail the card checksum, so it is left alone. The same masking applies to text values in the metadata.

## Advanced examples

### More metadata

Only the keys listed in `metadata` are sent (plus `mfa`, `line` and `crash_reason`, always). `metadata: :all` is not accepted: what is sent is decided on purpose.

```elixir
config :low_telemetry_client,
  url: System.get_env("LT_URL"),
  token: System.get_env("LT_TOKEN"),
  metadata: [:request_id, :client_ip, :user_id]

# in a plug, once per request
Logger.metadata(client_ip: conn.remote_ip, user_id: current_user.id)
```

Each key becomes a field of the `meta` column:

```sql
SELECT message FROM logs WHERE meta ->> 'user_id' = 42;
SELECT meta ->> 'client_ip' AS client_ip, count(*) FROM logs GROUP BY client_ip;
```

### Your own masking rules

```elixir
config :low_telemetry_client,
  url: System.get_env("LT_URL"),
  token: System.get_env("LT_TOKEN"),
  redact: [account: ~r/ACC-\d+/, phone: ~r/\+56 ?9 ?\d{4} ?\d{4}/]
```

| What the app logs | What is sent |
|---|---|
| `refund to ACC-99812, call +56 9 1234 5678` | `refund to [REDACTED:account], call [REDACTED:phone]` |

### Lines that must not leave the app

```elixir
Logger.debug("raw partner response: #{inspect(body)}", low_telemetry_skip: true)
```

It still shows on the console; it is not sent.

### An app that logs a lot

```elixir
config :low_telemetry_client,
  url: System.get_env("LT_URL"),
  token: System.get_env("LT_TOKEN"),
  flush_interval_ms: 500,   # send twice a second
  batch_size: 1_000,        # bigger requests
  max_buffer: 50_000        # ride out a longer outage, at the cost of memory
```

To know whether lines were ever dropped, ask the collector:

```sql
SELECT datetime(ts / 1000000, 'unixepoch') AS at, message FROM logs WHERE message LIKE 'low_telemetry dropped%';
```

## Options

| Option | Default | |
|---|---|---|
| `metadata` | `[:request_id]` | Metadata keys that are sent |
| `redact` | `[]` | Extra masking patterns, as `name: regex` |
| `host` | the node name | Value of the `host` column |
| `flush_interval_ms` | `1000` | How often it sends |
| `batch_size` | `500` | Lines per request |
| `max_buffer` | `10000` | Lines waiting before it starts dropping |
| `max_message_bytes` | `32000` | Longest message |
| `receive_timeout_ms` | `10000` | Longest wait for the collector's answer |
