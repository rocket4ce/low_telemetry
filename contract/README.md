# Ingest contract

The one interface between the apps and the collector.

    POST /api/ingest
    Authorization: Bearer <token>
    Content-Type: application/x-ndjson
    Content-Encoding: gzip            (optional)

The body is one JSON object per line:

| Field        | Type            | Required | Notes |
|--------------|-----------------|----------|-------|
| `ts`         | integer         | yes      | Microseconds since the Unix epoch |
| `level`      | string          | yes      | `debug` `info` `notice` `warning` `error` `critical` `alert` `emergency` |
| `msg`        | string          | yes      | Cut at 32 KB |
| `host`       | string or null  | no       | Cut at 255 bytes |
| `source`     | string or null  | no       | Defaults to `logger` |
| `request_id` | string or null  | no       | Cut at 255 bytes |
| `meta`       | object or null  | no       | Replaced by `{"_truncated":true}` over 16 KB |

Unknown fields are ignored.

Limits: 5 MB per body on the wire, 32 MB once inflated, 5000 lines.

| Status | Meaning |
|--------|---------|
| 204    | Every line was written |
| 200    | Some lines were written; the JSON body says how many were `accepted` and `rejected` |
| 400    | No line was valid, or the body could not be read |
| 401    | Missing or unknown token |
| 413    | Over a limit |
| 415    | `Content-Encoding` other than `gzip` |
| 503    | Could not write; send again |

`ingest/valid.ndjson` and `ingest/invalid.ndjson` are the reference lines. The
collector's tests accept every line of the first and reject every line of the
second. `ingest/client.ndjson` is what the client library really sends: its
tests write that file, and the collector's tests accept every line of it.
