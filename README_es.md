# low_telemetry

*[English](README.md)*

Colector de logs propio para unas pocas apps Phoenix (`shop`, `backoffice`,
`billing`). Cada app envía sus logs por HTTPS; el colector los guarda en
archivos SQLite cifrados, uno por app y por día, y los respalda en un bucket S3.
No tiene interfaz: se consulta con SQL.

```
 app Phoenix (DO App Platform)
   handler de :logger → enmascara datos sensibles → lotes cada 1 s → HTTPS + token
                                          │
 droplet                                  ▼
   Caddy (TLS) ──▶ collector ──▶ /data/<app>/<fecha>.<kid>.db     SQLCipher, un archivo por app y día (UTC)
                       │
                       ├─ cada 10 s ──▶ s3://<bucket>/journal/<app>/<fecha>.<kid>/…seg   filas nuevas, AES-256-GCM
                       └─ día cerrado ─▶ s3://<bucket>/archive/<app>/<AAAA>/<MM>/<fecha>.<kid>.db
```

## Qué hay en el repo

| Carpeta | Qué es |
|---|---|
| `collector/` | El colector: Bandit + Plug + SQLCipher. Sin Phoenix ni Ecto. |
| `client/` | La librería que se agrega a cada app (`low_telemetry_client`). |
| `contract/` | El contrato de ingesta y las líneas de referencia que prueban ambos lados. |
| `deploy/` | Docker Compose, Caddy, y las guías [droplet-setup_es.md](deploy/droplet-setup_es.md) y [RESTORE_es.md](deploy/RESTORE_es.md). |
| `scripts/lt-query` | Abre un día archivado desde tu máquina. |
| `.github/workflows/` | CI y deploy del colector. |

## Seguridad

- **En tránsito**: HTTPS (TLS 1.2 o superior). El cliente se niega a arrancar con una URL `http://` que no sea local.
- **En reposo**: cada `.db` está cifrado con SQLCipher. La llave de cada archivo se deriva de la llave maestra
  (HKDF-SHA256 con la app y la fecha), así que una llave de archivo filtrada expone solo ese archivo.
- **En el bucket**: el journal va cifrado con AES-256-GCM, con otra llave derivada; el archivo histórico se sube tal como está en disco, ya cifrado.
  Un segmento alterado, movido o reordenado no se acepta.
- **Tokens**: uno por app, de 256 bits. El colector guarda solo su SHA-256.
- **Datos sensibles**: el cliente enmascara correos, RUT, tokens, JWT, asignaciones tipo `password=…` y tarjetas antes de enviar. Lo que no sale de la app no se puede filtrar.
- **Llaves**: viven en los secretos de GitHub y en un archivo `0600` del droplet. Nunca en el repo, nunca en un log, nunca en un volcado de memoria.

> **Sin `LT_KEYS` no hay logs.** GitHub no deja leer un secreto de vuelta. Guarda una copia de `LT_KEYS` fuera de línea
> (gestor de contraseñas) el mismo día que la generes.

## Agregar el cliente a una app

En `mix.exs`:

```elixir
{:low_telemetry_client, git: "<url de este repo>", sparse: "client"}
```

En `config/runtime.exs`, dentro del bloque de producción:

```elixir
config :low_telemetry_client,
  url: System.get_env("LT_URL"),      # https://logs.<dominio>/api/ingest
  token: System.get_env("LT_TOKEN"),  # variable de tipo SECRET en App Platform
  metadata: [:request_id, :client_ip]
```

Sin `LT_URL` ni `LT_TOKEN` el cliente no hace nada, que es como corren desarrollo y test. La salida a consola de la app no cambia.
Más detalle en [client/README_es.md](client/README_es.md).

## Consultar

El día en curso y los que siguen en el disco del droplet (14 días por defecto):

```sh
ssh <droplet> 'cd /opt/low_telemetry && docker compose exec collector bin/collector rpc \
  "Collector.Query.run(\"shop\", \"SELECT ts, level, message FROM logs ORDER BY id DESC LIMIT 20\")"'
```

`Collector.Query.run(app, "2026-12-09", sql)` consulta otro día. Los archivos se abren en solo lectura y se muestran como máximo 1000 filas.

Un día ya archivado, desde tu máquina (necesita `curl`, `python3` y `sqlcipher`):

```sh
export LT_KEYS=… LT_S3_BUCKET=… LT_S3_HOST=… LT_S3_REGION=… LT_S3_ACCESS_KEY_ID=… LT_S3_SECRET_ACCESS_KEY=…
scripts/lt-query shop 2026-12-09 "SELECT level, count(*) FROM logs GROUP BY level"
scripts/lt-query shop 2026-12-09        # consola de sqlcipher
```

El archivo se descarga cifrado a un directorio temporal privado y se descifra solo en memoria.

Cada archivo tiene una tabla `logs` (`id`, `ts` y `received_at` en microsegundos, `level`, `host`, `source`, `request_id`, `message`, `meta` en JSON)
y un índice de texto completo:

```sql
SELECT logs.ts, logs.message FROM logs_fts JOIN logs ON logs.id = logs_fts.rowid WHERE logs_fts MATCH 'timeout';
SELECT message, meta ->> 'client_ip' FROM logs WHERE request_id = 'F_x1AbCdEf';
```

El archivo de un log se elige por la hora (UTC) en que llegó al colector: si buscas algo cercano a la medianoche, mira también el día siguiente.

## Desarrollo

Necesitas Elixir 1.19 y SQLCipher (`brew install sqlcipher pkg-config`, o `libsqlcipher-dev` en Debian).

```sh
cd collector && mix deps.get && mix test
cd client && mix deps.get && mix test
```

Los tests contra un S3 real y los de `scripts/lt-query` corren solo si hay un servidor S3 de prueba:

```sh
docker run -d --name lt-test-s3 -p 127.0.0.1:19000:9000 \
  -e RUSTFS_ACCESS_KEY=lt-test-access -e RUSTFS_SECRET_KEY=lt-test-secret-key rustfs/rustfs:latest
# crea el bucket lt-test una vez, y luego:
LT_TEST_S3_HOST=127.0.0.1 LT_TEST_S3_PORT=19000 LT_TEST_S3_BUCKET=lt-test \
LT_TEST_S3_ACCESS_KEY_ID=lt-test-access LT_TEST_S3_SECRET_ACCESS_KEY=lt-test-secret-key mix test
```

CI corre en ambos proyectos: formato, compilación sin advertencias, Credo estricto, Dialyzer, auditoría de dependencias y tests.

## Operación

- Montar el droplet y el primer deploy: [deploy/droplet-setup_es.md](deploy/droplet-setup_es.md).
- Disco perdido, llaves, rotación y revocación: [deploy/RESTORE_es.md](deploy/RESTORE_es.md).
