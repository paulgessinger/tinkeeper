# Tinkeeper server

From the repository root, `just serve` runs it with the development login, `just demo` fills an empty database, and `just check-server` runs all checks. Data goes to `server/data`.

Settings are environment variables:

| Name | Meaning |
|---|---|
| `TINKEEPER_DATA_DIR` | Where the databases and pictures are kept, `data` by default |
| `TINKEEPER_DEV_LOGIN` | `true` to sign in without a password. Never on a server that others can reach. Its sessions end when the server starts without it |
| `TINKEEPER_OIDC_ISSUER`, `_CLIENT_ID`, `_CLIENT_SECRET` | Pocket ID, not used yet |
| `TINKEEPER_OIDC_ADMIN_GROUPS` | Groups whose members are administrators, as a JSON list such as `["admins"]` |
| `TZ` | Time zone for dates on the web pages and for what expires soon |
| `FORWARDED_ALLOW_IPS` | Read by uvicorn: address of the HTTPS proxy in front of the server, needed for secure cookies unless it is 127.0.0.1 |
