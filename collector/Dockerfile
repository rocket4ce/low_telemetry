# The collector's image. Same base images as the Phoenix apps it serves.
#
#   docker build -t low_telemetry_collector collector/
#
ARG ELIXIR_VERSION=1.19.4
ARG OTP_VERSION=28.3
ARG DEBIAN_VERSION=trixie-20260610-slim

ARG BUILDER_IMAGE="docker.io/hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${DEBIAN_VERSION}"
ARG RUNNER_IMAGE="docker.io/debian:${DEBIAN_VERSION}"

FROM ${BUILDER_IMAGE} AS builder

# libsqlcipher-dev: exqlite is compiled against SQLCipher (see mix.exs).
RUN apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    build-essential git ca-certificates pkg-config libsqlcipher-dev \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /app

RUN mix local.hex --force \
  && mix local.rebar --force

ENV MIX_ENV="prod"

COPY mix.exs mix.lock ./
RUN mix deps.get --only $MIX_ENV

RUN mkdir config
COPY config/config.exs config/${MIX_ENV}.exs config/
RUN mix deps.compile

COPY lib lib
RUN mix compile --warnings-as-errors

COPY rel rel
RUN mix release

# The build fails here, and not in production, if the SQLite that was linked
# is not SQLCipher with full-text search.
RUN _build/prod/rel/collector/bin/collector eval 'Collector.LogFile.assert_cipher!()'

FROM ${RUNNER_IMAGE} AS final

RUN apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    libstdc++6 openssl libncurses6 locales ca-certificates tini libsqlcipher1 \
  && rm -rf /var/lib/apt/lists/*

RUN sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen \
  && locale-gen

ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8

WORKDIR "/app"

# A user of its own: the data volume belongs to it and to nobody else.
RUN groupadd --system --gid 10001 collector \
  && useradd --system --uid 10001 --gid collector --home-dir /app --shell /usr/sbin/nologin collector \
  && mkdir /data \
  && chown collector:collector /data /app \
  && chmod 0700 /data

ENV MIX_ENV="prod"
ENV LT_DATA_DIR="/data"
ENV LT_BIND="0.0.0.0"
# No crash dumps: they would hold the process memory, keys included.
ENV ERL_CRASH_DUMP_SECONDS="0"
# The release runs with a read-only root filesystem.
ENV RELEASE_TMP="/tmp"

COPY --from=builder --chown=collector:collector /app/_build/${MIX_ENV}/rel/collector ./

USER collector

VOLUME ["/data"]
EXPOSE 4000

ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["/app/bin/collector", "start"]
