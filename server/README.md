# Tinkeeper server

From the repository root, `just serve` runs it with the development login, `just demo` fills an empty database, and `just check-server` runs all checks. Data goes to `server/data`.

To try passkeys and invites, open it as `http://localhost:8377`. They do not work at `127.0.0.1` or at another address of the same server.

Settings are environment variables:

| Name | Meaning |
|---|---|
| `TINKEEPER_DATA_DIR` | Where the databases and pictures are kept, `data` by default |
| `TINKEEPER_PUBLIC_URL` | Where people reach the server, such as `https://tinkeeper.example.org`. Needed unless the development login is on. Passkeys are bound to this name: **if it changes, everybody needs a new passkey** |
| `TINKEEPER_IOS_APP_URL`, `_ANDROID_APP_URL` | Where to get the apps, shown to people who have just joined |
| `TINKEEPER_OPENFOODFACTS_COPY` | `false` to only use the API of Open Food Facts. By default the server keeps a local copy in the data folder and updates it every day. The first import downloads 1.6 GB. The server page shows its state, and `tinkeeper update-openfoodfacts` updates it by hand |
| `TINKEEPER_DEV_LOGIN` | `true` to sign in without a password. Never on a server that others can reach, and never with real data. It is refused together with a public HTTPS address, or if the server does not listen on this machine only. Its sessions end when the server starts without it |
| `TINKEEPER_OIDC_ISSUER`, `_CLIENT_ID`, `_CLIENT_SECRET` | Optional: Pocket ID, or another OpenID Connect provider, for administrators of the server. The client has to allow the address `<public address>/login/callback` |
| `TINKEEPER_OIDC_NAME` | Its name on the login page, `Pocket ID` by default |
| `TINKEEPER_OIDC_ADMIN_GROUPS` | Groups whose members are administrators of the server, as a JSON list such as `["admins"]`. Nobody else can sign in with it |
| `TZ` | Time zone for dates on the web pages and for what expires soon |
| `FORWARDED_ALLOW_IPS` | Read by uvicorn: address of the HTTPS proxy in front of the server, needed for secure cookies unless it is 127.0.0.1 |

## Households and people

Everyone signs in with a passkey, and gets an account through a link that works once:

    uv run tinkeeper invite                                     # to a new household
    uv run tinkeeper invite --household Home                    # to join one
    uv run tinkeeper invite --household Home --recover Ada      # a new passkey for someone

Administrators of a household make the last two on its settings page, administrators of the server all of them on the server page. The first person in a household is its administrator.

## Pocket ID

It is only for administrators of the server, so it can stay in a private network that the server reaches. On an empty server, the first one to sign in with it gets the first household. Someone who has joined with a passkey can connect it on their account page.

Create a client in Pocket ID with the callback address above, not public, and limit it to the administrators. Put the settings into `server/.env`, which git ignores, and run `just serve-env`:

    TINKEEPER_PUBLIC_URL=https://tinkeeper.example.org
    TINKEEPER_OIDC_ISSUER=https://id.example.org
    TINKEEPER_OIDC_CLIENT_ID=…
    TINKEEPER_OIDC_CLIENT_SECRET=…
    TINKEEPER_OIDC_ADMIN_GROUPS=["admins"]

## Docker

`docker build -t tinkeeper server` makes the image. It runs as a normal user (uid 10001) and keeps everything in `/data`. An example for Docker Compose, with an HTTPS proxy in another container:

    services:
      tinkeeper:
        image: tinkeeper
        restart: unless-stopped
        environment:
          TINKEEPER_PUBLIC_URL: https://tinkeeper.example.org
          FORWARDED_ALLOW_IPS: 172.30.0.2   # the proxy, see below
          TZ: Europe/Zurich
        volumes: [tinkeeper:/data]
        networks: [public]
        mem_limit: 512m
        read_only: true
        tmpfs: [/tmp]
        cap_drop: [ALL]
        security_opt: ["no-new-privileges:true"]
      proxy:
        # …
        networks: {public: {ipv4_address: 172.30.0.2}}
    networks:
      public:
        ipam: {config: [{subnet: 172.30.0.0/24}]}
    volumes:
      tinkeeper:

There are no `ports` on purpose: the server must only be reachable through the proxy. The proxy

- has to pass on the original `Host`. Other names are refused with status 421.
- has to replace `X-Forwarded-For` and `X-Forwarded-Proto` that come from outside, not add to them. Attempts to sign in are limited per address, and without this everyone shares one limit or can make up addresses. The server's log has to show the addresses of the visitors, not that of the proxy.
- should limit the size of requests as well (32 kB is enough) and the time they may take.

The commands run in the container, such as `docker compose exec tinkeeper tinkeeper invite`.

## Backups

`tinkeeper backup` writes a copy of the household database to `backups` in the data folder, or to `--folder`. It works while the server runs. Run it every night with cron or a systemd timer, and copy the result to another machine, where old copies have to be deleted as well. Backups older than 14 days (`--keep`) are deleted, also those that the server makes before it changes the layout of the database. The other files in the data folder are fetched again when they are missing.

To restore one, stop the server, delete `tinkeeper.sqlite3-wal` and `tinkeeper.sqlite3-shm`, put the backup in place of `tinkeeper.sqlite3`, and start it again. The file has to belong to the user of the server (uid 10001 in the container). Links and sessions that were made invalid since the backup work again until they expire, so check the members and withdraw links that are still open.
