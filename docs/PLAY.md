# `ut4-play` - sign in once, launch already logged in

`ut4-play` is a small helper that logs you in to the UT4 master server and starts the
game already signed in. Your login is kept in the OS keychain, so you don't retype it.
It is **optional**: the normal game launch (and the in-game login screen) still work.

| OS | Command | Keychain |
|---|---|---|
| Linux | `~/UnrealTournament58/ut4-play` (also "UT4 (signed in)" in the app menu) | libsecret / Secret Service via `secret-tool`; else a mode-600 file |
| macOS | `~/UnrealTournament58/ut4-play` (or double-click **UT4 Play.command**) | login keychain via `security` (service `ut4-play`) |
| Windows | `powershell -ExecutionPolicy Bypass -File %USERPROFILE%\UnrealTournament58\ut4-play.ps1` (or Start Menu, "UT4 (signed in)") | Credential Manager (CredRead/CredWrite); else a DPAPI-encrypted file |

The installers put it next to the game. To fetch it by hand:
`curl -fsSL https://ut4-hub.github.io/ut4-install/ut4-play -o ut4-play && chmod +x ut4-play`
(Windows: `ut4-play.ps1` from the same URL).

## Usage

```
ut4-play                         # sign in (keychain, or prompt the first time) and launch
ut4-play -- open 1.2.3.4:7777    # everything after -- goes to the game
ut4-play --offline               # just launch, no login
ut4-play --logout                # forget the saved login and end the server session
ut4-play --server <url>          # another master server (default https://ut4.pick.haus)
ut4-play --dir <install dir>     # where the game is (default $UT_DIR or ~/UnrealTournament58)
```

The PowerShell version takes the same options (`--logout` or `-logout`, etc.). Windows
PowerShell swallows the first bare `--`, so `.\ut4-play.ps1 open 1.2.3.4:7777` works too.

Other switches: `--dry-run` (do the login, print the redacted launch line, don't start the
game), `UT4_PLAY_DEBUG=1` (log every request, with tokens redacted), `UT4_PLAY_STORE=file`
(skip the OS keychain).

## What it does

1. Looks up the saved refresh token for the server in the keychain. If there is none (or it
   expired), asks for your username and password (the password is not echoed).
2. Password login: the password is **SHA-512 hashed** (128 hex chars) and sent to
   `POST /account/api/oauth/token` (`grant_type=password`). The password itself is never
   stored. Saved login: `grant_type=refresh_token`.
3. Saves the **new** refresh token right away (the master rotates them on every use).
4. `GET /account/api/oauth/exchange` gives a single-use exchange code (valid about 5 minutes).
5. Launches the client with the master server set and the login handed over (see below).

Requests go to curl (bash) or `Invoke-WebRequest` (PowerShell); secrets are sent on stdin or
in-process, not as command-line arguments of a helper process. Tokens are never printed.

## How the game is told who you are

Verified in the client source (ut4-hub/UnrealTournament, identical on `main` and `ue5.9-port`):

* `-AUTH_LOGIN= -AUTH_PASSWORD=` are read in `UTLocalPlayer.cpp` (`InitializeOnlineSubsystem`)
  and `UTGameInstance.cpp` (`Init`) and sent to `LoginOnline(user, password)`: a plain
  password login (`grant_type=password`).
  **`-AUTH_TYPE=exchangecode` is not honoured**: `AUTH_TYPE` is only read by
  `FOnlineIdentityUT::AutoLogin`, which the login hooks pre-empt. An exchange code
  passed this way is sent as a password and rejected with `401 invalid_credentials`.
  (Tested against the live master on a 5.8.4 Linux client.)
* The master server comes from `[OnlineSubsystemUT] MasterServerOverride` in
  `GameUserSettings.ini` (what the login screen's "Login Server" box writes), else
  `[OnlineSubsystemMcp.*ServiceMcp] Domain=` in Engine.ini (`OnlineSubsystemUT.cpp`
  `GetServiceBaseUrl`). There is no dedicated command-line switch, but UE's
  `-ini:GameUserSettings:[Section]:Key=Value` works.
* The "remember me" login (`[UT.RememberMe]` `LastEpicIDLogin` / `LastEpicRememberMeToken`
  and the per-server `Login_<server>` / `Token_<server>` keys, read at startup in
  `UTLocalPlayer.cpp`) signs in with a refresh token (`Type="refresh"`) and works today.
* `-epicuserid` is not read anywhere in the client source; it is not passed.

**UE 5.9 clients honour `-AUTH_TYPE=exchangecode`**, and the 5.9 installers write `<install dir>/.ut-line`
(`5.9`), so `ut4-play` picks `--auth exchange` by itself for a 5.9 install (5.8 installs keep `seed`).
`--auth` / `UT4_PLAY_AUTH` always wins. Without `--dir` it looks in `~/UnrealTournament58`, then `~/UnrealTournament59`
(`--line 5.9` / `UT_LINE=5.9` flips that order).

So `ut4-play` has two launch modes, chosen with `--auth` (or `UT4_PLAY_AUTH`):

* **`seed`** (default, works with current builds). The helper trades the exchange code for a
  separate game session itself and passes that session's refresh token via `-ini:` overrides
  of the client's own remember-me keys, plus the master server override. The client then
  signs in exactly as it does for a remembered login. The token is on the command line (and
  in the client's own log) for that launch only: the client consumes and rotates it as soon
  as it signs in, so the logged value is dead. No password or long-lived token is exposed.
* **`exchange`** (needs a client with [the game change](#game-side-change)). Passes
  `-AUTH_LOGIN=<user> -AUTH_PASSWORD=<exchange code> -AUTH_TYPE=exchangecode`. The code is
  single-use and expires in minutes, so it is the cleanest option. It becomes the default
  once builds include the change.

The game's own login screen is unaffected, and the game saves its own remember-me login in
`GameUserSettings.ini` whenever you sign in (that is existing client behaviour).

## Map check at start

Before it signs in, `ut4-play` compares the maps in your install with the **signed map index** of the
release your installer used (`maps-<platform>-v2` for 5.9, `-v1` for 5.8) and says in one line what is new or
was rebuilt:

```
ut4-play: maps: 1 new and 3 updated map(s) are available (118 MB): FR-Foo FR-Bar ...
ut4-play: download now? [Y/n/never]
```

* Only files named in the signed index are written, each to `<name>.part` first, checked against the signed
  sha256, then renamed. Anything else in your pak folders is never touched, and nothing is ever deleted.
* Both folders are compared: `Content/Paks` (installer) and `Saved/Paks/DownloadedPaks`. A pak that exists
  in either and differs from the signed hash is replaced in place.
* A rebuilt map matters: an older copy of a map does not give an error in the game, it just plays differently
  from what the server has.
* `--maps ask` (default; asks on a terminal, otherwise only prints the line), `--maps auto` (fetch without
  asking), `--maps off` (or `UT4_PLAY_MAPS=off`). Answering `never` writes `<install dir>/.ut-maps-off`.
* Offline, no `ssh-keygen` (OpenSSH >= 8.1), no verifier file in the install dir (the installer leaves
  `.ut-verify.sh` / `.ut-verify.ps1` and `.ut-allowed-signers` there), no signed index, or any error: it says
  nothing much and starts the game. A signature that is present but invalid is reported and no map is touched.
  Installs made with `--no-maps` (no index pak present) are left alone.
* `scripts/test-play-maps.sh` tests this without network or game.

## Keychain details

* **macOS**: `security add-generic-password -U -s ut4-play -a <server url>`; the secret is
  `"<username> <refresh token>"` and is written through `security -i` so it is never in `ps`.
  Inspect or remove it in Keychain Access ("UT4 play login") or with `ut4-play --logout`.
* **Linux**: `secret-tool store/lookup/clear service ut4-play server <url>` (GNOME Keyring,
  KeePassXC, KWallet via Secret Service). With no `secret-tool` or no unlocked session
  (SSH, headless), it falls back to `~/.config/ut4-play/<server>` (`chmod 600`, in a `700`
  directory) and **prints a warning**: that file is not encrypted.
* **Windows**: a generic credential `ut4-play:<server url>` written with `CredWrite`
  (persist = local machine; see it with `cmdkey /list`). Where Credential Manager can't be
  used it falls back to a DPAPI-protected file in `%APPDATA%\ut4-play` (current user only);
  if neither works it warns and asks again next time.

Only the refresh token and username are stored, never the password. Refresh tokens last
about 20 days; use `--logout` to drop yours.

## Game-side change

`ut4-hub/UnrealTournament` PR "Honour -AUTH_TYPE=exchangecode for command-line login" adds the
exchange-code grant to `FOnlineIdentityUT::LoginInternal`, selects it in `LoginOnline`
when the secret is the command-line code, and makes the other login paths stand down so
the single-use code is consumed once. After a client with that change ships, run
`ut4-play --auth exchange` (or `UT4_PLAY_AUTH=exchange`) and switch the default.

## Credits

The login-then-launch approach (OAuth password grant, exchange code, authenticated launch
args) follows [netcodeplus-launcher](https://github.com/jmortley/netcodeplus-launcher)
(Apache-2.0). No code was copied; `ut4-play` is an independent implementation for our
master server.
