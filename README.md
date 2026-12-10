# low_telemetry

*[Español](README_es.md)*

A self-hosted log collector for a few Phoenix apps (`shop`, `backoffice`,
`billing`). Each app sends its logs over HTTPS; the collector stores them in
encrypted SQLite files, one per app per day, and backs them up to an S3 bucket.
There is no UI: logs are queried with SQL.

```
 Phoenix app (DO App Platform)
   :logger handler → masks sensitive data → batches every 1 s → HTTPS + token
                                          │
 droplet                                  ▼
   Caddy (TLS) ──▶ collector ──▶ /data/<app>/<date>.<kid>.db      SQLCipher, one file per app per day (UTC)
                       │
                       ├─ every 10 s ──▶ s3://<bucket>/journal/<app>/<date>.<kid>/…seg   new rows, AES-256-GCM
                       └─ day closed ──▶ s3://<bucket>/archive/<app>/<YYYY>/<MM>/<date>.<kid>.db
```

## What is in the repo

| Folder | What it is |
|---|---|
| `collector/` | The collector: Bandit + Plug + SQLCipher. No Phoenix, no Ecto. |
| `client/` | The library added to each app (`low_telemetry_client`). |
| `contract/` | The ingest contract and the reference lines both sides are tested against. |
| `deploy/` | Docker Compose, Caddy, and the guides [droplet-setup.md](deploy/droplet-setup.md) and [RESTORE.md](deploy/RESTORE.md). |
| `scripts/lt-query` | Opens an archived day from your own machine. |
| `.github/workflows/` | CI and the collector's deploy. |

## Security

- **In transit**: HTTPS (TLS 1.2 or newer). The client refuses to start with an `http://` URL that is not local.
- **At rest**: every `.db` is encrypted with SQLCipher. Each file's key is derived from the master key
  (HKDF-SHA256 over the app and the date), so a leaked file key exposes that one file.
- **In the bucket**: the journal is encrypted with AES-256-GCM under a different derived key; the archive is uploaded as it sits on disk, already encrypted.
  A segment that was altered, moved or reordered is refused.
- **Tokens**: one per app, 256 bits. The collector stores only its SHA-256.
- **Sensitive data**: the client masks emails, Chilean RUTs, tokens, JWTs, assignments such as `password=…` and card numbers before sending. What never leaves the app cannot leak.
- **Keys**: they live in GitHub secrets and in a `0600` file on the droplet. Never in the repo, never in a log, never in a memory dump.

> **Without `LT_KEYS` there are no logs.** GitHub does not let you read a secret back. Keep an offline copy of `LT_KEYS`
> (a password manager) from the day you generate it.

## Adding the client to an app

In `mix.exs`:

```elixir
{:low_telemetry_client, git: "<url of this repo>", sparse: "client"}
```

In `config/runtime.exs`, inside the production block:

```elixir
config :low_telemetry_client,
  url: System.get_env("LT_URL"),      # https://logs.<domain>/api/ingest
  token: System.get_env("LT_TOKEN"),  # a SECRET variable in App Platform
  metadata: [:request_id, :client_ip]
```

With neither `LT_URL` nor `LT_TOKEN` the client does nothing, which is how development and test run. The app's console output does not change.
More in [client/README.md](client/README.md).

## Querying

The day in progress, and the days still on the droplet's disk (14 by default):

```sh
ssh <droplet> 'cd /opt/low_telemetry && docker compose exec collector bin/collector rpc \
  "Collector.Query.run(\"shop\", \"SELECT ts, level, message FROM logs ORDER BY id DESC LIMIT 20\")"'
```

`Collector.Query.run(app, "2026-12-09", sql)` queries another day. Files are opened read-only and at most 1000 rows are shown.

An archived day, from your own machine (needs `curl`, `python3` and `sqlcipher`):

```sh
export LT_KEYS=… LT_S3_BUCKET=… LT_S3_HOST=… LT_S3_REGION=… LT_S3_ACCESS_KEY_ID=… LT_S3_SECRET_ACCESS_KEY=…
scripts/lt-query shop 2026-12-09 "SELECT level, count(*) FROM logs GROUP BY level"
scripts/lt-query shop 2026-12-09        # a sqlcipher shell
```

The file is downloaded encrypted into a private temporary directory and decrypted only in memory.

Each file has a `logs` table (`id`, `ts` and `received_at` in microseconds, `level`, `host`, `source`, `request_id`, `message`, `meta` as JSON)
and a full-text index:

```sql
SELECT logs.ts, logs.message FROM logs_fts JOIN logs ON logs.id = logs_fts.rowid WHERE logs_fts MATCH 'timeout';
SELECT message, meta ->> 'client_ip' FROM logs WHERE request_id = 'F_x1AbCdEf';
```

A log's file is chosen by the time (UTC) it reached the collector: when looking for something close to midnight, check the next day too.

## Development

You need Elixir 1.19 and SQLCipher (`brew install sqlcipher pkg-config`, or `libsqlcipher-dev` on Debian).

```sh
cd collector && mix deps.get && mix test
cd client && mix deps.get && mix test
```

The tests against a real S3 and those of `scripts/lt-query` run only when a test S3 server is available:

```sh
docker run -d --name lt-test-s3 -p 127.0.0.1:19000:9000 \
  -e RUSTFS_ACCESS_KEY=lt-test-access -e RUSTFS_SECRET_KEY=lt-test-secret-key rustfs/rustfs:latest
# create the lt-test bucket once, then:
LT_TEST_S3_HOST=127.0.0.1 LT_TEST_S3_PORT=19000 LT_TEST_S3_BUCKET=lt-test \
LT_TEST_S3_ACCESS_KEY_ID=lt-test-access LT_TEST_S3_SECRET_ACCESS_KEY=lt-test-secret-key mix test
```

CI runs, on both projects: formatting, compilation without warnings, strict Credo, Dialyzer, dependency audit and tests.

## Operations

- Setting up the droplet and the first deploy: [deploy/droplet-setup.md](deploy/droplet-setup.md).
- Lost disk, keys, rotation and revocation: [deploy/RESTORE.md](deploy/RESTORE.md).
