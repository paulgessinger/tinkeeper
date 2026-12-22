# Plan: several households on a public server

Status: steps 0 to 4 are done, as far as they concern the code. Open are the deployment itself (domain, proxy, nightly backup to another machine, trying to restore one), and step 5 for Android. The `connect` link and the credit are done on the iPhone. `../design.md` describes the result and wins where the two differ. This file is about how to get there.

## Goal

One Tinkeeper server on the public internet for a few households of people we know. People join through invite links and sign in with passkeys. Nobody can see anything of another household. There is no open registration.

## Decisions

Agreed with the owner:

- People sign in with passkeys. Accounts are only created through invite links.
- The owner can also sign in with Pocket ID, which gives server administrator rights. Pocket ID stays reachable on the tailnet only.
- A person belongs to one household, permanently. Accounts are not moved.
- Only household administrators can invite people to their household.
- An Android app follows soon.
- One database, with a `household_id` in every household table. Not one SQLite file per household.

Proposed, to be confirmed:

- App distribution through TestFlight.
- The details in the steps below.

The existing database is thrown away. Nothing has to be migrated or kept.

## Roles

| Role | How | Can do |
|---|---|---|
| Member | Joined through an invite | Everything in the app, read-only web pages, own passkeys and sessions |
| Household administrator | Stored with the user. The first person in a household is one | Also: locations, invites, members and their sessions, on the web |
| Server administrator | A web session started with Pocket ID by a member of the configured group | Also: create and delete households, recovery links for anyone, state of the Open Food Facts data |

- Server administrator rights belong to the **session**, not the user. A passkey session never has them, so they can only be obtained on the tailnet. They end with the session, after 12 hours.
- App sessions have no administrator rights of either kind, as today.
- "Server administrator" and not "app admin", because "app session" already means the phone app.
- Server administrators have no page that shows another household's stock. Whoever runs the server can still read the database, and people should be told so.

## Step 0: record the decisions

`design.md` is updated. The README and the architecture part of `AGENTS.md` describe what exists, so they change together with the code.

## Step 1: households in the database

**Schema**

- New table `households`: id, name, created_at.
- `household_id` in `users`, `locations`, `parents`, `products`, `barcodes`, `product_edits`, `lots`, `events`, `event_changes` and `inbox`.
- Keys start with the household: `(household_id, id)`, `(household_id, code)` for barcodes, `(household_id, name_key)` for names. The two unique indexes of `lots` and the unique columns of `events` and `inbox` include it too.
- Foreign keys between these tables include it, so the database refuses a link between two households.
- Ids come from the phone. With the household in the key, an id used in another household neither clashes nor reveals that it exists.
- `source_records` stays without a household. It belongs to barcodes and is shared.
- `identities`, `sessions` and `login_codes` belong to a user, and through the user to a household. User ids stay unique on the whole server.

**Code**

- Every function in `stock.py`, `products.py` and `admin.py` that reads or writes household data takes the household id as a required argument. It always comes from the session, never from the request.
- The settings page shows only the members of the own household, and ending sessions checks that the user belongs to it. Today both cover all users.
- The four default locations are created with each household, with new ids, instead of by the migration.

**Migration**

`0001_initial.py` is replaced, not followed by a second one. It creates no locations any more. An old database has to be deleted by hand. Its revision is also called `0001`, so the server would take it for a current one: the new file has the revision `households_0001`, which makes the server refuse the old database instead.

**Tests against leaks**

1. A listener in the tests inspects every SQL statement and fails if it uses a household table without a condition on, or a value for, its `household_id`.
2. Two households with overlapping names, barcodes and ids. Every API and web route that takes an id is called with one from the other household and must answer "not found" and change nothing. The list of routes comes from the app, so a new route without a case fails.
3. Stock, search, history, inbox, suggested parent and settings show nothing of the other household.

**Done when** all this passes and the current iPhone build works against the new server. The API should not change. `is_admin` stays and means household administrator.

## Step 2: passkeys, invites and roles

**Setting:** `TINKEEPER_PUBLIC_URL`, required unless the development login is on. Passkeys, the OIDC callback, invite links and secure cookies use it instead of the request's headers.

**Passkeys**

- Verified with the `webauthn` Python package, not with our own cryptography.
- New table `passkeys`: credential id, user, public key, counter, name, created and last used.
- A user can have several, which is needed from the start: a passkey in iCloud Keychain does not reach an Android phone.
- User verification (Face ID or similar) is required and checked by the server. Attestation is not asked for.
- Challenges are signed, work once, and expire after 10 minutes. Only used ones are kept in memory. One process is enough for this.
- The page needs a small script, served as a file, without a build. `script-src 'self'` is allowed only on the pages that use it.
- The script fills in an ordinary form. The server answers with the same redirect as today, so the app's sign-in (`/login?client=app`, one-time code, PKCE) stays as it is for iPhone and Android.

**Login page:** a passkey button, and a smaller link to Pocket ID if it is configured. It no longer sends the app straight to Pocket ID.

**Pocket ID**

- Only members of the administrator group can sign in. Everyone else is refused.
- It never changes the name or household role of a user, and creates no account, with one exception: on a server without households, it creates the first one. Someone who joined with a passkey can connect it on the account page.
- Sessions of the phone app started this way get no server administrator rights.

**Links**

One table, `invites`, holds a hashed token, kind, household, user, who created it, and when it expires or was used.

| Kind | Created by | Result |
|---|---|---|
| New household | Server administrator | A household and its first administrator, who gives it its name. Household administrators can rename it |
| Join | Household administrator | A member of that household |
| Recovery | Household administrator for their members, server administrator for anyone | One more passkey for an existing user |

- Links work once. Proposed lifetime: 7 days for invites, 24 hours for recovery.
- The token is behind the `#`, so it is not in server logs or link previews. Opening the page does not use it up, only creating the passkey does.
- The page asks for a name, creates the passkey, then shows how to get the app and a `tinkeeper://connect?server=…` link that fills in the address. The app only fills it in and never signs in by itself.
- `tinkeeper invite` creates the same links on the command line. That makes OIDC optional for other self-hosters, and is the way back in if everything else fails.

**Account page** for everyone: change the name, add and remove passkeys (not the last one), see and end own sessions.

**Members page** for household administrators: invite, make or unmake administrators, end sessions, remove a member. The last administrator cannot be removed. A removed member loses all access, but their name stays in the history.

**First use:** the owner signs in with Pocket ID on the empty server, which creates the first household, then adds a passkey on the account page. Everyone else joins through an invite.

**Tests:** expired, reused and revoked links, wrong origin, reused challenge, missing user verification, removed members, no server administrator rights through a passkey, all kinds of links across households.

## Step 3: food data for several households

| Data | Where |
|---|---|
| Open Food Facts records and pictures | Shared by the whole server |
| Parents, products, barcode assignments, local edits, inbox | Household only |

- After step 1, records and pictures are already a shared cache: a barcode one household has scanned needs no request for the next one.
- Our client allows 15 API lookups per 63 seconds for the whole server. Each household gets at most 10 of them, so one cannot use up everything. Items over the limit go to the inbox, as they do today when the API is unavailable.
- Local edits are never shared between households.
- Credit Open Food Facts and its licence (ODbL) in the footer of the web pages and in the app's settings.

The local copy of Open Food Facts exists by now and is shared as it is, so the API is only asked for the few barcodes missing from it.

## Step 4: public hosting

- **Docker image**: not running as root, data in one volume, existing `/healthz`, memory limit 512 MB.
- **HTTPS proxy** in front, with `FORWARDED_ALLOW_IPS` set to its address only. Tinkeeper is not reachable except through it.
- **Headers**: HSTS, and `Referrer-Policy: same-origin`. Not `no-referrer`, because browsers then send `Origin: null` with forms, which the check against forged forms refuses over plain HTTP.
- Refuse requests for other host names. Switch off FastAPI's `/docs`, `/redoc` and `/openapi.json`.
- **Rate limits** per address for signing in, invites and the code exchange, in memory. Tokens are too long to guess, so this is against overload.
- **Backups** every night with SQLite's backup function (`tinkeeper backup`, started by the host), kept for 14 days and copied to another machine. Pictures can be fetched again. Restoring is tried once before anyone is invited.
- **Deleting a household** removes all its rows, users and sessions. Backups expire after a fixed time.
- **Review** of steps 1 to 4 for security before the first invite.

The server goes to `tundra` through the ansible repository, which needs the owner's approval at the laptop. The container must reach Pocket ID over the tailnet. If it cannot, passkeys still work.

**The domain has to be final before anyone is invited.** Passkeys are bound to it and do not survive a change. Passkeys made on the Tailscale address during development have to be made again.

## Step 5: the apps

**iPhone:** the `connect` link, the credit for Open Food Facts, and a TestFlight build. TestFlight needs a review by Apple, and a build stops working after 90 days, so new ones have to be published regularly.

**Android:** the same changes as on the iPhone. The app exists by now. The manifest needs a second intent filter for `tinkeeper://connect`, the address goes into the sign-in page as in `ServerAddress.swift` and `AppModel.swift`, and the settings need the section about product data.

- Signing in uses the same page in a browser tab. To be tried early: that Chrome passes the redirect to `tinkeeper://` on to the app after a passkey.
- The API needs nothing for a second app. `api/` with its examples is the contract for it as well.
- From now on, API changes have to work with apps that are already installed: new fields are optional, and nothing is removed or renamed within `/api/v1`.

## Order

| Step | Needs | Afterwards |
|---|---|---|
| 1 Households | 0 | Same behaviour as today, on the Mac |
| 2 Passkeys and invites | 1 | Can be tried with a second household on the tailnet |
| 3 Food data | 1 | Fair use of the API |
| 4 Public hosting | 2, 3, a domain, ansible | People can be invited |
| 5 Apps | 2, and 4 for TestFlight | People can install them |

## Not planned

Open registration, passwords, email, belonging to several households, moving accounts, sharing between households, administration in the phone apps.

## Open questions

1. Which domain?
2. TestFlight, or another way to distribute the iPhone app?
