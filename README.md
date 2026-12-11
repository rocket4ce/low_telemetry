# low_telemetry

*[Español](README_es.md)*

A self-hosted log collector for a few Phoenix apps (`shop`, `backoffice`,
`billing`). Each app sends its logs over HTTPS; the collector stores them in
encrypted SQLite files, one per app per day, and backs them up to an S3 bucket.
There is no UI: logs are queried with SQL.

> **Beta.** The client library is published on Hex as a pre-release (`low_telemetry_client 0.1.0-beta.1`) and
> the collector has not run in production yet. Options, the ingest contract and the file layout may still change
> before `0.1.0`.

## How it works

```mermaid
flowchart LR
    subgraph apps["DigitalOcean App Platform"]
        A1["shop"]
        A2["backoffice"]
        A3["billing"]
    end
    subgraph droplet["Droplet"]
        C["Caddy<br/>TLS"]
        K["collector"]
        D[("/data<br/>one encrypted .db<br/>per app per day")]
    end
    subgraph bucket["S3 bucket"]
        J["journal/<br/>new rows, every 10 s"]
        R["archive/<br/>one .db per closed day"]
    end
    A1 & A2 & A3 -- "HTTPS + token<br/>masked, in batches" --> C
    C --> K
    K --> D
    K -- "encrypted segments" --> J
    K -- "finished day" --> R
```

### The life of a log line

The app never waits for the network: the handler only masks the line and puts it in a queue.

```mermaid
sequenceDiagram
    autonumber
    participant App as App code
    participant H as Client handler
    participant S as Client sender
    participant C as Collector
    participant F as Day file
    participant B as Bucket
    App->>H: Logger.error("login failed for ana@example.cl")
    H->>H: mask: "login failed for [REDACTED:email]"
    H-->>App: returns at once
    Note over S: every second, or at 500 lines
    S->>C: POST /api/ingest (gzip, Bearer token)
    C->>C: hash the token to find the app
    C->>F: one transaction, encrypted on disk
    C-->>S: 204
    Note over C,B: within 10 seconds
    C->>B: new rows as an encrypted journal segment
```

### The life of a day's file

Each app gets a new file every day (UTC). While the day is open the file is on the droplet and its rows are copied to the bucket
every few seconds; once the day is over the whole file moves to the archive.

```mermaid
flowchart TD
    W["Logs arrive and are written<br/>to today's file"] --> J["Every 10 s: new rows go to journal/,<br/>encrypted"]
    J --> M{"Is the day over? (UTC)"}
    M -- no --> W
    M -- yes --> A["Integrity check, then the whole file<br/>is uploaded to archive/"]
    A --> V{"Does the bucket confirm<br/>size and SHA-256?"}
    V -- no --> T["Nothing is marked,<br/>tried again in a minute"] --> A
    V -- yes --> K["Marked as archived"]
    K --> D["14 days later:<br/>the local copy is deleted"]
    K --> X["7 days later:<br/>the bucket expires that day's journal"]
```

### After a lost disk

Nothing is restored by hand. More in [deploy/RESTORE.md](deploy/RESTORE.md).

```mermaid
flowchart TD
    B["The collector boots"] --> Q{"Does the bucket answer?"}
    Q -- no --> L["Starts anyway and accepts logs,<br/>archives nothing, retries every minute"] --> Q
    Q -- yes --> F{"Is there a day with a journal,<br/>not archived and not on disk?"}
    F -- no --> OK["Accepts logs"]
    F -- yes --> R["Downloads its segments, checks each one<br/>and rebuilds the file in one transaction"]
    R --> G{"Every segment intact<br/>and in order?"}
    G -- yes --> OK
    G -- no --> P["The file stays pending: not archived,<br/>retried at every boot, error in the log"] --> OK
```

## What is in the repo

| Folder | What it is |
|---|---|
| `collector/` | The collector: Bandit + Plug + SQLCipher. No Phoenix, no Ecto. [README](collector/README.md) |
| `client/` | The library added to each app (`low_telemetry_client`). [README](client/README.md) |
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

```mermaid
flowchart LR
    M["Master key k1<br/>LT_KEYS"] -- "HKDF: lt/db/v1/shop/2026-12-10" --> D["Key of that day's file"]
    M -- "HKDF: lt/journal/v1/shop/2026-12-10" --> J["Key of that day's journal"]
    D --> F[("2026-12-10.k1.db<br/>SQLCipher")]
    J --> S["Journal segments<br/>AES-256-GCM"]
    T["App token"] -- "SHA-256" --> H["LT_TOKEN_HASHES<br/>all the collector keeps"]
```

> **Without `LT_KEYS` there are no logs.** GitHub does not let you read a secret back. Keep an offline copy of `LT_KEYS`
> (a password manager) from the day you generate it.

## Adding the client to an app

```elixir
# mix.exs — a beta: Hex only resolves a pre-release when the requirement names it
{:low_telemetry_client, "~> 0.1.0-beta.1"}

# config/runtime.exs, inside the production block
config :low_telemetry_client,
  url: System.get_env("LT_URL"),      # https://logs.<domain>/api/ingest
  token: System.get_env("LT_TOKEN"),  # a SECRET variable in App Platform
  metadata: [:request_id, :client_ip]
```

With neither `LT_URL` nor `LT_TOKEN` the client does nothing, which is how development and test run. The app's console output does not change.
Masking rules, options and more examples are in [client/README.md](client/README.md).

## Querying

Each file has a `logs` table and a full-text index over the messages:

| Column | |
|---|---|
| `id` | Grows in arrival order |
| `ts` | When the app logged it, in microseconds since 1970 (UTC) |
| `received_at` | When the collector got it, same unit |
| `level` | `debug` `info` `notice` `warning` `error` `critical` `alert` `emergency` |
| `host`, `source`, `request_id` | Text |
| `message` | The line, already masked |
| `meta` | JSON: `client_ip`, `mfa`, `line`, `crash_reason` and whatever else the app allows |

A log's file is chosen by the time (UTC) it reached the collector: when looking for something close to midnight, check the next day too.

### Where to run a query

**The day in progress, and the days still on the droplet** (14 by default). On the droplet, in `/opt/low_telemetry`, this helper saves the quoting:

```sh
q() { docker compose exec collector bin/collector rpc "Collector.Query.run(~s[$1], ~s[$2])"; }

q shop "SELECT level, count(*) AS lines FROM logs GROUP BY level ORDER BY lines DESC"
```

```
-- shop 2026-12-10 (key k1): 4 rows
level | lines
info | 5
error | 3
warning | 2
debug | 1
```

`Collector.Query.run(app, "2026-12-09", sql)` queries another day. Files are opened read-only and at most 1000 rows are shown.

**An archived day**, from your own machine (needs `curl`, `python3` and `sqlcipher`):

```sh
export LT_KEYS=… LT_S3_BUCKET=… LT_S3_HOST=… LT_S3_REGION=… LT_S3_ACCESS_KEY_ID=… LT_S3_SECRET_ACCESS_KEY=…
scripts/lt-query shop 2026-12-09 "SELECT level, count(*) FROM logs GROUP BY level"
scripts/lt-query shop 2026-12-09        # a sqlcipher shell
```

The file is downloaded encrypted into a private temporary directory and decrypted only in memory.

### Simple examples

```sql
-- The last lines
SELECT datetime(ts / 1000000, 'unixepoch') AS at, level, message FROM logs ORDER BY id DESC LIMIT 20;

-- Only what went wrong
SELECT datetime(ts / 1000000, 'unixepoch') AS at, level, message FROM logs
WHERE level IN ('error', 'critical', 'alert', 'emergency') ORDER BY id;

-- How much of each level
SELECT level, count(*) AS lines FROM logs GROUP BY level ORDER BY lines DESC;

-- Everything one request logged
SELECT level, message FROM logs WHERE request_id = 'F_x2' ORDER BY id;
```

The last one prints:

```
-- shop 2026-12-10 (key k1): 3 rows
level | message
info | POST /api/quotes
error | quote service timeout after 5000ms
info | Sent 504 in 5003ms
```

Times are UTC. For Chilean time add the offset: `datetime(ts / 1000000, 'unixepoch', '-3 hours')` (`-4 hours` in winter).

### Advanced examples

```sql
-- Full text: a word
SELECT logs.level, logs.message FROM logs_fts JOIN logs ON logs.id = logs_fts.rowid
WHERE logs_fts MATCH 'timeout' ORDER BY logs.id;

-- Full text: an exact phrase, or any word starting with "time"
SELECT logs.message FROM logs_fts JOIN logs ON logs.id = logs_fts.rowid
WHERE logs_fts MATCH '"connection refused" OR time*' ORDER BY logs.id;

-- Full text: one word without another
SELECT logs.message FROM logs_fts JOIN logs ON logs.id = logs_fts.rowid
WHERE logs_fts MATCH 'sent NOT 200' ORDER BY logs.id;

-- Errors per minute
SELECT strftime('%H:%M', ts / 1000000, 'unixepoch') AS minute, count(*) AS errors FROM logs
WHERE level = 'error' GROUP BY minute ORDER BY minute;

-- Which addresses run into the most errors
SELECT meta ->> 'client_ip' AS client_ip, count(*) AS errors FROM logs
WHERE level = 'error' GROUP BY client_ip ORDER BY errors DESC LIMIT 10;

-- Where in the code the errors come from
SELECT meta ->> 'mfa' AS function, meta ->> 'line' AS line, count(*) AS errors FROM logs
WHERE level = 'error' GROUP BY function, line ORDER BY errors DESC;

-- The whole story of every request that hit an error
SELECT request_id, group_concat(message, ' / ') AS story FROM (
  SELECT request_id, message FROM logs
  WHERE request_id IN (SELECT request_id FROM logs WHERE level = 'error') ORDER BY id
) GROUP BY request_id;

-- How late lines arrive (time logged versus time received)
SELECT count(*) AS lines, round(avg(received_at - ts) / 1000.0, 1) AS avg_ms, max(received_at - ts) / 1000 AS max_ms FROM logs;

-- Did an app drop lines because its queue was full?
SELECT datetime(ts / 1000000, 'unixepoch') AS at, message FROM logs WHERE message LIKE 'low_telemetry dropped%';
```

The request stories look like this:

```
-- shop 2026-12-10 (key k1): 3 rows
request_id | story
F_x2 | POST /api/quotes / quote service timeout after 5000ms / Sent 504 in 5003ms
F_x4 | connection refused: postgres
F_x5 | quote service timeout after 5000ms
```

The same question over several archived days:

```sh
for day in 2026-12-07 2026-12-08 2026-12-09; do
  scripts/lt-query shop "$day" "SELECT '$day', count(*) FROM logs WHERE level = 'error'"
done
```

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
