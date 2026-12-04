# Builds the relay as a Mix release, then copies it into a small Debian image
# that runs it as an unprivileged user.
#
#   docker build -t portal-relay .
#   docker run -p 4000:4000 portal-relay
#
# The builder and runner must share a Debian release, so the release finds the
# same system libraries it was built against. Newer tags:
# https://hub.docker.com/r/hexpm/elixir/tags
ARG ELIXIR_VERSION=1.20.4
ARG OTP_VERSION=29.1.2
ARG DEBIAN_VERSION=trixie-20261027-slim

ARG BUILDER_IMAGE="hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${DEBIAN_VERSION}"
ARG RUNNER_IMAGE="debian:${DEBIAN_VERSION}"

FROM ${BUILDER_IMAGE} AS builder

WORKDIR /app
ENV MIX_ENV=prod

RUN mix local.hex --force && mix local.rebar --force

# Dependencies first, so a code change doesn't refetch them.
COPY mix.exs mix.lock ./
RUN mix deps.get --only prod
COPY config/config.exs config/
RUN mix deps.compile

COPY lib lib
COPY config/runtime.exs config/
RUN mix release

FROM ${RUNNER_IMAGE}

RUN apt-get update \
  && apt-get install -y --no-install-recommends libstdc++6 openssl libncurses6 libsctp1 ca-certificates \
  && rm -rf /var/lib/apt/lists/*

# RELEASE_TMP: the release writes its boot config there, and /app is read-only
# to the relay user. RELEASE_DISTRIBUTION=none: no Erlang distribution port.
ENV LANG=C.UTF-8 \
  PORT=4000 \
  RELEASE_TMP=/tmp \
  RELEASE_DISTRIBUTION=none

RUN useradd --system --uid 10001 --no-create-home --shell /usr/sbin/nologin relay

WORKDIR /app
COPY --from=builder /app/_build/prod/rel/portal_relay ./

USER relay
EXPOSE 4000
CMD ["/app/bin/portal_relay", "start"]
