# portal-relay: agent notes

The README covers what the relay does, its settings and how to run it. This
file is for working on the repo and on the public instance.

## Checks before a commit

```sh
mise exec -- mix test
mise exec -- mix format --check-formatted
mise exec -- mix credo --strict
```

## Deployment: the public instance, wss://relay.genericjam.com

It runs on Kevin's Mac, behind its own Cloudflare tunnel (not the main
genericjam tunnel, which is a system daemon). Both parts are user
LaunchAgents with `KeepAlive`.

| Part | Where |
| --- | --- |
| Relay job | `com.genericjam.portal-relay`, `~/Library/LaunchAgents/com.genericjam.portal-relay.plist` (mode 600: holds `STATS_TOKEN`) |
| Relay process | the prod release `~/code/portal-relay/_build/prod/rel/portal_relay/bin/portal_relay start`, on `127.0.0.1:8040` |
| Relay settings | the plist's `EnvironmentVariables`: `PORT=8040`, `BIND_ADDRESS=127.0.0.1`, `TRUST_PROXY=cloudflared`, `RELEASE_DISTRIBUTION=none`, `STATS_TOKEN`; the limits are the defaults |
| Relay log | `~/Library/Logs/portal-relay.log` |
| Tunnel job | `com.cloudflare.cloudflared.relay`, `~/Library/LaunchAgents/com.cloudflare.cloudflared.relay.plist` |
| Tunnel config | `~/.cloudflared/relay.yml`; tunnel `relay-genericjam` (`b458d0ed-2f0b-497a-977d-0b689dcb08be`), credentials `~/.cloudflared/b458d0ed-2f0b-497a-977d-0b689dcb08be.json` |
| Tunnel log | `~/Library/Logs/cloudflared.relay.log` |
| DNS | `relay.genericjam.com` CNAME to the tunnel (`cloudflared tunnel route dns`, origin cert `~/.cloudflared/cert-genericjam.com.pem`) |

Deploy a change (main is what runs):

```sh
cd ~/code/portal-relay && git pull
MIX_ENV=prod mise exec -- mix release --overwrite
launchctl kickstart -k gui/$(id -u)/com.genericjam.portal-relay
mise exec -- mix relay.smoke wss://relay.genericjam.com
```

Open rooms close on a restart; hosts and guests reconnect on their own.

- Restart the tunnel: `launchctl kickstart -k gui/$(id -u)/com.cloudflare.cloudflared.relay`
- Settings changed in a plist: `launchctl bootout gui/$(id -u)/<label>`, then
  `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/<label>.plist`
- Health: `curl https://relay.genericjam.com/healthz`. Counts: `/stats` with
  the plist's token as a bearer token (never print or commit it).
