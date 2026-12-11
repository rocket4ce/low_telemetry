# low_telemetry_client

*[English](README.md)*

Envía los logs de una app Phoenix al colector de low_telemetry. Es un handler de `:logger`: la app sigue usando `Logger` como siempre.

> **Beta.** Esta es una versión preliminar (`0.1.0-beta.1`), publicada para probarla en apps reales. Las opciones y el formato que se envía al colector todavía pueden cambiar antes de `0.1.0`, y cada beta puede necesitar un colector de la misma época. Hex solo entrega una versión preliminar a quien la pide por su nombre, como hace la línea de dependencia de abajo. Los cambios están en el [changelog](CHANGELOG.md).

## Instalación

```elixir
# mix.exs
{:low_telemetry_client, "~> 0.1.0-beta.1"}
```

`mix.lock` fija la beta exacta. Para pasar a una más nueva: `mix deps.update low_telemetry_client`.

El cliente necesita un colector de low_telemetry funcionando al que enviar. El colector no es un paquete de Hex: es un servicio, que se despliega desde [el repositorio](https://github.com/rocket4ce/low_telemetry).

## Cómo funciona

El handler corre dentro del proceso que está logueando y solo deja la línea en una cola. Otro proceso hace el envío, así que un colector lento o caído nunca frena a la app.

```mermaid
flowchart TD
    L["Logger.info, Logger.error, ..."] --> SK{"¿Marcado low_telemetry_skip,<br/>o es un log del propio cliente?"}
    SK -- "sí" --> N["No se envía"]
    SK -- no --> FULL{"¿Cola llena?<br/>10 000 líneas"}
    FULL -- "sí" --> DR["Se descarta y se cuenta"]
    FULL -- no --> E["Deja la metadata permitida,<br/>enmascara, codifica en JSON"]
    E --> Q[("Cola")]
    Q --> S["Emisor: cada segundo,<br/>o al juntar 500 líneas"]
    S --> P{"Respuesta del colector"}
    P -- "200 o 204" --> DEL["Las líneas salen de la cola"]
    P -- "ninguna, o 5xx" --> BO["Las líneas se quedan, se reintenta,<br/>esperando hasta 30 s entre intentos"]
    BO --> S
    P -- "400, 401, 413" --> DIS["Lote descartado,<br/>error en la consola"]
```

- Las líneas se envían cada segundo, o antes si se juntan 500.
- Si el colector no responde, esperan hasta 10 000 líneas. Pasado eso, los eventos nuevos se descartan y se cuentan; cuando el colector vuelve recibe lo que esperaba, más una línea `low_telemetry dropped N log events`.
- Al apagarse la app se hace un último envío.
- Si el propio cliente falla una y otra vez, se detiene y deja un aviso en la consola. No bota la app.

## Ejemplo simple

```elixir
# mix.exs
{:low_telemetry_client, "~> 0.1.0-beta.1"}

# config/runtime.exs (producción)
config :low_telemetry_client,
  url: System.get_env("LT_URL"),
  token: System.get_env("LT_TOKEN")
```

`LT_URL` es `https://logs.<dominio>/api/ingest` y `LT_TOKEN` es el token de esa app (variable de tipo SECRET en App Platform). Eso es todo: cada llamada a `Logger` llega ahora al colector, con su `request_id`.

- Sin `url` ni `token`: apagado, no instala nada. Así corren desarrollo y test.
- Con solo uno de los dos, o con una URL `http://` que no sea local: la app no arranca. Es preferible a perder logs sin enterarse.

## Qué se enmascara

Antes de que una línea salga de la app:

| Lo que la app registra | Lo que se envía |
|---|---|
| `login failed for ana@example.cl` | `login failed for [REDACTED:email]` |
| `quote for RUT 12.345.678-5 created` | `quote for RUT [REDACTED:rut] created` |
| `password=hunter2 rejected` | `password=[REDACTED:secret] rejected` |
| `paid with card 4111 1111 1111 1111` | `paid with card [REDACTED:card]` |
| `session eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.abcDEF123 expired` | `session [REDACTED:jwt] expired` |
| `order 1234567890123456 shipped` | `order 1234567890123456 shipped` |

La última fila no es una tarjeta: sus dígitos no pasan la suma de verificación, así que se deja tal cual. El mismo enmascarado se aplica a los valores de texto de la metadata.

## Ejemplos avanzados

### Más metadata

Solo se envían las claves de la lista `metadata` (más `mfa`, `line` y `crash_reason`, siempre). `metadata: :all` no se acepta: lo que se envía se decide a propósito.

```elixir
config :low_telemetry_client,
  url: System.get_env("LT_URL"),
  token: System.get_env("LT_TOKEN"),
  metadata: [:request_id, :client_ip, :user_id]

# en un plug, una vez por petición
Logger.metadata(client_ip: conn.remote_ip, user_id: current_user.id)
```

Cada clave queda como un campo de la columna `meta`:

```sql
SELECT message FROM logs WHERE meta ->> 'user_id' = 42;
SELECT meta ->> 'client_ip' AS client_ip, count(*) FROM logs GROUP BY client_ip;
```

### Tus propias reglas de enmascarado

```elixir
config :low_telemetry_client,
  url: System.get_env("LT_URL"),
  token: System.get_env("LT_TOKEN"),
  redact: [account: ~r/ACC-\d+/, phone: ~r/\+56 ?9 ?\d{4} ?\d{4}/]
```

| Lo que la app registra | Lo que se envía |
|---|---|
| `refund to ACC-99812, call +56 9 1234 5678` | `refund to [REDACTED:account], call [REDACTED:phone]` |

### Líneas que no deben salir de la app

```elixir
Logger.debug("raw partner response: #{inspect(body)}", low_telemetry_skip: true)
```

Sigue apareciendo en la consola; no se envía.

### Una app que loguea mucho

```elixir
config :low_telemetry_client,
  url: System.get_env("LT_URL"),
  token: System.get_env("LT_TOKEN"),
  flush_interval_ms: 500,   # enviar dos veces por segundo
  batch_size: 1_000,        # peticiones más grandes
  max_buffer: 50_000        # aguantar una caída más larga, a cambio de memoria
```

Para saber si alguna vez se descartaron líneas, pregúntale al colector:

```sql
SELECT datetime(ts / 1000000, 'unixepoch') AS at, message FROM logs WHERE message LIKE 'low_telemetry dropped%';
```

## Opciones

| Opción | Por defecto | |
|---|---|---|
| `metadata` | `[:request_id]` | Claves de metadata que se envían |
| `redact` | `[]` | Patrones extra de enmascarado, como `nombre: regex` |
| `host` | nombre del nodo | Valor de la columna `host` |
| `flush_interval_ms` | `1000` | Cada cuánto se envía |
| `batch_size` | `500` | Líneas por envío |
| `max_buffer` | `10000` | Líneas en espera antes de descartar |
| `max_message_bytes` | `32000` | Largo máximo de un mensaje |
| `receive_timeout_ms` | `10000` | Espera máxima por la respuesta del colector |
