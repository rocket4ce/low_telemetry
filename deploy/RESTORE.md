# When something is lost

*[Español](RESTORE_es.md)*

Where each thing lives:

| What | Where | For how long |
|---|---|---|
| Days already closed | `archive/` in the bucket, one encrypted `.db` per app per day | As long as you decide |
| The day in progress | The droplet's disk, and `journal/` in the bucket up to 10 s behind | The journal, 7 days |
| The keys | GitHub secrets, `/etc/low_telemetry/collector.env` on the droplet and **your offline copy** | — |

## The disk or the droplet was lost

1. Create the droplet and the volume again ([droplet-setup.md](droplet-setup.md), step 3) and update `LT_SSH_HOST`, `LT_SSH_KNOWN_HOSTS` and the DNS record.
2. Run the deploy. Nothing has to be restored by hand.

At boot the collector looks in the bucket for days that have a journal, are not archived and are missing from the disk, and rebuilds them
before it accepts any log. Its own log gets one line per file:

```
recovery: rebuilt shop/2026-12-10.k1 from its journal (48211 rows)
```

At most the last seconds before the failure are lost (`LT_JOURNAL_INTERVAL_MS`, 10 s by default). The apps keep up to
10 000 lines while the collector does not answer and send them when it is back.

Days already archived do not return to the disk: they are read from the bucket with `scripts/lt-query`.

### If the bucket does not answer at that moment

The collector starts anyway and accepts logs. It retries the rebuild every minute and, while it does not know what is missing, archives nothing.

### If a file could not be rebuilt

```
recovery: could not rebuild shop/2026-12-10.k1 (tampered); it stays pending and will not be archived
recovery: shop/2026-12-10.k1 needs key k1, which is not in LT_KEYS
```

| Reason | What it means | What to do |
|---|---|---|
| `needs key …` | That key is missing from `LT_KEYS` | Add it from your copy and run the deploy |
| `tampered`, `bad_segment` | A segment does not decrypt: wrong key or altered object | Check that `LT_KEYS` is the original; if the bucket keeps versions, restore the object |
| `journal_gap` | A segment is missing, or there is a stray object in `journal/<app>/<date>.<kid>/` | Same as above |

The file is marked as pending (`<date>.<kid>.recovering` next to the `.db`): it keeps receiving logs, it is not archived as if it were
the whole day, and the collector tries again at every boot. Once the cause is fixed, restart:
`docker compose restart collector`.

If nobody fixes it and the journal expires (7 days), the collector says so and archives the file with the rows it has.

## Reading an archived day

```sh
export LT_KEYS='k1:…'                       # from your password manager
export LT_S3_BUCKET=my-logs LT_S3_HOST=<region>.digitaloceanspaces.com LT_S3_REGION=<region>
export LT_S3_ACCESS_KEY_ID=… LT_S3_SECRET_ACCESS_KEY=…
scripts/lt-query shop 2026-12-09 "SELECT count(*) FROM logs"
```

Do it at least once after the first deploy and after every rotation: it is the only proof that your copy of the keys works.

By hand, without the script: a file's key is `HKDF-SHA256(master key, info = "lt/db/v1/<app>/<date>")`, 32 bytes, no salt.
In `sqlcipher`: `PRAGMA key = "x'<64 hex>'";` as the first statement.

## `LT_KEYS` was lost

There is no way to recover what was encrypted under that key. While the droplet is still alive, it is in `/etc/low_telemetry/collector.env`: copy it from there
before anything else.

## Something leaked

- **An app token**: generate another, replace its entry in `LT_TOKEN_HASHES`, run the deploy and change `LT_TOKEN` in the app.
  A token can only *write* that app's logs, never read them.
- **The bucket key**: create another, change the secrets and run the deploy. What is in the bucket is encrypted; without `LT_KEYS` it cannot be read.
- **`LT_KEYS`**: rotate (add a key and change `LT_ACTIVE_KID`). What was already written under the leaked key stays exposed to whoever also has
  access to the bucket or the disk: change the bucket key as well.

## Known limits

- Rows are identified by the collector's clock. If the disk is lost **and** the bucket does not answer at boot **and** the new droplet's
  clock is behind the old one's, a new row can take the place of one in the journal, which is then not restored.
  Debian syncs the time at boot; it is enough not to disable that.
- The collector is a single machine. If it is down for longer than the apps can hold (10 000 lines each), those logs
  stay only in the App Platform console.
