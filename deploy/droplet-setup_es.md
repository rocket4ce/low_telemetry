# Montar el colector

*[English](droplet-setup.md)*

Se hace una vez. Después, una versión nueva se despliega corriendo `.github/workflows/deploy.yml` a mano
(*Actions → Deploy collector → Run workflow*). Nada se despliega al hacer push.

Lo que vas a crear: un droplet, un volumen, un firewall, un bucket de Spaces con su llave, un registro en DNS y los secretos en GitHub.

## 1. Llaves y tokens

Genera todo en tu máquina, no en el droplet.

```sh
cd collector
mix lt.gen_key k1              # → la entrada para LT_KEYS
mix lt.gen_token shop      # → LT_TOKEN de la app y su entrada para LT_TOKEN_HASHES
mix lt.gen_token backoffice
mix lt.gen_token billing
```

Sin Elixir a mano, lo mismo con OpenSSL:

```sh
printf 'k1:%s\n' "$(openssl rand -base64 32)"                        # LT_KEYS
token=$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=')           # LT_TOKEN
printf 'shop:%s\n' "$(printf '%s' "$token" | openssl dgst -sha256 -r | cut -d' ' -f1)"   # LT_TOKEN_HASHES
```

- `LT_KEYS` es `k1:<base64>`. **Guárdala ahora en tu gestor de contraseñas.** Si se pierde, todos los logs cifrados con ella se pierden,
  y GitHub no deja leerla de vuelta.
- `LT_TOKEN_HASHES` son las tres entradas `slug:hash` separadas por comas.
- Cada token va solo a su app. El colector nunca lo guarda.

## 2. Bucket

1. Crea un Space privado, por ejemplo `my-logs`, sin CDN y sin listado público.
2. Crea una llave de acceso de **acceso limitado**, solo a ese bucket, con lectura y escritura. Esa llave es la del colector.
3. Haz que el journal se borre solo a los 7 días (el archivo histórico no se toca). Con una llave que pueda administrar el bucket:

```sh
aws s3api put-bucket-lifecycle-configuration --endpoint-url https://<region>.digitaloceanspaces.com \
  --bucket my-logs --lifecycle-configuration '{
    "Rules": [{"ID": "journal", "Status": "Enabled", "Filter": {"Prefix": "journal/"}, "Expiration": {"Days": 7}}]
  }'
```

Comprueba que quedó con `aws s3api get-bucket-lifecycle-configuration`. El colector nunca borra nada del bucket. Cuánto tiempo conservar `archive/` es decisión tuya: agrega otra regla si quieres un límite.

## 3. Droplet

1. Droplet Debian 13, el más chico alcanza (1 vCPU, 1 GB). Solo con llave SSH.
2. Un volumen de Block Storage (10 GB para empezar), montado en `/mnt/lt_data` con la opción de montaje automático.
3. Un Cloud Firewall aplicado al droplet:
   - entrada: TCP 80 y 443 desde cualquier origen; TCP 22 solo desde tu IP;
   - el deploy abre el 22 para la IP del runner mientras corre y lo vuelve a cerrar.
   Anota el ID del firewall (`doctl compute firewall list`).
4. Un registro DNS `A` de `logs.<dominio>` hacia la IP del droplet. Caddy pide el certificado solo.

En el droplet, como root:

```sh
apt-get update && apt-get -y upgrade
apt-get -y install unattended-upgrades ca-certificates curl
dpkg-reconfigure -plow unattended-upgrades

# Docker, desde el repositorio oficial
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
  > /etc/apt/sources.list.d/docker.list
apt-get update && apt-get -y install docker-ce docker-ce-cli containerd.io docker-compose-plugin

# Usuario del deploy. Pertenecer al grupo docker equivale a ser root: su llave SSH se cuida igual.
adduser --disabled-password --gecos "" deploy
usermod -aG docker deploy
install -d -m 0700 -o deploy -g deploy /home/deploy/.ssh
# pega la llave PÚBLICA del deploy:
install -m 0600 -o deploy -g deploy /dev/stdin /home/deploy/.ssh/authorized_keys

# Carpetas: compose, secretos y datos
install -d -m 0750 -o deploy -g deploy /opt/low_telemetry
install -d -m 0700 -o deploy -g deploy /etc/low_telemetry
chown 10001:10001 /mnt/lt_data && chmod 0700 /mnt/lt_data    # 10001 es el usuario del contenedor

# SSH: solo con llave, para root (tú) y para deploy
cat > /etc/ssh/sshd_config.d/90-hardening.conf <<'CONF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
AllowUsers root deploy
CONF
systemctl restart ssh
```

Antes de cerrar la sesión, comprueba en otra terminal que sigues pudiendo entrar.

El par de llaves del deploy se crea en tu máquina con `ssh-keygen -t ed25519 -f lt_deploy -N ""`: la pública va arriba, la privada a GitHub.
La huella del droplet, para que el deploy no confíe a ciegas: `ssh-keyscan -t ed25519 <ip del droplet>`.

## 4. GitHub

En el repo: *Settings → Environments → production*, con un revisor obligatorio. Ahí van:

| Secreto | Valor |
|---|---|
| `LT_KEYS` | `k1:<base64>` |
| `LT_TOKEN_HASHES` | `shop:<hash>,backoffice:<hash>,billing:<hash>` |
| `LT_S3_ACCESS_KEY_ID`, `LT_S3_SECRET_ACCESS_KEY` | La llave limitada al bucket |
| `LT_SSH_PRIVATE_KEY` | La llave privada del usuario `deploy` |
| `LT_SSH_KNOWN_HOSTS` | La salida de `ssh-keyscan` |
| `DIGITALOCEAN_ACCESS_TOKEN` | Token con permiso de escritura en el registro y en firewalls |
| `DO_REGISTRY_READ_TOKEN` | Token de solo lectura del registro, para el droplet |

| Variable | Valor |
|---|---|
| `LT_ACTIVE_KID` | `k1` |
| `LT_S3_BUCKET`, `LT_S3_HOST`, `LT_S3_REGION` | `my-logs`, `<region>.digitaloceanspaces.com`, `<region>` |
| `LT_DOMAIN`, `LT_ACME_EMAIL` | `logs.<dominio>` y el correo para Let's Encrypt |
| `LT_SSH_USER`, `LT_SSH_HOST` | `deploy` y la IP del droplet |
| `LT_FIREWALL_ID` | El ID del Cloud Firewall |
| `DO_REGISTRY` | El nombre del registro de contenedores |
| `LT_RETENTION_DAYS` | Opcional. Días que un archivo ya archivado sigue en el droplet (14) |

## 5. Primer deploy

*Actions → Deploy collector → Run workflow.* Termina cuando `https://logs.<dominio>/healthz` responde.

En el droplet:

```sh
cd /opt/low_telemetry
docker compose ps
docker compose logs --tail 50 collector     # nunca contiene líneas de log de las apps ni secretos
```

## 6. Conectar una app

Empieza por `billing`.

1. Agrega la dependencia y la configuración (ver el [README](../README_es.md#agregar-el-cliente-a-una-app)).
2. En App Platform, agrega `LT_URL=https://logs.<dominio>/api/ingest` y `LT_TOKEN` (tipo **Secret**) y redespliega.
3. Comprueba que llegan:

```sh
docker compose exec collector bin/collector rpc \
  'Collector.Query.run("billing", "SELECT level, count(*) FROM logs GROUP BY level")'
```

4. Al día siguiente (UTC) debe existir `archive/billing/<año>/<mes>/<fecha>.k1.db` en el bucket. Ábrelo con `scripts/lt-query`:
   es la prueba de que tu copia de `LT_KEYS` sirve.

## Cambios posteriores

- **Agregar una app o cambiar un token**: genera el token, agrega su entrada a `LT_TOKEN_HASHES` y corre el deploy. Una app puede tener dos tokens a la vez mientras cambias uno por otro.
- **Revocar un token**: quita su entrada y corre el deploy.
- **Rotar la llave maestra**: agrega `k2:<base64>` a `LT_KEYS` (sin quitar `k1`), cambia `LT_ACTIVE_KID` a `k2`, actualiza tu copia fuera de línea y corre el deploy.
  Los archivos nuevos usan `k2`; los anteriores siguen necesitando `k1`. Nunca quites una llave vieja.
