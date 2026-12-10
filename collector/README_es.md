# collector

*[English](README.md)*

El servicio que recibe los logs. Su contrato HTTP está en [../contract/README.md](../contract/README.md);
cómo se despliega, en [../deploy/droplet-setup_es.md](../deploy/droplet-setup_es.md).

Se configura solo con variables de entorno, documentadas en `Collector.Config.from_env!/1` y en
[../deploy/collector.env.example](../deploy/collector.env.example). Si algo falta o es inválido, no arranca.

```sh
mix lt.gen_key k1           # una llave maestra nueva, para LT_KEYS
mix lt.gen_token shop   # un token para una app y su hash para LT_TOKEN_HASHES
mix test
```

Se compila contra la librería SQLCipher del sistema (`libsqlcipher-dev` en Debian, `brew install sqlcipher pkg-config` en macOS);
al arrancar comprueba que realmente está cifrando y que tiene FTS5.
