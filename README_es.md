# low_telemetry

*[English](README.md)*

Colector de logs propio para unas pocas apps Phoenix (`shop`, `backoffice`,
`billing`). Cada app envía sus logs por HTTPS; el colector los guarda en
archivos SQLite cifrados, uno por app y por día, y los respalda en un bucket S3.
No tiene interfaz: se consulta con SQL.

> **Beta.** La librería cliente está publicada en Hex como versión preliminar (`low_telemetry_client 0.1.0-beta.1`)
> y el colector todavía no ha corrido en producción. Las opciones, el contrato de ingesta y la disposición de los
> archivos todavía pueden cambiar antes de `0.1.0`.

## Cómo funciona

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
        D[("/data<br/>un .db cifrado<br/>por app y por día")]
    end
    subgraph bucket["Bucket S3"]
        J["journal/<br/>filas nuevas, cada 10 s"]
        R["archive/<br/>un .db por día cerrado"]
    end
    A1 & A2 & A3 -- "HTTPS + token<br/>enmascarado, en lotes" --> C
    C --> K
    K --> D
    K -- "segmentos cifrados" --> J
    K -- "día terminado" --> R
```

### La vida de una línea de log

La app nunca espera a la red: el handler solo enmascara la línea y la deja en una cola.

```mermaid
sequenceDiagram
    autonumber
    participant App as Código de la app
    participant H as Handler del cliente
    participant S as Emisor del cliente
    participant C as Colector
    participant F as Archivo del día
    participant B as Bucket
    App->>H: Logger.error("login failed for ana@example.cl")
    H->>H: enmascara: "login failed for [REDACTED:email]"
    H-->>App: vuelve de inmediato
    Note over S: cada segundo, o al juntar 500 líneas
    S->>C: POST /api/ingest (gzip, token Bearer)
    C->>C: hash del token para saber qué app es
    C->>F: una transacción, cifrado en disco
    C-->>S: 204
    Note over C,B: en menos de 10 segundos
    C->>B: filas nuevas como segmento cifrado del journal
```

### La vida del archivo de un día

Cada app tiene un archivo nuevo cada día (UTC). Mientras el día está abierto, el archivo está en el droplet y sus filas se copian al bucket
cada pocos segundos; cuando el día termina, el archivo completo pasa al archivo histórico.

```mermaid
flowchart TD
    W["Llegan logs y se escriben<br/>en el archivo de hoy"] --> J["Cada 10 s: las filas nuevas van a journal/,<br/>cifradas"]
    J --> M{"¿Terminó el día? (UTC)"}
    M -- no --> W
    M -- "sí" --> A["Chequeo de integridad y se sube<br/>el archivo completo a archive/"]
    A --> V{"¿El bucket confirma<br/>tamaño y SHA-256?"}
    V -- no --> T["No se marca nada,<br/>se reintenta en un minuto"] --> A
    V -- "sí" --> K["Marcado como archivado"]
    K --> D["14 días después:<br/>se borra la copia local"]
    K --> X["7 días después:<br/>el bucket expira el journal de ese día"]
```

### Después de perder el disco

No se restaura nada a mano. Más en [deploy/RESTORE_es.md](deploy/RESTORE_es.md).

```mermaid
flowchart TD
    B["Arranca el colector"] --> Q{"¿Responde el bucket?"}
    Q -- no --> L["Arranca igual y acepta logs,<br/>no archiva nada, reintenta cada minuto"] --> Q
    Q -- "sí" --> F{"¿Hay un día con journal,<br/>sin archivar y que falta en el disco?"}
    F -- no --> OK["Acepta logs"]
    F -- "sí" --> R["Baja sus segmentos, verifica cada uno<br/>y reconstruye el archivo en una transacción"]
    R --> G{"¿Todos los segmentos íntegros<br/>y en orden?"}
    G -- "sí" --> OK
    G -- no --> P["El archivo queda pendiente: no se archiva,<br/>se reintenta en cada arranque, error en el log"] --> OK
```

## Qué hay en el repo

| Carpeta | Qué es |
|---|---|
| `collector/` | El colector: Bandit + Plug + SQLCipher. Sin Phoenix ni Ecto. [README](collector/README_es.md) |
| `client/` | La librería que se agrega a cada app (`low_telemetry_client`). [README](client/README_es.md) |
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

```mermaid
flowchart LR
    M["Llave maestra k1<br/>LT_KEYS"] -- "HKDF: lt/db/v1/shop/2026-12-10" --> D["Llave del archivo de ese día"]
    M -- "HKDF: lt/journal/v1/shop/2026-12-10" --> J["Llave del journal de ese día"]
    D --> F[("2026-12-10.k1.db<br/>SQLCipher")]
    J --> S["Segmentos del journal<br/>AES-256-GCM"]
    T["Token de la app"] -- "SHA-256" --> H["LT_TOKEN_HASHES<br/>lo único que guarda el colector"]
```

> **Sin `LT_KEYS` no hay logs.** GitHub no deja leer un secreto de vuelta. Guarda una copia de `LT_KEYS` fuera de línea
> (gestor de contraseñas) el mismo día que la generes.

## Agregar el cliente a una app

```elixir
# mix.exs — es una beta: Hex solo resuelve una versión preliminar si el requisito la nombra
{:low_telemetry_client, "~> 0.1.0-beta.1"}

# config/runtime.exs, dentro del bloque de producción
config :low_telemetry_client,
  url: System.get_env("LT_URL"),      # https://logs.<dominio>/api/ingest
  token: System.get_env("LT_TOKEN"),  # variable de tipo SECRET en App Platform
  metadata: [:request_id, :client_ip]
```

Sin `LT_URL` ni `LT_TOKEN` el cliente no hace nada, que es como corren desarrollo y test. La salida a consola de la app no cambia.
Las reglas de enmascarado, las opciones y más ejemplos están en [client/README_es.md](client/README_es.md).

## Consultar

Cada archivo tiene una tabla `logs` y un índice de texto completo sobre los mensajes:

| Columna | |
|---|---|
| `id` | Crece en orden de llegada |
| `ts` | Cuándo lo registró la app, en microsegundos desde 1970 (UTC) |
| `received_at` | Cuándo lo recibió el colector, misma unidad |
| `level` | `debug` `info` `notice` `warning` `error` `critical` `alert` `emergency` |
| `host`, `source`, `request_id` | Texto |
| `message` | La línea, ya enmascarada |
| `meta` | JSON: `client_ip`, `mfa`, `line`, `crash_reason` y lo demás que la app permita |

El archivo de un log se elige por la hora (UTC) en que llegó al colector: si buscas algo cercano a la medianoche, mira también el día siguiente.

### Dónde correr una consulta

**El día en curso y los que siguen en el droplet** (14 por defecto). En el droplet, en `/opt/low_telemetry`, este atajo ahorra las comillas:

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

`Collector.Query.run(app, "2026-12-09", sql)` consulta otro día. Los archivos se abren en solo lectura y se muestran como máximo 1000 filas.

**Un día ya archivado**, desde tu máquina (necesita `curl`, `python3` y `sqlcipher`):

```sh
export LT_KEYS=… LT_S3_BUCKET=… LT_S3_HOST=… LT_S3_REGION=… LT_S3_ACCESS_KEY_ID=… LT_S3_SECRET_ACCESS_KEY=…
scripts/lt-query shop 2026-12-09 "SELECT level, count(*) FROM logs GROUP BY level"
scripts/lt-query shop 2026-12-09        # consola de sqlcipher
```

El archivo se descarga cifrado a un directorio temporal privado y se descifra solo en memoria.

### Ejemplos simples

```sql
-- Las últimas líneas
SELECT datetime(ts / 1000000, 'unixepoch') AS at, level, message FROM logs ORDER BY id DESC LIMIT 20;

-- Solo lo que salió mal
SELECT datetime(ts / 1000000, 'unixepoch') AS at, level, message FROM logs
WHERE level IN ('error', 'critical', 'alert', 'emergency') ORDER BY id;

-- Cuánto hay de cada nivel
SELECT level, count(*) AS lines FROM logs GROUP BY level ORDER BY lines DESC;

-- Todo lo que registró una petición
SELECT level, message FROM logs WHERE request_id = 'F_x2' ORDER BY id;
```

La última imprime:

```
-- shop 2026-12-10 (key k1): 3 rows
level | message
info | POST /api/quotes
error | quote service timeout after 5000ms
info | Sent 504 in 5003ms
```

Las horas están en UTC. Para la hora de Chile agrega el desfase: `datetime(ts / 1000000, 'unixepoch', '-3 hours')` (`-4 hours` en invierno).

### Ejemplos avanzados

```sql
-- Texto completo: una palabra
SELECT logs.level, logs.message FROM logs_fts JOIN logs ON logs.id = logs_fts.rowid
WHERE logs_fts MATCH 'timeout' ORDER BY logs.id;

-- Texto completo: una frase exacta, o cualquier palabra que empiece con "time"
SELECT logs.message FROM logs_fts JOIN logs ON logs.id = logs_fts.rowid
WHERE logs_fts MATCH '"connection refused" OR time*' ORDER BY logs.id;

-- Texto completo: una palabra sin otra
SELECT logs.message FROM logs_fts JOIN logs ON logs.id = logs_fts.rowid
WHERE logs_fts MATCH 'sent NOT 200' ORDER BY logs.id;

-- Errores por minuto
SELECT strftime('%H:%M', ts / 1000000, 'unixepoch') AS minute, count(*) AS errors FROM logs
WHERE level = 'error' GROUP BY minute ORDER BY minute;

-- Qué direcciones se topan con más errores
SELECT meta ->> 'client_ip' AS client_ip, count(*) AS errors FROM logs
WHERE level = 'error' GROUP BY client_ip ORDER BY errors DESC LIMIT 10;

-- De qué parte del código vienen los errores
SELECT meta ->> 'mfa' AS function, meta ->> 'line' AS line, count(*) AS errors FROM logs
WHERE level = 'error' GROUP BY function, line ORDER BY errors DESC;

-- La historia completa de cada petición que tuvo un error
SELECT request_id, group_concat(message, ' / ') AS story FROM (
  SELECT request_id, message FROM logs
  WHERE request_id IN (SELECT request_id FROM logs WHERE level = 'error') ORDER BY id
) GROUP BY request_id;

-- Con cuánto atraso llegan las líneas (hora del log contra hora de llegada)
SELECT count(*) AS lines, round(avg(received_at - ts) / 1000.0, 1) AS avg_ms, max(received_at - ts) / 1000 AS max_ms FROM logs;

-- ¿Alguna app descartó líneas por tener la cola llena?
SELECT datetime(ts / 1000000, 'unixepoch') AS at, message FROM logs WHERE message LIKE 'low_telemetry dropped%';
```

Las historias de las peticiones se ven así:

```
-- shop 2026-12-10 (key k1): 3 rows
request_id | story
F_x2 | POST /api/quotes / quote service timeout after 5000ms / Sent 504 in 5003ms
F_x4 | connection refused: postgres
F_x5 | quote service timeout after 5000ms
```

La misma pregunta sobre varios días archivados:

```sh
for day in 2026-12-07 2026-12-08 2026-12-09; do
  scripts/lt-query shop "$day" "SELECT '$day', count(*) FROM logs WHERE level = 'error'"
done
```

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
