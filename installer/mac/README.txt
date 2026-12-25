UT4 Hub Installer for macOS (Unreal Engine 5.9)
================================================

Double-click "Install UT4" to install the free, community-run Unreal Tournament
port on Unreal Engine 5.9. Needs a Mac with Apple Silicon (M1 or newer); on an
Intel Mac it stops and installs nothing.

It asks where to install (default: UnrealTournament59 in your home folder) and
whether to download the full map set, then runs the official install script
(install.command from https://ut4-hub.github.io/ut4-install/) in a Terminal
window so you can watch the progress. No administrator password needed.
A copy of the output is saved to ~/Library/Logs/UT4-Hub-Installer.log.

FIRST OPEN: this app is not notarized by Apple (it is signed ad-hoc), so macOS
blocks it the first time:

  macOS 15 (Sequoia) and newer:
    1. Double-click "Install UT4". macOS says it "Not Opened"; click Done.
    2. Open System Settings > Privacy & Security, scroll down to Security and
       click "Open Anyway" next to "Install UT4", then confirm with
       Open Anyway (and your login password or Touch ID if asked).

  macOS 14 and older:
    Right-click (or Control-click) "Install UT4" > Open, then click Open.

You can copy the app out of this disk image first if you like; it does not
need to stay anywhere. Re-running it is safe (the install resumes). To remove
the game later, delete its folder.

Prefer the terminal? The same install, without this app:
  curl -fsSL https://ut4-hub.github.io/ut4-install/install.command | bash

Source and issues: https://github.com/ut4-hub/ut4-install
