# collector

*[English](README.md)*

El servicio que recibe los logs. Su contrato HTTP está en [../contract/README.md](../contract/README.md); cómo se despliega, en [../deploy/droplet-setup_es.md](../deploy/droplet-setup_es.md).

## Cómo funciona

Un proceso escritor por app es dueño del archivo del día de esa app, así que las escrituras a un archivo nunca chocan. Todo lo que toca el bucket ocurre en segundo plano, fuera de la petición.

```mermaid
flowchart LR
    REQ["POST /api/ingest"] --> RT["Router<br/>token, límites, lectura"]
    RT --> W1["Writer shop"]
    RT --> W2["Writer backoffice"]
    RT --> W3["Writer billing"]
    W1 & W2 & W3 --> FS[("Un archivo por app y por día")]
    MT["Maintenance<br/>cada 10 s y cada minuto"] -- "lee las filas nuevas" --> FS
    MT -- "journal, archivo" --> ST["Almacén de objetos"]
    MT -- "borra archivos viejos ya archivados" --> FS
    RC["Recovery<br/>al arrancar"] -- "lee el journal" --> ST
    RC -- "reconstruye archivos perdidos" --> FS
```

Qué recibe una petición de vuelta:

```mermaid
flowchart TD
    R["Petición"] --> T{"¿Token conocido?"}
    T -- no --> S401["401"]
    T -- "sí" --> Z{"¿Dentro de los límites?<br/>5 MB, 5000 líneas"}
    Z -- no --> S413["413"]
    Z -- "sí" --> V{"¿Cuántas líneas son válidas?"}
    V -- ninguna --> S400["400<br/>accepted 0, rejected n"]
    V -- algunas --> S200["200<br/>accepted n, rejected m<br/>las válidas se escriben"]
    V -- todas --> S204["204<br/>todo está en disco"]
```

Si las líneas no se pueden escribir, la respuesta es `503`: envíalas de nuevo.

## Correrlo en local

Se compila contra la librería SQLCipher del sistema (`libsqlcipher-dev` en Debian, `brew install sqlcipher pkg-config` en macOS); al arrancar comprueba que realmente está cifrando y que tiene FTS5.

```sh
export LT_KEYS="k1:$(openssl rand -base64 32)" LT_ACTIVE_KID=k1
export LT_TOKEN_HASHES="shop:$(printf '%s' dev-token | openssl dgst -sha256 -r | cut -d' ' -f1)"
export LT_DATA_DIR="$PWD/tmp/data" LT_LOCAL_STORE_DIR="$PWD/tmp/store" PORT=4000
mix run --no-halt
```

`LT_LOCAL_STORE_DIR` hace de bucket, solo para desarrollo. Todas las variables están documentadas en `Collector.Config.from_env!/1` y en [../deploy/collector.env.example](../deploy/collector.env.example); si falta una o es inválida, el colector no arranca.

## Ejemplo simple

Una línea, con el token de la receta de arriba:

```sh
curl -i http://127.0.0.1:4000/api/ingest \
  -H "Authorization: Bearer dev-token" -H "Content-Type: application/x-ndjson" \
  --data-binary "{\"ts\":$(date +%s)000000,\"level\":\"info\",\"msg\":\"hello from curl\"}"
```

`204 No Content`: la línea está en disco, en `tmp/data/shop/<hoy>.k1.db`. Ese archivo está cifrado: `strings` sobre él no muestra nada legible.

## Ejemplos avanzados

Un lote comprimido, como lo envía la librería cliente:

```sh
gzip -c lines.ndjson | curl -i http://127.0.0.1:4000/api/ingest \
  -H "Authorization: Bearer dev-token" -H "Content-Type: application/x-ndjson" \
  -H "Content-Encoding: gzip" --data-binary @-
```

Un lote con una línea buena y otra sin `ts`: la buena se guarda y la respuesta lo dice.

```
HTTP/1.1 200 OK
{"rejected":1,"accepted":1}
```

Nada válido en el cuerpo:

```
HTTP/1.1 400 Bad Request
{"rejected":1,"accepted":0}
```

Sin token, o con uno que el colector no conoce: `401`, con cuerpo vacío. La app a la que pertenece una línea la decide solo el token; nada en la petición puede elegirla.

Leer lo que se escribió, sin detener el colector, desde otra terminal con las mismas variables:

```sh
mix run --no-start -e 'Collector.Query.run("shop", "SELECT level, message FROM logs ORDER BY id DESC LIMIT 5")'
```

## Llaves y tokens

```sh
mix lt.gen_key k1           # una llave maestra nueva, para LT_KEYS
mix lt.gen_token shop   # un token para una app y su hash para LT_TOKEN_HASHES
```

## Tests

```sh
mix test
```

Los tests corren un colector real contra un directorio temporal: HTTP real, archivos cifrados reales, un disco perdido, un journal alterado. En el [README principal](../README_es.md#desarrollo) están los que necesitan un servidor S3.
