# Portal relay

A relay for Portal live sessions. It
passes end-to-end encrypted frames between a host (the computer running an
agent session) and its guests (phones running Portal). It never sees what's
inside: every payload is sealed before it reaches the relay.

You don't need it for omp. Portal joins omp sessions through omp's own relay.
This relay is for Portal's coming support of other agents (pi, opencode,
Claude Code, Codex), and for anyone who wants to run their own relay. A public
instance runs at `wss://relay.genericjam.com` for people who can't run one.

It speaks the same relay contract as omp's Collab relay (see
[The relay contract](#the-relay-contract)). It's a small Elixir app: one
process per WebSocket, the room lives in its host's process, and nothing is
written to disk.

## Run your own relay

### What you need

- A server with a public IP, Docker and Docker Compose. Or a Fly.io account
  (see [On Fly.io](#on-flyio)).
- A domain name for the relay, say `relay.example.com`, with a DNS `A` record
  (and `AAAA` if the server has IPv6) pointing at the server.
- Ports 80 and 443 open to the internet. Caddy needs port 80 to get the
  certificate from Let's Encrypt.

### With Docker Compose and Caddy

`docker-compose.yml` runs the relay behind Caddy, which gets and renews the
TLS certificate on its own.

```sh
git clone <this repo> portal-relay && cd portal-relay
cp .env.example .env
# Edit .env: set RELAY_DOMAIN=relay.example.com, and ACME_EMAIL if you
# want certificate expiry notices.
docker compose up -d
```

A minute later the relay answers at `wss://relay.example.com`. Nothing else to
edit: the Caddyfile reads the domain from the environment. The relay's own
port isn't published, only Caddy's 80 and 443.

To update: `git pull && docker compose up -d --build`. The certificates live
in the `caddy_data` volume, so they survive rebuilds. Open rooms close on a
restart and every client reconnects on its own.

### On Fly.io

Fly runs the Docker image and handles TLS.

```sh
fly launch --copy-config --no-deploy --name your-relay-name
fly deploy --ha=false
```

`fly.toml` holds the settings. Its `app` value is a placeholder:
`fly launch --copy-config` replaces it with your app's name. The relay is
then at `wss://your-relay-name.fly.dev`. For your own domain, run
`fly certs add relay.example.com` and follow what it says about DNS.

Run exactly one machine (`--ha=false`, or `fly scale count 1`). Rooms live in
the relay's memory. With two machines a host and its guests can land on
different ones and never meet.

### Check that it works

From a checkout of this repo, with Elixir installed:

```sh
mix deps.get
mix relay.smoke wss://relay.example.com
```

It opens a host and a guest on a random room and checks each part of the
contract: the 4004 and 4009 refusals, peer-joined, frames both ways with the
right peer ids, peer-left, and room-closed with 4001. It stops at the first
failure.

Without Elixir:

```sh
curl https://relay.example.com/healthz          # ok
websocat 'wss://relay.example.com/r/smoketest0123?role=guest'
# closes at once with 4004: there is no such room
```

### Point Portal at it

On each computer that runs `mix portal.host`, in the Portal checkout:

```sh
mix portal.pair --new --relay wss://relay.example.com
```

Add `--fallback wss://other.relay.example` to name another Portal relay to try
when yours is down. Then pair each phone again with the new QR. The relay
travels in the QR code, so the app needs no setting. `--new` makes a new
pairing code: phones paired before must pair again.

## Settings

Every setting is an environment variable with a default. A bare start works.
A value the relay can't use stops it at boot with a message naming the
variable.

| Variable | Default | Meaning |
| --- | --- | --- |
| `PORT` | `4000` | TCP port to listen on |
| `BIND_ADDRESS` | `0.0.0.0` | Address to listen on. Use `127.0.0.1` behind a proxy on the same host |
| `MAX_FRAME_BYTES` | `2097152` (2 MiB) | Largest WebSocket frame, or fragmented message, accepted |
| `MAX_GUESTS_PER_ROOM` | `32` | Guests one room holds at once |
| `MAX_ROOMS` | `2000` | Rooms open at once |
| `MAX_CONNECTIONS_PER_IP` | `64` | Open WebSockets from one client IP |
| `UPGRADE_BURST` | `60` | WebSocket connections one IP may open in a burst |
| `UPGRADE_RATE_PER_MINUTE` | `120` | How fast that allowance refills |
| `PING_INTERVAL_SECONDS` | `10` | How often the relay pings each socket |
| `SILENCE_TIMEOUT_SECONDS` | `30` | A socket that sent nothing for this long, pongs included, is dropped |
| `ROOM_IDLE_TIMEOUT_SECONDS` | `86400` | A room no guest was in for this long is closed. `0` keeps rooms forever |
| `TRUST_PROXY` | `false` | `true`: read the client IP from `Fly-Client-IP` or `X-Forwarded-For`. `cloudflared`: from `Cf-Connecting-Ip` (see [Behind a proxy](#behind-a-proxy)) |
| `STATS_TOKEN` | unset | Turns on `GET /stats` for this bearer token |
| `ASSETLINKS_FILE` | unset | File served at `/.well-known/assetlinks.json` |
| `APPLE_APP_SITE_ASSOCIATION_FILE` | unset | File served at `/.well-known/apple-app-site-association` |
| `LOG_LEVEL` | `info` | `debug` also logs rooms opening and closing |

With Docker Compose, put them in `.env`. On Fly, in `fly.toml` under `[env]`,
or `fly secrets set STATS_TOKEN=…` for the token.

### What the limits do

- **Frame size.** omp sends chunks of up to 512 KB plus envelope and
  encryption overhead. 2 MiB leaves room for that. A bigger frame closes the
  socket with 1009.
- **Guests per room.** The next guest is refused with close 4029 (room full).
- **Rooms.** Past `MAX_ROOMS` a new host gets HTTP 503 with `Retry-After`.
  The client sees a failed connection and retries later.
- **Per-IP connections and upgrade rate.** Past either, the upgrade gets HTTP
  429 with `Retry-After`. Several people behind one NAT share one IP: raise
  `MAX_CONNECTIONS_PER_IP` if that's your case. An IPv6 client counts by its
  /64, since it can pick a fresh address in it for each connection.
- **Silence.** The relay pings every socket every `PING_INTERVAL_SECONDS`.
  One that sent nothing, not even a pong, for `SILENCE_TIMEOUT_SECONDS` is
  dropped. With the defaults a host whose network vanished is gone 30 to
  40 seconds later, its guests get room-closed, and a reconnecting host can
  claim the room again. Until then its reconnect is refused with 4009, which
  omp and Portal hosts retry.
- **Slow guests.** A guest that falls more than 256 frames behind is
  disconnected, so it can't hold the host's frames in memory. It reconnects.
- **Idle rooms.** A room with no guest for `ROOM_IDLE_TIMEOUT_SECONDS` is
  closed with 1001. Its host reconnects and opens it again. A room whose host
  is gone is freed at once: the room lives in the host's process.

### Behind a proxy

`TRUST_PROXY=true` makes the relay take the client IP from `Fly-Client-IP`,
or else from the last entry of `X-Forwarded-For` (the one your proxy added).
Turn it on only when the proxy is the only way in. Otherwise a client could
send its own header and dodge the per-IP limits. Both `docker-compose.yml`
and `fly.toml` set it, and neither exposes the relay directly.

Without Docker, run the release and Caddy on the same host:

```sh
MIX_ENV=prod mix release
BIND_ADDRESS=127.0.0.1 TRUST_PROXY=true _build/prod/rel/portal_relay/bin/portal_relay start
RELAY_DOMAIN=relay.example.com caddy run --config Caddyfile
```

The Caddyfile proxies to `localhost:4000` unless `RELAY_UPSTREAM` says
otherwise. For expiry notices set `ACME_EMAIL_OPTION="email you@example.com"`.

#### Behind a Cloudflare tunnel

With `cloudflared` on the same host forwarding to the relay, set
`BIND_ADDRESS=127.0.0.1 TRUST_PROXY=cloudflared`. The relay then takes the
client IP from `Cf-Connecting-Ip`, which Cloudflare's edge sets itself, and
only on connections from loopback, where the tunnel connects from. It ignores
`Fly-Client-IP` and `X-Forwarded-For` in this mode: through Cloudflare a client
can put its own values in those. Cloudflare closes a WebSocket idle for 100
seconds; the relay's pings (every `PING_INTERVAL_SECONDS`) keep rooms open past
that.

Two things this mode trusts. Every process on the host that can reach the
relay over loopback can set `Cf-Connecting-Ip`, so make the tunnel the only
local client. And `cloudflared` must really be on the same host: from a
separate container its connections come from a bridge address, the header is
ignored, and every user shares the tunnel's one IP and its limits.

## HTTP endpoints

| Path | Answer |
| --- | --- |
| `GET /r/<roomId>?role=host\|guest` | The relay WebSocket (below) |
| `GET /healthz` | `200 ok` |
| `GET /stats` | `{"rooms":N,"connections":N}`, with `Authorization: Bearer $STATS_TOKEN`. 404 when `STATS_TOKEN` is unset, 401 for a wrong token |
| `GET /.well-known/assetlinks.json` | The `ASSETLINKS_FILE`, or 404 |
| `GET /.well-known/apple-app-site-association` | The `APPLE_APP_SITE_ASSOCIATION_FILE`, or 404 |

### The well-known files

These let an `https://` link on the relay's domain open Portal directly, as an
Android App Link or an iOS Universal Link. They are optional, and their
content is up to you. They only work for the domain a Portal build was made
with, since the app declares that domain. A self-hosted relay doesn't need
them: Portal's `portal://` pairing QR works with any relay.

With Docker Compose, put the files in `./well-known`, uncomment the
`volumes` lines of the `relay` service, and set in `.env`:

```sh
ASSETLINKS_FILE=/well-known/assetlinks.json
APPLE_APP_SITE_ASSOCIATION_FILE=/well-known/apple-app-site-association
```

## The relay contract

The same contract as omp's Collab relay. Clients built for one work with the
other.

- `GET /r/<roomId>?role=host|guest` upgrades to a WebSocket. A room id is 10
  to 64 characters of `A-Z a-z 0-9 _ -`. Any other path or role gets 404.
- The host creates the room. A second host for a live room is closed with
  **4009**. A guest joining a room that doesn't exist is closed with **4004**.
  A guest joining a full room is closed with **4029**.
- Guests get peer ids 1, 2, 3, … in the order they join, never reused within
  a room.
- Every binary frame starts with a 4-byte big-endian envelope, the peer id.
  - From the host: peer id 0 goes to every guest, peer id N to guest N only.
    The frame is forwarded unchanged.
  - From a guest: the relay overwrites the envelope with the guest's peer id,
    then forwards the frame to the host.
  - Frames shorter than 4 bytes, and TEXT frames from clients, are dropped.
- The relay tells the host about guests with TEXT frames:
  `{"t":"peer-joined","peer":N}` and `{"t":"peer-left","peer":N}`.
- When the host leaves, every guest gets the TEXT frame `{"t":"room-closed"}`
  and then close **4001**, and the room is gone.
- Payloads are encrypted end to end. The relay never decrypts them.
- Clients ping every 15 seconds and drop a socket silent for 40. The relay
  answers pings and pings on its own (see [Silence](#what-the-limits-do)).

The relay logs no frames, no keys, and room ids only as their first 4
characters (at `LOG_LEVEL=debug`). It doesn't log client IPs. It keeps them in
memory only for the per-IP limits.

## Development

```sh
mix deps.get
mix test
mix format --check-formatted
mix credo --strict
mix run --no-halt            # a relay on port 4000
mix relay.smoke ws://127.0.0.1:4000
```

The tests run real WebSocket clients against a relay on a random port.

### Checking it against omp

omp can host a session on this relay. Write an overlay config, say
`relay.yml`:

```yaml
collab:
  relayUrl: ws://127.0.0.1:4000
```

Then start `omp --config relay.yml` and share the session with `/collab`.
`/collab ws://127.0.0.1:4000` does the same for one session without a config
file. Join it from Portal or from omp's web viewer with the link it prints.

## License

MIT, see [LICENSE](LICENSE).
