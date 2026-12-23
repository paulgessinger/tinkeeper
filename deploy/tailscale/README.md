# Tinkeeper on Tailscale

Runs the server in Docker as a node of its own in a tailnet, with an address such as `https://tinkeeper.<tailnet>.ts.net`. At first only devices in the tailnet reach it. Later the same address can be opened to the internet with Tailscale Funnel, and all passkeys keep working.

| Container | What it does | What it can reach |
|---|---|---|
| `tinkeeper` | The server | Only `proxy` |
| `tailscale` | HTTPS, and passes requests on to the server | The internet and what the host reaches |
| `proxy` | Lets the server fetch data from Open Food Facts, see `proxy/allowed` | The internet and what the host reaches |

A container can normally reach everything that its host can, which includes the home network and the tailnet. The server cannot, so that a break-in there does not spread. No port is opened on the host.

This does not keep data in: the full export of Open Food Facts is in Amazon S3, and the proxy cannot tell its bucket from others in the same region. Someone who has broken into the server could send its data there.

This needs Docker 28 or later. The host has to stay awake.

## Setting it up

1. In the [Tailscale admin console](https://login.tailscale.com/admin/dns), check that MagicDNS and HTTPS certificates are on. The name of the node then appears in public certificate lists.
2. Add a tag to the policy file, so that the node does not have the rights of a person:

       "tagOwners": {"tag:tinkeeper": ["autogroup:admin"]},

   If the policy still has a rule that allows everything from `*`, tagged nodes may connect to all others. Tinkeeper has no way to use that, but `"src": ["autogroup:member"]` is stricter. Check first whether other tagged nodes need the rule.
3. Create an [auth key](https://login.tailscale.com/admin/settings/keys): not reusable, **not ephemeral**, with the tag `tag:tinkeeper`, for one day.
4. Copy `.env.example` to `.env`, and fill in the address and the key. The name has to be free: if there is a `tinkeeper` already, the node becomes `tinkeeper-1`, and the address has to say so. `TINKEEPER_NODE` sets another name.
5. Start it, and remove the key from `.env` once it is connected:

       docker compose pull tailscale
       docker compose up -d --build
       docker compose exec tailscale tailscale status
       docker compose exec tailscale tailscale serve status

6. Open the address, and then make the first administrator:

       docker compose exec tinkeeper tinkeeper setup

The first page can take a minute, while the certificate is made. The first import of Open Food Facts downloads 1.6 GB and takes a while.

**Passkeys are bound to the address.** They stop working if the node or the tailnet is renamed, or if the server moves to a domain of its own. The volume `tinkeeper_tailscale` holds the identity of the node, so keep it.

## Going public

Before that:

- Everything works in the tailnet, on every kind of phone that will be used.
- The server has an administrator with passkeys on two devices.
- Backups are made every night and one was restored, see below.

Then allow Funnel for this node only, in the policy file:

    "nodeAttrs": [{"target": ["tag:tinkeeper"], "attr": ["funnel"]}],

Set `TINKEEPER_VISIBLE_TO=public` in `.env` and run `docker compose up -d`. It can take ten minutes until the address works everywhere.

Check from a phone without Tailscale that the page opens. `docker compose exec tailscale tailscale funnel status` only shows what this node wants, not whether the policy allows it. Also check that `docker compose logs tinkeeper` shows the public address of the phone and not `172.30.77.2`. If not, all visitors share one limit for signing in.

To close it again, set `TINKEEPER_VISIBLE_TO=tailnet` and run `docker compose up -d`. Check from the phone that the page is gone.

## Keeping it running

**Updates.** On the public internet they matter. For Tinkeeper after a `git pull`, and for the rest about once a week:

    docker compose build --pull --no-cache && docker compose pull tailscale && docker compose up -d

**Backups.** Every night, for example with cron, and with the folder on another machine or copied there. Nobody else should be able to read it (`chmod 700`):

    cd /path/to/deploy/tailscale
    docker compose exec -T tinkeeper tinkeeper backup
    docker compose cp tinkeeper:/data/backups/. /path/to/backups/
    find /path/to/backups -name 'tinkeeper-*.sqlite3' -mtime +14 -delete

**Restoring one.** The container of the server has no rights to change owners, so another one does it:

    docker compose stop tinkeeper
    docker run --rm -v tinkeeper_data:/data -v /path/to/backups:/backups:ro alpine sh -c '
      rm -f /data/tinkeeper.sqlite3-wal /data/tinkeeper.sqlite3-shm &&
      cp /backups/tinkeeper-2026-12-23.sqlite3 /data/tinkeeper.sqlite3 &&
      chown 10001:10001 /data/tinkeeper.sqlite3'
    docker compose up -d

Everything is then as it was at that time, also who is an administrator, of the server too, and which links and passkeys work. Check the members and the open links.
