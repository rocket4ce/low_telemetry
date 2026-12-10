# collector

*[Español](README_es.md)*

The service that receives the logs. Its HTTP contract is in [../contract/README.md](../contract/README.md); how it is deployed, in [../deploy/droplet-setup.md](../deploy/droplet-setup.md).

## How it works

One writer process per app owns that app's file of the day, so writes to a file never collide. Everything that touches the bucket happens in the background, away from the request.

```mermaid
flowchart LR
    REQ["POST /api/ingest"] --> RT["Router<br/>token, limits, parsing"]
    RT --> W1["Writer shop"]
    RT --> W2["Writer backoffice"]
    RT --> W3["Writer billing"]
    W1 & W2 & W3 --> FS[("One file per app per day")]
    MT["Maintenance<br/>every 10 s and every minute"] -- "reads new rows" --> FS
    MT -- "journal, archive" --> ST["Object store"]
    MT -- "deletes old archived files" --> FS
    RC["Recovery<br/>at boot"] -- "reads the journal" --> ST
    RC -- "rebuilds lost files" --> FS
```

What a request gets back:

```mermaid
flowchart TD
    R["Request"] --> T{"Known token?"}
    T -- no --> S401["401"]
    T -- yes --> Z{"Within the limits?<br/>5 MB, 5000 lines"}
    Z -- no --> S413["413"]
    Z -- yes --> V{"How many lines are valid?"}
    V -- none --> S400["400<br/>accepted 0, rejected n"]
    V -- some --> S200["200<br/>accepted n, rejected m<br/>the valid ones are written"]
    V -- all --> S204["204<br/>everything is on disk"]
```

If the lines cannot be written, the answer is `503`: send them again.

## Running it locally

It is built against the system's SQLCipher library (`libsqlcipher-dev` on Debian, `brew install sqlcipher pkg-config` on macOS); at boot it checks that it really is encrypting and that FTS5 is available.

```sh
export LT_KEYS="k1:$(openssl rand -base64 32)" LT_ACTIVE_KID=k1
export LT_TOKEN_HASHES="shop:$(printf '%s' dev-token | openssl dgst -sha256 -r | cut -d' ' -f1)"
export LT_DATA_DIR="$PWD/tmp/data" LT_LOCAL_STORE_DIR="$PWD/tmp/store" PORT=4000
mix run --no-halt
```

`LT_LOCAL_STORE_DIR` stands in for the bucket, for development only. Every variable is documented in `Collector.Config.from_env!/1` and in [../deploy/collector.env.example](../deploy/collector.env.example); if one is missing or invalid, the collector does not start.

## Simple example

One line, with the token of the recipe above:

```sh
curl -i http://127.0.0.1:4000/api/ingest \
  -H "Authorization: Bearer dev-token" -H "Content-Type: application/x-ndjson" \
  --data-binary "{\"ts\":$(date +%s)000000,\"level\":\"info\",\"msg\":\"hello from curl\"}"
```

`204 No Content`: the line is on disk, in `tmp/data/shop/<today>.k1.db`. That file is encrypted: `strings` on it shows nothing readable.

## Advanced examples

A compressed batch, as the client library sends it:

```sh
gzip -c lines.ndjson | curl -i http://127.0.0.1:4000/api/ingest \
  -H "Authorization: Bearer dev-token" -H "Content-Type: application/x-ndjson" \
  -H "Content-Encoding: gzip" --data-binary @-
```

A batch with one good line and one without `ts`: the good one is kept and the answer says so.

```
HTTP/1.1 200 OK
{"rejected":1,"accepted":1}
```

Nothing valid in the body:

```
HTTP/1.1 400 Bad Request
{"rejected":1,"accepted":0}
```

No token, or one the collector does not know: `401`, with an empty body. The app a line belongs to is decided by the token alone; nothing in the request can choose it.

Reading back what was written, without stopping the collector, from another terminal with the same variables:

```sh
mix run --no-start -e 'Collector.Query.run("shop", "SELECT level, message FROM logs ORDER BY id DESC LIMIT 5")'
```

## Keys and tokens

```sh
mix lt.gen_key k1           # a new master key, for LT_KEYS
mix lt.gen_token shop   # a token for an app and its hash for LT_TOKEN_HASHES
```

## Tests

```sh
mix test
```

The tests run a real collector against a temporary directory: real HTTP, real encrypted files, a lost disk, an altered journal. See the [root README](../README.md#development) for the ones that need an S3 server.
