# collector

*[Español](README_es.md)*

The service that receives the logs. Its HTTP contract is in [../contract/README.md](../contract/README.md);
how it is deployed, in [../deploy/droplet-setup.md](../deploy/droplet-setup.md).

It is configured with environment variables only, documented in `Collector.Config.from_env!/1` and in
[../deploy/collector.env.example](../deploy/collector.env.example). If one is missing or invalid, it does not start.

```sh
mix lt.gen_key k1           # a new master key, for LT_KEYS
mix lt.gen_token shop   # a token for an app and its hash for LT_TOKEN_HASHES
mix test
```

It is built against the system's SQLCipher library (`libsqlcipher-dev` on Debian, `brew install sqlcipher pkg-config` on macOS);
at boot it checks that it really is encrypting and that FTS5 is available.
