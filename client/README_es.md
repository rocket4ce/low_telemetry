# low_telemetry_client

*[English](README.md)*

Envía los logs de una app Phoenix al colector de low_telemetry. Es un handler de `:logger`: la app sigue usando `Logger` como siempre.

## Instalación

```elixir
# mix.exs
{:low_telemetry_client, git: "<url del repo low_telemetry>", sparse: "client"}

# config/runtime.exs (producción)
config :low_telemetry_client,
  url: System.get_env("LT_URL"),
  token: System.get_env("LT_TOKEN"),
  metadata: [:request_id, :client_ip]
```

`LT_URL` es `https://logs.<dominio>/api/ingest` y `LT_TOKEN` es el token de esa app (variable de tipo SECRET en App Platform).

- Sin `url` ni `token`: apagado, no instala nada.
- Con solo uno de los dos, o con una URL `http://` que no sea local: la app no arranca. Es preferible a perder logs sin enterarse.

## Qué hace

- Solo envía la metadata de la lista `metadata` (más `mfa`, `line` y `crash_reason`). `metadata: :all` no se acepta.
- Enmascara antes de enviar: correos, RUT, `Bearer …`, JWT, valores de `password=`, `token:`, `api_key=`, etc., y números de tarjeta válidos.
  Aparecen como `[REDACTED:email]`, `[REDACTED:rut]`, …
- Agrupa las líneas y las envía cada segundo, o antes si se juntan 500.
- Nunca frena a la app: si el colector no responde, guarda hasta 10 000 líneas; pasado eso descarta y cuenta.
  Cuando el colector vuelve, envía lo guardado y una línea `low_telemetry dropped N log events`.
- Al apagarse la app hace un último envío.
- Si el propio cliente falla una y otra vez, se detiene y deja un aviso en la consola. No bota la app.

## Opciones

| Opción | Por defecto | |
|---|---|---|
| `metadata` | `[:request_id]` | Claves de metadata que se envían |
| `redact` | `[]` | Patrones extra: `[cuenta: ~r/CTA-\d+/]` |
| `host` | nombre del nodo | Valor de la columna `host` |
| `flush_interval_ms` | `1000` | Cada cuánto se envía |
| `batch_size` | `500` | Líneas por envío |
| `max_buffer` | `10000` | Líneas en espera antes de descartar |
| `max_message_bytes` | `32000` | Largo máximo de un mensaje |
| `receive_timeout_ms` | `10000` | Espera máxima por la respuesta del colector |

Para que una línea no se envíe: `Logger.info("…", low_telemetry_skip: true)`.
