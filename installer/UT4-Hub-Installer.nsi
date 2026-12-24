; UT4 Hub Installer for Windows - a friendly wrapper around docs/install.ps1.
; It does NOT reimplement the installer: it fetches the latest install.ps1 (falling back to the
; copy bundled at build time) and runs it in a visible PowerShell window. Per-user, no admin.
;
; Build:  makensis -DPS1=<path to docs/install.ps1> -DOUTFILE=UT4-Hub-Installer.exe UT4-Hub-Installer.nsi
; Silent: UT4-Hub-Installer.exe /S [/LINE=5.9|5.8] [/DIR=C:\path] [/NOMAPS]

Unicode true
!include "MUI2.nsh"
!include "nsDialogs.nsh"
!include "FileFunc.nsh"
!include "LogicLib.nsh"

!ifndef PS1
  !error "pass -DPS1=<path to install.ps1>"
!endif
!ifndef OUTFILE
  !define OUTFILE "UT4-Hub-Installer.exe"
!endif
!define PS1_URL "https://ut4-hub.github.io/ut4-install/install.ps1"

Name "UT4 Hub"
OutFile "${OUTFILE}"
RequestExecutionLevel user
InstallDir "$PROFILE\UnrealTournament59"   ; only used as a placeholder; the real dir is $UTDIR
ShowInstDetails show
BrandingText "UT4 community build - unofficial"

Var Line        ; "5.9" or "5.8"
Var UTDir       ; install folder
Var UTDirAuto   ; the default for the chosen line, so we know if the user customised it
Var NoMaps      ; "1" = skip maps
Var PS1Src      ; install.ps1 URL or path (test hook: /PS1=)
Var RadioNew
Var RadioOld
Var DirEdit
Var MapsBox
Var Dlg
Var PS

!define MUI_ABORTWARNING
!define MUI_WELCOMEPAGE_TITLE "Install Unreal Tournament (UT4 community build)"
!define MUI_WELCOMEPAGE_TEXT "This sets up the free, community-run Unreal Tournament port on Unreal Engine 5.9 (or 5.8).$\r$\n$\r$\nIt downloads the game (several GB) from GitHub releases of ut4-hub/ut4-install, verifies the signed release index, unpacks it and installs the Visual C++ runtime the game needs.$\r$\n$\r$\nUnder the hood this runs the same install.ps1 shown on the install page, in a PowerShell window so you can watch progress. No administrator rights needed."
!define MUI_FINISHPAGE_TITLE "Done"
!define MUI_FINISHPAGE_TEXT "The installer finished. The PowerShell window printed the install location and how to start the game (there is also a Start Menu shortcut, UT4 (signed in)).$\r$\n$\r$\nTo remove the game later, just delete its folder (and the Start Menu shortcut)."

!insertmacro MUI_PAGE_WELCOME
Page custom OptionsPage OptionsLeave
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_LANGUAGE "English"

; ---------------------------------------------------------------------------
Function DefaultDirFor
  ; in: $0 = line; out: $0 = default dir (matches install.ps1)
  ${If} $0 == "5.8"
    StrCpy $0 "$PROFILE\UnrealTournament58"
  ${Else}
    StrCpy $0 "$PROFILE\UnrealTournament59"
  ${EndIf}
FunctionEnd

Function .onInit
  StrCpy $Line "5.9"
  StrCpy $NoMaps "0"
  StrCpy $PS1Src "${PS1_URL}"
  ${GetParameters} $R0
  ClearErrors
  ${GetOptions} $R0 "/LINE=" $R1
  ${IfNot} ${Errors}
    ${If} $R1 == "5.8"
    ${OrIf} $R1 == "58"
      StrCpy $Line "5.8"
    ${ElseIf} $R1 == "5.9"
    ${OrIf} $R1 == "59"
      StrCpy $Line "5.9"
    ${Else}
      MessageBox MB_OK|MB_ICONSTOP "Unknown /LINE=$R1 (use 5.9 or 5.8)." /SD IDOK
      SetErrorLevel 2
      Abort
    ${EndIf}
  ${EndIf}
  StrCpy $0 $Line
  Call DefaultDirFor
  StrCpy $UTDirAuto $0
  StrCpy $UTDir $0
  ClearErrors
  ${GetOptions} $R0 "/DIR=" $R1
  ${IfNot} ${Errors}
  ${AndIf} $R1 != ""
    StrCpy $UTDir $R1
  ${EndIf}
  ClearErrors
  ${GetOptions} $R0 "/NOMAPS" $R1
  ${IfNot} ${Errors}
    StrCpy $NoMaps "1"
  ${EndIf}
  ClearErrors
  ${GetOptions} $R0 "/PS1=" $R1
  ${IfNot} ${Errors}
  ${AndIf} $R1 != ""
    StrCpy $PS1Src $R1
  ${EndIf}
FunctionEnd

; ---- options page: line, folder, maps -------------------------------------
Function OptionsPage
  !insertmacro MUI_HEADER_TEXT "Choose what to install" "Pick the game version and where to put it."
  nsDialogs::Create 1018
  Pop $Dlg
  ${If} $Dlg == error
    Abort
  ${EndIf}

  ${NSD_CreateLabel} 0 0 100% 12u "Game version"
  Pop $0
  ${NSD_CreateRadioButton} 8u 14u 100% 12u "UE 5.9 (recommended) - a fresh install in its own folder"
  Pop $RadioNew
  ${NSD_AddStyle} $RadioNew ${WS_GROUP}
  ${NSD_CreateRadioButton} 8u 28u 100% 12u "UE 5.8 - the previous version (not compatible with 5.9 servers)"
  Pop $RadioOld
  ${If} $Line == "5.8"
    ${NSD_Check} $RadioOld
  ${Else}
    ${NSD_Check} $RadioNew
  ${EndIf}

  ${NSD_CreateLabel} 0 50u 100% 12u "Install folder (needs roughly 10-16 GB free)"
  Pop $0
  ${NSD_CreateDirRequest} 0 64u 80% 12u $UTDir
  Pop $DirEdit
  ${NSD_CreateButton} 82% 63u 18% 14u "Browse..."
  Pop $0
  ${NSD_OnClick} $0 OnBrowse

  ${NSD_CreateCheckbox} 0 88u 100% 12u "Download the full map set (~40 maps, recommended)"
  Pop $MapsBox
  ${If} $NoMaps == "1"
    ${NSD_Uncheck} $MapsBox
  ${Else}
    ${NSD_Check} $MapsBox
  ${EndIf}

  ${NSD_CreateLabel} 0 108u 100% 24u "Downloads come from github.com/ut4-hub/ut4-install releases. This installer is not code-signed yet; Windows may have warned you about it."
  Pop $0

  ${NSD_OnClick} $RadioNew OnLineChange
  ${NSD_OnClick} $RadioOld OnLineChange
  nsDialogs::Show
FunctionEnd

Function OnBrowse
  ${NSD_GetText} $DirEdit $0
  nsDialogs::SelectFolderDialog "Choose the install folder" "$0"
  Pop $0
  ${If} $0 != error
    ${NSD_SetText} $DirEdit $0
  ${EndIf}
FunctionEnd

Function OnLineChange
  ; switching version moves the folder to that version's default, unless the user typed their own
  ${NSD_GetText} $DirEdit $1
  ${If} $1 == $UTDirAuto
    ${NSD_GetState} $RadioOld $2
    ${If} $2 == ${BST_CHECKED}
      StrCpy $0 "5.8"
    ${Else}
      StrCpy $0 "5.9"
    ${EndIf}
    Call DefaultDirFor
    StrCpy $UTDirAuto $0
    ${NSD_SetText} $DirEdit $0
  ${EndIf}
FunctionEnd

Function OptionsLeave
  ${NSD_GetState} $RadioOld $0
  ${If} $0 == ${BST_CHECKED}
    StrCpy $Line "5.8"
  ${Else}
    StrCpy $Line "5.9"
  ${EndIf}
  ${NSD_GetText} $DirEdit $UTDir
  ${NSD_GetState} $MapsBox $0
  ${If} $0 == ${BST_CHECKED}
    StrCpy $NoMaps "0"
  ${Else}
    StrCpy $NoMaps "1"
  ${EndIf}
  ${If} $UTDir == ""
    MessageBox MB_OK|MB_ICONEXCLAMATION "Please choose an install folder."
    Abort
  ${EndIf}
FunctionEnd

; ---- install --------------------------------------------------------------
Section "UT4"
  InitPluginsDir
  SetOutPath "$PLUGINSDIR"
  File "/oname=fetch-install.ps1" "fetch-install.ps1"
  File "/oname=install-bundled.ps1" "${PS1}"

  StrCpy $PS "$WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe"
  ${IfNot} ${FileExists} "$PS"
    StrCpy $PS "powershell.exe"
  ${EndIf}

  ; 1. latest install.ps1, else the bundled copy
  DetailPrint "Fetching the latest install script: $PS1Src"
  nsExec::ExecToLog '"$PS" -NoProfile -ExecutionPolicy Bypass -File "$PLUGINSDIR\fetch-install.ps1" "$PS1Src" "$PLUGINSDIR\install.ps1"'
  Pop $0
  ${If} $0 != 0
    DetailPrint "Could not fetch the latest script (exit $0); using the copy bundled in this installer."
    CopyFiles /SILENT "$PLUGINSDIR\install-bundled.ps1" "$PLUGINSDIR\install.ps1"
  ${EndIf}

  ; 2. arguments for install.ps1 (default folder is left to the script)
  StrCpy $R2 "-Line $Line"
  ; strip a trailing backslash so the closing quote is not escaped
  StrCpy $R3 $UTDir "" -1
  ${If} $R3 == "\"
    StrCpy $UTDir $UTDir -1
  ${EndIf}
  StrCpy $0 $Line
  Call DefaultDirFor
  ${If} $UTDir != $0
    StrCpy $R2 '$R2 -InstallDir "$UTDir"'
  ${EndIf}
  ${If} $NoMaps == "1"
    StrCpy $R2 "$R2 -NoMaps"
  ${EndIf}

  ; 3. run it
  ${If} ${Silent}
    ; no window, no prompts: skip the final "launch now?" question, capture output to a log
    StrCpy $R4 "$TEMP\UT4-Hub-Installer.log"
    System::Call 'kernel32::SetEnvironmentVariable(t "UT_NO_LAUNCH", t "1")i'
    DetailPrint "Running install.ps1 $R2 (log: $R4)"
    ExecWait '"$SYSDIR\cmd.exe" /c ""$PS" -NoProfile -ExecutionPolicy Bypass -File "$PLUGINSDIR\install.ps1" $R2 > "$R4" 2>&1 < nul"' $1
  ${Else}
    DetailPrint "Running install.ps1 $R2 in a PowerShell window - follow the progress there."
    ExecWait '"$PS" -NoProfile -ExecutionPolicy Bypass -File "$PLUGINSDIR\install.ps1" $R2' $1
  ${EndIf}

  ; 4. report
  ${If} $1 == 0
    DetailPrint "Install finished successfully ($UTDir)."
  ${Else}
    DetailPrint "install.ps1 exited with code $1 - the install did not complete."
    SetErrorLevel $1
    MessageBox MB_OK|MB_ICONSTOP "The install did not complete (exit code $1).$\r$\n$\r$\nCheck the PowerShell window for the error (re-running this installer is safe: it resumes). If it keeps failing, report it at github.com/ut4-hub/ut4-install/issues." /SD IDOK
    Abort "Install failed (exit code $1)"
  ${EndIf}
SectionEnd
