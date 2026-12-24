# Plan: a demo server for App Review

Status: proposed on 24 December 2026, nothing is built. It is only needed if Apple refuses the app with the mode without a server alone, see `local-mode.md`, "App Store review". `../design.md` wins until this is confirmed.

## Goal

- A reviewer can sign in to a running server with what Apple's form has room for: a user name and a password.
- It works for every review, on any device, for several reviewers at once, without anybody preparing something.
- A real server can never offer it.
- The apps do not change.

## Recommendation

**A separate server in demo mode. Its login page asks for one user name and password, and every sign-in gets a household of its own**, filled with the demo stock and deleted after use.

- `TINKEEPER_DEMO_PASSWORD` switches the mode on. There is no second setting. The user name is always `review`.
- The page then has two fields instead of the passkey button. It ends in `finish_login` like every other login, so the browser sheet, the one-time code, PKCE and both apps stay as they are. `api/README.md` already allows "another way that the page offers".
- Nobody shares anything, so there is nothing to reset, nothing to lock, and no text of one visitor that another one sees.

## The options

| | For the reviewer | Several at once | Switched on by mistake | Code and upkeep |
|---|---|---|---|---|
| 1. A new invite link for each submission | Has to make a passkey on a review device | No, a link works once | Nothing to switch on | No code, but work for each submission. Expires after 7 days, while Apple says the account "must not expire" |
| 2. Password, one shared household | Two fields | They see and change each other's stock | Whoever knows the password sees the demo household | Least code, but needs a nightly reset, which can hit a review. Dates get old in between |
| 3. A demo link that works many times | Has to get the link onto the device. It opens Safari, not the app's sheet | As 2 or 5 | A link that gets around leaks easily | A new kind of invite, in the code that protects real servers |
| 4. A button, no password, own household | One tap | Yes | Anyone on the internet gets in | As 5, but open to everybody and to bots. Apple's form still wants a password |
| **5. Password, own household** | Two fields | Yes | The server does not start, see below | About 120 lines and tests (estimate). No reset |

None of them needs a change in the apps. Passkeys on review devices are a risk of their own: in Apple's forum, a developer reports that [passkeys failed for reviewers](https://developer.apple.com/forums/thread/796151) although they worked everywhere else. How it ended is not known.

## Keeping it off real servers

The development login is refused together with a public HTTPS address. That check stays exactly as it is, but cannot be copied: the demo has to be public. What tells a demo from a real server is its data, so that is what is checked.

1. **Another database file.** In demo mode the server uses `demo.sqlite3` and never opens `tinkeeper.sqlite3`.
2. **It refuses to start if there is a `tinkeeper.sqlite3`** in the data folder. With the setting on a real server by mistake, the server stays down and says why. Nobody gets in.
3. **No real account can exist on a demo.** There are no passkeys, and `tinkeeper setup`, `invite`, `server-admin`, `dev-token` and `demo` refuse to run. If the mode is on when a new server is set up, the owner notices at the first command.
4. **Without the setting, nothing is left.** The normal server does not open `demo.sqlite3`, so demo users and their sessions do not exist there.
5. The setting is refused together with the development login, and if the password has fewer than 12 characters. An empty one is an error and not "off".
6. Every page says "Demo server. Everything here is deleted after a few days."

*Not chosen:* only a warning in the log, which nobody reads, or repeating the host name in the setting, which gets copied together with the address.

## What the demo user may do

An ordinary member, `is_admin` and `is_server_admin` both false: everything in the app, and the read-only web pages. No settings page, no invites, no server page.

- **Nobody can lock out the next one.** The password is a setting and cannot be changed from outside. A visitor can only end their own sessions and rename their own user.
- **No passkeys**: `can_use_passkeys` is false in demo mode, so the page gives out no challenge to make one with.
- Locations can only be renamed or deleted by administrators, so the reviewer cannot do that. If the app gets a page for them, see `local-mode.md`, it stays hidden with a server.

## The data

**Filling**: `demo.fill` already takes a household and a user. Measured on a Mac: 6 ms and 43 kB for each household, and 3 ms to delete one. The dates count from the day of the sign-in, so "Use soon" always has something in it.

One change is needed: `fill` also adds a row to `dev_users`, and the server ends the sessions of those users at every start. The demo must leave that row out.

**Deleting**: with every sign-in, the server first deletes the households that are older than an hour and have no valid session, with the existing `delete_household`. Signing out, an expired session and a sign-in that was never finished are all covered by this. No timer is needed: until the next sign-in or restart, old households stay in the database, but nobody can reach them.

**Lifetime**: app sessions last 7 days here, set with the existing `TINKEEPER_APP_SESSION_LIFETIME=P7D`. After that the app says that the session has ended, and signing in again starts with new data. The user name and password never expire.

**Signing in again starts from the beginning**, also on the same phone. The app and the web pages do not show the same household either. The notes for the review say so, or it looks like lost data.

**With the mode without a server**: once a phone can connect its own stock to a server, a reviewer who tried that first is asked whether it is the same food, because the demo household is not empty. That is a good way to see the feature. Until then, the notes must say what happens to the stock on the phone.

## Abuse

The demo is for App Review and nobody else (the owner, 24 December 2026). The password keeps strangers and bots out. It is random, known to Apple only, protects nothing of value, and is changed with one setting if it gets around.

| Risk | Answer |
|---|---|
| Guessing the password | The existing limit of 30 attempts a minute for one address (`LIMITED`), a random password, comparison in constant time |
| Many sign-ins | At most 100 households. One more deletes the oldest. Refusing would lock out a reviewer |
| Filling the disk | The data folder is in memory (`tmpfs`, 128 MB), so it cannot grow, and a restart empties it. Somebody with the password could fill it, and a restart helps |
| Text of strangers | Only they see it. Nothing is public, and the login page shows no names |
| Quota of Open Food Facts | The existing limits: 15 lookups a minute, 10 for one household. The rest waits in the inbox |
| Break-in | A container and network of its own, no volume, no way to the real server, the home network or the tailnet |

**No local copy of Open Food Facts** (`TINKEEPER_OPENFOODFACTS_COPY=false`). It would need 2 GB and a daily import for a few scans a year. The limit of the API applies to an IP address, and two servers do not know of each other's requests. So the demo should not share its address with the real server.

**Running it**: the same image, one container, no backup, no commands to run. A restart during a review only means signing in again. It has to be updated together with the real server, so that new versions of the app work with it. Its address should be next to the real one and not below it: `tinkeeper-demo.example.org`, not `demo.tinkeeper.example.org`.

## What Apple asks for

Read on 24 December 2026 in the [guidelines](https://developer.apple.com/app-store/review/guidelines/), last updated on 16 October 2026.

| | What it says | For us |
|---|---|---|
| Before You Submit | "either an active demo account or fully-featured demo mode", and the back end "live and accessible during review" | The mode without a server may count as the second. Say so first |
| 2.1(a) | Demo account "if your app includes a login". A built-in demo mode instead only for "legal or security obligations" and "with prior approval by Apple" | Stricter than the line above. We have no such obligation, so a refusal is possible |
| [The form](https://developer.apple.com/help/app-store-connect/reference/app-information/platform-version-information) | User name and password, which "must not expire". Notes of up to 4000 bytes | Fits |
| 5.1.1(v) | Without "significant account-based features", no login. "If your app supports account creation, you must also offer account deletion within the app" | The first part is met by the mode without a server. The second is **open**, see below |
| 4.8 | Another login service is needed next to a third-party one. Not if the app "exclusively uses your company's own account setup and sign-in systems" | We use no third-party login. Nothing to do, with or without the demo |

**Deleting accounts** does not depend on the demo, and may come up in the first review already, because the app can connect to a server there too.

- Our position: the app does not create accounts. Whoever runs the server invites people, on its web pages.
- What speaks against it: [Apple's page about this](https://developer.apple.com/support/offering-account-deletion-in-your-app/) also wants deletion in the app if it sends people to the browser to create an account, and for accounts that are made automatically. It says nothing about servers that people run themselves. The demo makes an account automatically, so there the position is weaker.
- Today nobody can delete their own account. An administrator can remove a member, whose name stays in the history.
- If Apple insists: "Delete my account" on the account page of the server, and a link to exactly that page in the app's settings. Apple allows finishing on a website with a direct link. This needs its own decision about the last administrator and the names in the history. On the demo it deletes the household.

## If Apple refuses

**1. Answer first, before anything is built:**

> Tinkeeper is fully usable without an account: choose "Start on this iPhone" on the first page. Connecting to a server is optional. There is no service operated by us: a server is something people install and run themselves, and accounts exist only there. Could you please tell us whether you need to see this optional part as well? If so, we will provide a demo server and credentials.

**2. If they want it**, build this, start the server, try it with the build that is submitted, on a phone that has never had Tinkeeper, over a mobile network, and send the notes.

### Draft of the notes

User name `review`, password as set. The texts of the buttons have to be compared with the submitted build. "Start on this iPhone" and "Connect to a server" do not exist yet.

> Tinkeeper keeps track of the food you have at home.
>
> WITHOUT AN ACCOUNT
> Choose "Start on this iPhone". All data stays on the phone.
> - Scan tab: point the camera at the barcode of any packaged food. Product data comes from Open Food Facts, a public database. Products it does not know are collected, to be sorted out after scanning.
> - Stock tab: what is at home. Tap a product for details, or to take one out.
>
> WITH A SERVER (OPTIONAL)
> People can run their own Tinkeeper server to share the stock within their household. We do not operate a public service. For this review we provide a demo server:
> 1. Choose "Connect to a server". If you are signed in already, sign out in the settings first.
> 2. Address of your server: tinkeeper-demo.example.org
> 3. Tap "Sign in". A login page of the server opens.
> 4. Enter the user name and password given above.
>
> Each sign-in creates a new private household with sample data, so several reviewers can work at the same time. Signing in again starts with fresh sample data, which is intended. The data cannot be reached any more after signing out or after 7 days, and is then deleted. The user name and password do not expire.
>
> On real servers people sign in with passkeys instead of a password. The password login exists only on this demo server. The rest of the app is the same.
>
> ACCOUNTS
> Accounts cannot be created in the app. The person who runs a server invites the members of their household on the server's web page. The app uses no third-party or social login.
>
> The camera is used to read barcodes, expiry dates and labels.

## Steps

| Step | Where |
|---|---|
| 1. The setting and its checks, `demo.sqlite3`, refusing to start next to a real database | `config.py`, `app.py` |
| 2. `POST /login/demo` with `LIMITED` and `FROM_THIS_SITE`, the form, the line on every page | `routes/signin.py`, `login.html`, `base.html` |
| 3. A household for each sign-in, deleting old ones, the limit of 100 | `demo.py` |
| 4. No passkeys, commands refuse, no advice to run `tinkeeper setup` in the log | `routes/signin.py`, `cli.py`, `app.py` |
| 5. Tests, `server/README.md`, `design.md` | |
| 6. Container, address, notes | Needs the domain |

No change to `schema.py`, the API or the apps.

**Tests that matter**: the server does not start with a real database, a short or empty password, or the development login. Without the setting, `POST /login/demo` is refused and the page does not show the form. Two sign-ins get two households, and neither sees the other. A restart keeps the sessions of a demo with a data folder on disk. Old households are deleted, those in use are not. The demo user is refused on the settings and server pages and cannot add a passkey. The whole way of the app works, with one-time code and PKCE.

## What has to be decided

**1. An exception to decided points of the design.** Agreed in principle by the owner on 24 December 2026. The line for the list below is still a proposal, and `design.md` is unchanged. These points are affected, on a demo server only:

| Decided | On a demo server |
|---|---|
| "People sign in with passkeys. Accounts are only created through invite links. There is no open registration." | A user name and password instead of passkeys. Each sign-in creates an account without an invite. Not open, because the password is needed |
| "The owner is the server administrator, and signs in with a passkey like everyone else. A link made with a command on the server sets this up." | There is no administrator, and the command refuses |
| "A server holds several households of people we know" | Households of strangers, for up to 7 days |
| "A person belongs to one household, permanently." | One household, but both are deleted |
| "A development login is allowed. It is off by default." | Unchanged. The demo login is a second exception next to it and needs its own line |

"There are no passwords" ("Login", proposed) and "Not planned: passwords" in `households.md` need the same exception. Proposed line for the list: *"A server can be started as a demo for App Review. It has a login with one password, and only throwaway households. A server with real data refuses to start this way."*

**2. A new household for each sign-in**, as recommended, or one shared household that is reset every night? The second is a little less code, but reviewers get in each other's way.

**3. Where does it run?** Proposed: on the rented server `harbinger`, if the real one runs at home on `tundra`. Then they have different addresses for Open Food Facts, and strangers stay away from the home network.

**4. Always on, or only during reviews?** Proposed: always, from the first submission that needs it. It costs one small container, and forgetting to start it means another refusal.

**5. Deleting one's own account**: build it before the first submission, or wait until Apple asks? Proposed: wait, but decide how it should work. It is the most likely remaining question of a reviewer, and the demo does not answer it.
