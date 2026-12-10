# Cuando algo se pierde

*[English](RESTORE.md)*

Dónde está cada cosa:

| Qué | Dónde | Cuánto dura |
|---|---|---|
| Días ya cerrados | `archive/` en el bucket, un `.db` cifrado por app y día | Lo que tú decidas |
| El día en curso | Disco del droplet, y `journal/` en el bucket con hasta 10 s de atraso | El journal, 7 días |
| Las llaves | Secretos de GitHub, `/etc/low_telemetry/collector.env` en el droplet y **tu copia fuera de línea** | — |

## Se perdió el disco o el droplet

1. Crea el droplet y el volumen de nuevo ([droplet-setup_es.md](droplet-setup_es.md), paso 3) y actualiza `LT_SSH_HOST`, `LT_SSH_KNOWN_HOSTS` y el DNS.
2. Corre el deploy. No hay que restaurar nada a mano.

Al arrancar, el colector busca en el bucket los días que tienen journal, no están archivados y faltan en el disco, y los reconstruye
antes de aceptar logs. En su log queda una línea por archivo:

```
recovery: rebuilt shop/2026-12-10.k1 from its journal (48211 rows)
```

Se pierden, como máximo, los últimos segundos antes de la falla (`LT_JOURNAL_INTERVAL_MS`, 10 s por defecto). Las apps guardan hasta
10 000 líneas mientras el colector no responde y las envían cuando vuelve.

Los días ya archivados no vuelven al disco: se leen del bucket con `scripts/lt-query`.

### Si el bucket no responde en ese momento

El colector arranca igual y acepta logs. Reintenta la reconstrucción cada minuto y, mientras no sepa qué falta, no archiva nada.

### Si un archivo no se pudo reconstruir

```
recovery: could not rebuild shop/2026-12-10.k1 (tampered); it stays pending and will not be archived
recovery: shop/2026-12-10.k1 needs key k1, which is not in LT_KEYS
```

| Motivo | Qué significa | Qué hacer |
|---|---|---|
| `needs key …` | Falta esa llave en `LT_KEYS` | Agrégala desde tu copia y corre el deploy |
| `tampered`, `bad_segment` | Un segmento no descifra: llave equivocada u objeto alterado | Revisa que `LT_KEYS` sea la original; si el bucket tiene versiones, restaura el objeto |
| `journal_gap` | Falta un segmento o sobra un objeto en `journal/<app>/<fecha>.<kid>/` | Igual que arriba |

El archivo queda marcado como pendiente (`<fecha>.<kid>.recovering` junto al `.db`): sigue recibiendo logs, no se archiva como si fuera
el día completo, y el colector vuelve a intentarlo en cada arranque. Una vez corregida la causa, reinicia:
`docker compose restart collector`.

Si nadie lo corrige y el journal vence (7 días), el colector lo avisa y archiva el archivo con las filas que tenga.

## Leer un día archivado

```sh
export LT_KEYS='k1:…'                       # desde tu gestor de contraseñas
export LT_S3_BUCKET=my-logs LT_S3_HOST=<region>.digitaloceanspaces.com LT_S3_REGION=<region>
export LT_S3_ACCESS_KEY_ID=… LT_S3_SECRET_ACCESS_KEY=…
scripts/lt-query shop 2026-12-09 "SELECT count(*) FROM logs"
```

Hazlo al menos una vez tras el primer deploy y después de cada rotación: es la única prueba de que tu copia de las llaves sirve.

A mano, sin el script: la llave de un archivo es `HKDF-SHA256(llave maestra, info = "lt/db/v1/<app>/<fecha>")`, 32 bytes, sin sal.
En `sqlcipher`: `PRAGMA key = "x'<64 hex>'";` como primera sentencia.

## Se perdió `LT_KEYS`

No hay forma de recuperar lo cifrado con esa llave. Mientras el droplet siga vivo, está en `/etc/low_telemetry/collector.env`: cópiala de ahí
antes de cualquier otra cosa.

## Se filtró algo

- **Un token de app**: genera otro, reemplaza su entrada en `LT_TOKEN_HASHES`, corre el deploy y cambia `LT_TOKEN` en la app.
  Con un token solo se pueden *escribir* logs de esa app, nunca leer.
- **La llave del bucket**: crea otra, cambia los secretos y corre el deploy. Lo que hay en el bucket está cifrado; sin `LT_KEYS` no se lee.
- **`LT_KEYS`**: rota (agrega una llave y cambia `LT_ACTIVE_KID`). Lo ya escrito con la llave filtrada sigue expuesto para quien tenga además
  acceso al bucket o al disco: cambia también la llave del bucket.

## Límites conocidos

- Las filas se identifican por la hora del colector. Si el disco se pierde **y** el bucket no responde al arrancar **y** el reloj del droplet
  nuevo está atrasado respecto del anterior, una fila nueva puede ocupar el lugar de una del journal, que entonces no se restaura.
  Debian sincroniza la hora al arrancar; basta con no deshabilitarlo.
- El colector es una sola máquina. Si está caído más tiempo del que las apps pueden guardar (10 000 líneas cada una), esos logs
  quedan solo en la consola de App Platform.
