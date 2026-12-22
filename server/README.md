# Tinkeeper server

From the repository root, `just serve` runs it with the development login, `just demo` fills an empty database, and `just check-server` runs all checks. Data goes to `server/data`.

Settings are environment variables:

| Name | Meaning |
|---|---|
| `TINKEEPER_DATA_DIR` | Where the databases and pictures are kept, `data` by default |
| `TINKEEPER_OPENFOODFACTS_COPY` | `false` to only use the API of Open Food Facts. By default the server keeps a local copy in the data folder and updates it every day. The first import downloads 1.6 GB. The settings page shows its state, and `tinkeeper update-openfoodfacts` updates it by hand |
| `TINKEEPER_DEV_LOGIN` | `true` to sign in without a password. Never on a server that others can reach. Its sessions end when the server starts without it |
| `TINKEEPER_OIDC_ISSUER`, `_CLIENT_ID`, `_CLIENT_SECRET` | Pocket ID, or another OpenID Connect provider. The client has to allow the address `https://<server>/login/callback` |
| `TINKEEPER_OIDC_NAME` | Its name on the login page, `Pocket ID` by default |
| `TINKEEPER_OIDC_ADMIN_GROUPS` | Groups whose members are administrators, as a JSON list such as `["admins"]` |
| `TZ` | Time zone for dates on the web pages and for what expires soon |
| `FORWARDED_ALLOW_IPS` | Read by uvicorn: address of the HTTPS proxy in front of the server, needed for secure cookies unless it is 127.0.0.1 |

## Pocket ID

Create a client in Pocket ID with the callback address above, not public, and limit it to the group of people who may sign in. Put the settings into `server/.env`, which git ignores, and run `just serve-env`:

    TINKEEPER_OIDC_ISSUER=https://id.example.org
    TINKEEPER_OIDC_CLIENT_ID=…
    TINKEEPER_OIDC_CLIENT_SECRET=…
    TINKEEPER_OIDC_ADMIN_GROUPS=["admins"]
