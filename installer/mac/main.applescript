-- "Install UT4.app": a friendly wrapper around docs/install.command (compiled by build-dmg.sh with osacompile).
-- It does NOT reimplement the installer: Contents/Resources/launcher.sh fetches the latest install.command
-- (falling back to the copy bundled at build time) and runs it in a visible Terminal window. Per-user, no admin.
-- Installs UE 5.9 only (Apple Silicon).
--
-- Test hooks (environment, e.g. run Contents/MacOS/applet from a shell):
--   UT4_INSTALLER_UNATTENDED=1   no welcome/folder/maps dialogs; alerts close themselves after 5 s
--   UT4_INSTALLER_DIR=<path>     install folder (unattended; default ~/UnrealTournament59)
--   UT4_INSTALLER_NOMAPS=1       skip the maps (unattended)
--   UT4_INSTALLER_ARCH, UT4_INSTALLER_SCRIPT_URL, UT_NO_LAUNCH: see launcher.sh

on run
	set unattended to ((system attribute "UT4_INSTALLER_UNATTENDED") is "1")
	set launcher to quoted form of POSIX path of (path to resource "launcher.sh")
	set appTitle to "Install UT4"

	-- 1. Apple Silicon only: on an Intel Mac, explain and stop before anything is installed.
	try
		do shell script launcher & " --check"
	on error errMsg number errNum
		if errNum is 3 then
			showAlert("This Mac can't run the UE 5.9 build yet", errMsg, unattended)
		else
			showAlert("Install UT4 could not start", errMsg, unattended)
		end if
		return
	end try

	set homeDir to POSIX path of (path to home folder)
	set defaultDir to homeDir & "UnrealTournament59"
	set installDir to defaultDir
	set wantMaps to true

	if unattended then
		set d to system attribute "UT4_INSTALLER_DIR"
		if d is not "" then set installDir to d
		if (system attribute "UT4_INSTALLER_NOMAPS") is "1" then set wantMaps to false
	else
		-- 2. welcome + install folder
		set shownDir to "~/UnrealTournament59"
		set r to display dialog "This sets up the free, community-run Unreal Tournament port on Unreal Engine 5.9 (Apple Silicon)." & return & return & "It downloads the game (several GB) from GitHub releases of ut4-hub/ut4-install, verifies the signed release index and unpacks it. The install runs in a Terminal window so you can watch progress. No administrator password needed." & return & return & "Install folder: " & shownDir & " (needs roughly 16 GB free)" buttons {"Cancel", "Choose Folder" & (character id 8230), "Install Here"} default button "Install Here" cancel button "Cancel" with title appTitle
		if button returned of r is not "Install Here" then
			set picked to choose folder with prompt "Choose where to install. A folder named UnrealTournament59 is created inside the folder you pick (unless you pick an UnrealTournament59 folder itself)." default location (path to home folder)
			set p to POSIX path of picked
			if p ends with "/" and (length of p) > 1 then set p to text 1 thru -2 of p
			set AppleScript's text item delimiters to "/"
			set leaf to last text item of p
			set AppleScript's text item delimiters to ""
			if leaf is "UnrealTournament59" then
				set installDir to p
			else if p is "/" then
				set installDir to "/UnrealTournament59"
			else
				set installDir to p & "/UnrealTournament59"
			end if
		end if

		-- 3. maps
		set r to display dialog "Download the full map set too? (~40 maps, recommended - several GB more.)" & return & return & "Installing into: " & installDir buttons {"Cancel", "Skip Maps", "Download Maps"} default button "Download Maps" cancel button "Cancel" with title appTitle
		if button returned of r is "Skip Maps" then set wantMaps to false
	end if

	-- 4. hand over to install.command in Terminal (default folder is left to the script)
	set args to ""
	if installDir is not defaultDir then set args to args & " --dir " & quoted form of installDir
	if not wantMaps then set args to args & " --no-maps"
	try
		do shell script launcher & " --start" & args
	on error errMsg number errNum
		showAlert("Install UT4 could not start the installer", errMsg, unattended)
		return
	end try

	if not unattended then
		display dialog "The installer is now running in a Terminal window: follow the progress there. It prints where the game was installed and starts it when done." & return & return & "Re-running Install UT4 is safe (it resumes). To remove the game later, delete its folder." buttons {"OK"} default button "OK" with title appTitle giving up after 60
	end if
end run

on showAlert(t, msg, unattended)
	if unattended then
		display alert t message msg as critical buttons {"OK"} default button "OK" giving up after 5
	else
		display alert t message msg as critical buttons {"OK"} default button "OK"
	end if
end showAlert
