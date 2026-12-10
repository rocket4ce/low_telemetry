# Setting up the collector

*[Español](droplet-setup_es.md)*

Done once. After that, a new version is deployed by running `.github/workflows/deploy.yml` by hand
(*Actions → Deploy collector → Run workflow*). Nothing is deployed on a push.

What you will create: a droplet, a volume, a firewall, a Spaces bucket with its key, a DNS record and the secrets in GitHub.

## 1. Keys and tokens

Generate everything on your own machine, not on the droplet.

```sh
cd collector
mix lt.gen_key k1              # → the entry for LT_KEYS
mix lt.gen_token shop      # → the app's LT_TOKEN and its entry for LT_TOKEN_HASHES
mix lt.gen_token backoffice
mix lt.gen_token billing
```

Without Elixir at hand, the same with OpenSSL:

```sh
printf 'k1:%s\n' "$(openssl rand -base64 32)"                        # LT_KEYS
token=$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=')           # LT_TOKEN
printf 'shop:%s\n' "$(printf '%s' "$token" | openssl dgst -sha256 -r | cut -d' ' -f1)"   # LT_TOKEN_HASHES
```

- `LT_KEYS` is `k1:<base64>`. **Save it in your password manager now.** If it is lost, every log encrypted under it is lost,
  and GitHub does not let you read it back.
- `LT_TOKEN_HASHES` is the three `slug:hash` entries separated by commas.
- Each token goes to its app only. The collector never stores it.

## 2. Bucket

1. Create a private Space, for example `my-logs`, with no CDN and no public listing.
2. Create a **limited access** key, for that bucket only, with read and write. That is the collector's key.
3. Make the journal expire on its own after 7 days (the archive is left alone). With a key that can manage the bucket:

```sh
aws s3api put-bucket-lifecycle-configuration --endpoint-url https://<region>.digitaloceanspaces.com \
  --bucket my-logs --lifecycle-configuration '{
    "Rules": [{"ID": "journal", "Status": "Enabled", "Filter": {"Prefix": "journal/"}, "Expiration": {"Days": 7}}]
  }'
```

Check it with `aws s3api get-bucket-lifecycle-configuration`. The collector never deletes anything from the bucket. How long to keep `archive/` is your call: add another rule if you want a limit.

## 3. Droplet

1. A Debian 13 droplet; the smallest is enough (1 vCPU, 1 GB). SSH key only.
2. A Block Storage volume (10 GB to start with), mounted at `/mnt/lt_data` with the automatic mount option.
3. A Cloud Firewall applied to the droplet:
   - inbound: TCP 80 and 443 from anywhere; TCP 22 from your IP only;
   - the deploy opens 22 for the runner's address while it runs and closes it again.
   Note the firewall's ID (`doctl compute firewall list`).
4. A DNS `A` record for `logs.<domain>` pointing at the droplet's IP. Caddy gets the certificate on its own.

On the droplet, as root:

```sh
apt-get update && apt-get -y upgrade
apt-get -y install unattended-upgrades ca-certificates curl
dpkg-reconfigure -plow unattended-upgrades

# Docker, from the official repository
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
  > /etc/apt/sources.list.d/docker.list
apt-get update && apt-get -y install docker-ce docker-ce-cli containerd.io docker-compose-plugin

# The deploy user. Being in the docker group amounts to being root: guard its SSH key accordingly.
adduser --disabled-password --gecos "" deploy
usermod -aG docker deploy
install -d -m 0700 -o deploy -g deploy /home/deploy/.ssh
# paste the deploy user's PUBLIC key:
install -m 0600 -o deploy -g deploy /dev/stdin /home/deploy/.ssh/authorized_keys

# Folders: compose, secrets and data
install -d -m 0750 -o deploy -g deploy /opt/low_telemetry
install -d -m 0700 -o deploy -g deploy /etc/low_telemetry
chown 10001:10001 /mnt/lt_data && chmod 0700 /mnt/lt_data    # 10001 is the container's user

# SSH: keys only, for root (you) and for deploy
cat > /etc/ssh/sshd_config.d/90-hardening.conf <<'CONF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
AllowUsers root deploy
CONF
systemctl restart ssh
```

Before closing the session, check from another terminal that you can still get in.

The deploy key pair is created on your machine with `ssh-keygen -t ed25519 -f lt_deploy -N ""`: the public half goes above, the private half to GitHub.
The droplet's host key, so that the deploy does not trust blindly: `ssh-keyscan -t ed25519 <droplet ip>`.

## 4. GitHub

In the repo: *Settings → Environments → production*, with a required reviewer. These go there:

| Secret | Value |
|---|---|
| `LT_KEYS` | `k1:<base64>` |
| `LT_TOKEN_HASHES` | `shop:<hash>,backoffice:<hash>,billing:<hash>` |
| `LT_S3_ACCESS_KEY_ID`, `LT_S3_SECRET_ACCESS_KEY` | The key limited to the bucket |
| `LT_SSH_PRIVATE_KEY` | The `deploy` user's private key |
| `LT_SSH_KNOWN_HOSTS` | The output of `ssh-keyscan` |
| `DIGITALOCEAN_ACCESS_TOKEN` | A token that can write to the registry and to firewalls |
| `DO_REGISTRY_READ_TOKEN` | A read-only registry token, for the droplet |

| Variable | Value |
|---|---|
| `LT_ACTIVE_KID` | `k1` |
| `LT_S3_BUCKET`, `LT_S3_HOST`, `LT_S3_REGION` | `my-logs`, `<region>.digitaloceanspaces.com`, `<region>` |
| `LT_DOMAIN`, `LT_ACME_EMAIL` | `logs.<domain>` and the email for Let's Encrypt |
| `LT_SSH_USER`, `LT_SSH_HOST` | `deploy` and the droplet's IP |
| `LT_FIREWALL_ID` | The Cloud Firewall's ID |
| `DO_REGISTRY` | The container registry's name |
| `LT_RETENTION_DAYS` | Optional. Days an archived file stays on the droplet (14) |

## 5. First deploy

*Actions → Deploy collector → Run workflow.* It finishes once `https://logs.<domain>/healthz` answers.

On the droplet:

```sh
cd /opt/low_telemetry
docker compose ps
docker compose logs --tail 50 collector     # never holds the apps' log lines or any secret
```

## 6. Connecting an app

Start with `billing`.

1. Add the dependency and the configuration (see the [README](../README.md#adding-the-client-to-an-app)).
2. In App Platform, add `LT_URL=https://logs.<domain>/api/ingest` and `LT_TOKEN` (type **Secret**) and redeploy.
3. Check that logs arrive:

```sh
docker compose exec collector bin/collector rpc \
  'Collector.Query.run("billing", "SELECT level, count(*) FROM logs GROUP BY level")'
```

4. The next day (UTC) the bucket must hold `archive/billing/<year>/<month>/<date>.k1.db`. Open it with `scripts/lt-query`:
   that is the proof that your copy of `LT_KEYS` works.

## Later changes

- **Adding an app or changing a token**: generate the token, add its entry to `LT_TOKEN_HASHES` and run the deploy. An app can have two tokens at once while you swap one for the other.
- **Revoking a token**: remove its entry and run the deploy.
- **Rotating the master key**: add `k2:<base64>` to `LT_KEYS` (without removing `k1`), set `LT_ACTIVE_KID` to `k2`, update your offline copy and run the deploy.
  New files use `k2`; earlier ones still need `k1`. Never remove an old key.
