# Tinkeeper server

From the repository root, `just serve` runs it with the development login, `just demo` fills an empty database, and `just check-server` runs all checks. Data goes to `server/data`. All of them need [Rust](https://rustup.rs) for the rules in `rules/`, which uv builds when they have changed. The checks and `just serve-env` also build the program that fills the local copy of Open Food Facts, in `importer`.

`just reader` makes what the browser needs to read expiry dates, see `reader/README.md`. Without it, the page for scanning only reads barcodes. The Docker image contains it.

To look up products with `just serve`, which has no local copy of Open Food Facts, set `TINKEEPER_OPENFOODFACTS_CONTACT` to your email address, see below. Without it, all new barcodes go to the inbox without a name.

To try passkeys and invites, open it as `http://localhost:8377`. They do not work at `127.0.0.1` or at another address of the same server.

Settings are environment variables:

| Name | Meaning |
|---|---|
| `TINKEEPER_DATA_DIR` | Where the databases and pictures are kept, `data` by default |
| `TINKEEPER_PUBLIC_URL` | Where people reach the server, such as `https://tinkeeper.example.org`. Needed unless the development login is on. Passkeys are bound to this name: **if it changes, everybody needs a new passkey** |
| `TINKEEPER_IOS_APP_URL`, `_ANDROID_APP_URL` | Where to get the apps, shown to people who have just joined |
| `TINKEEPER_OPENFOODFACTS_CONTACT` | The email address of whoever runs this server, such as `you@example.org`. Open Food Facts asks for one in every request to its API, to reach you if the server causes trouble there. **Without it, the API is not asked**: a barcode that the local copy lacks goes to the inbox without a name, until the address is set. The server says so in its log when it starts, and on the server page. Everything else works without it. If it is set, it is also sent when pictures and the local copy are downloaded, and to nobody else |
| `TINKEEPER_OPENFOODFACTS_COPY` | `false` to only use the API of Open Food Facts, which needs the address above. By default the server keeps a local copy in the data folder and updates it every day. The first import downloads 1.6 GB. The server page shows its state, and `tinkeeper update-openfoodfacts` updates it by hand |
| `TINKEEPER_OPENFOODFACTS_IMPORTER` | The program that fills this copy, `tinkeeper-offimport` by default. The Docker image contains it, and `just serve-env` sets this to the one it builds |
| `TINKEEPER_OPENFOODFACTS_DOWNLOADS` | Only for development: a folder in which the server keeps the export of Open Food Facts itself, 1.6 GB. A server with an empty data folder, or after a change of the copy's tables, then reads it from there instead of downloading it. Several servers can share the folder. The daily update replaces the file when it is too old, about every two weeks. Not set by default, and of no use for a server in real use, which rarely needs the export |
| `TINKEEPER_DEV_LOGIN` | `true` to sign in without a password. Never on a server that others can reach, and never with real data. It is refused together with a public HTTPS address, or if the server does not listen on this machine only. Its sessions end when the server starts without it, but not those of people who were invited during it: start a public server with an empty database |
| `TZ` | Time zone for dates on the web pages and for what expires soon |
| `FORWARDED_ALLOW_IPS` | Read by uvicorn: address of the HTTPS proxy in front of the server, needed for secure cookies unless it is 127.0.0.1 |

## Households and people

Everyone signs in with a passkey, and gets an account through a link that works once. The first link is for the administrator of the server, who gets a household as well:

    uv run tinkeeper setup

It works for 24 hours, and only while the server has no administrator. Add a second passkey on another device afterwards, on the account page: whoever has a passkey of an administrator of the server controls the server.

    uv run tinkeeper invite                                     # to a new household
    uv run tinkeeper invite --household Home                    # to join one
    uv run tinkeeper invite --household Home --recover Ada      # a new passkey for someone
    uv run tinkeeper server-admin Ada --household Home          # make someone administrator of the server, with a new passkey
    uv run tinkeeper server-admin Ada --household Home --remove

Administrators of a household make the links to it on its settings page, administrators of the server all links on the server page. The first person in a household is its administrator. Everyone else only sees the locations on the settings page. The server page asks for a passkey again if the last time was more than 10 minutes ago. So does everything that decides who has access: links, roles, members and passkeys.

Some things only work with these commands: making someone administrator of the server, and removing one or giving them a new passkey. An administrator who lost all passkeys gets back in with `--recover`.

The commands need the same settings as the server. To keep those in a file, put them into `server/.env`, which git ignores, use `just serve-env`, and run the commands with `uv run --env-file .env tinkeeper …`:

    TINKEEPER_PUBLIC_URL=https://tinkeeper.example.org
    TINKEEPER_OPENFOODFACTS_CONTACT=you@example.org

## Docker

`docker build -t tinkeeper -f server/Dockerfile .` in the repository root makes the image. It runs as a normal user (uid 10001) and keeps everything in `/data`.

### In a tailnet, for trying things out

`compose.yaml` keeps a server running that only your tailnet reaches, at `https://tinkeeper.<tailnet>.ts.net`. A second container joins the tailnet under that name and provides HTTPS, which passkeys need. MagicDNS and HTTPS certificates have to be on in the [admin console](https://login.tailscale.com/admin/dns).

Put the address and your email address for Open Food Facts into `server/.env`, let the server into the tailnet with the link that the first command prints, start it, and make the first administrator:

    TINKEEPER_PUBLIC_URL=https://tinkeeper.<tailnet>.ts.net
    TINKEEPER_OPENFOODFACTS_CONTACT=you@example.org

    just join-tailnet
    just up
    cd server && docker compose exec tinkeeper tinkeeper setup

To keep the export of Open Food Facts outside of the container, also set `TINKEEPER_OPENFOODFACTS_DOWNLOADS` there, to a folder of this machine that user 10001 can write to. It is mounted as `/downloads`.

If the tailnet already has a `tinkeeper`, the new one is called `tinkeeper-1`, and the address has to say so. The admin console shows the name. Turn off key expiry for it there, or it has to join again after some months.

The server starts again by itself together with Docker. `just up` also updates it to the current code. `docker compose down -v` deletes it with its data and its place in the tailnet.

Do not open it with Tailscale Funnel: a container can reach the home network and the tailnet like its host.

### On the internet

An example for Docker Compose, with an HTTPS proxy in another container:

    services:
      tinkeeper:
        image: tinkeeper
        restart: unless-stopped
        environment:
          TINKEEPER_PUBLIC_URL: https://tinkeeper.example.org
          TINKEEPER_OPENFOODFACTS_CONTACT: you@example.org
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
- should limit the size of requests as well (32 kB is enough, but 20 MB for `/settings/import`) and the time they may take (2 minutes for that one).

The commands run in the container, such as `docker compose exec tinkeeper tinkeeper setup`.

## Backups

These are for the whole server. A single household can be exported and imported on the settings page, see `api/export.md`.

`tinkeeper backup` writes a copy of the household database to `backups` in the data folder, or to `--folder`. It works while the server runs. Run it every night with cron or a systemd timer, and copy the result to another machine, where old copies have to be deleted as well. Backups older than 14 days (`--keep`) are deleted, also those that the server makes before it changes the layout of the database. The other files in the data folder are fetched again when they are missing.

To restore one, stop the server, delete `tinkeeper.sqlite3-wal` and `tinkeeper.sqlite3-shm`, put the backup in place of `tinkeeper.sqlite3`, and start it again. The file has to belong to the user of the server (uid 10001 in the container). Links and sessions that were made invalid since the backup work again until they expire, so check the members and withdraw links that are still open. People are also administrators again, of the server too, if they were at that time.
