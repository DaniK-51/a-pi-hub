; setup.iss - A-Pi-Hub installer for Windows (Inno Setup 6).
;
; Builds with:  iscc installer\windows\setup.iss   -> installer\windows\dist\a-pi-hub-setup.exe
; (CI does this on windows-latest; the build needs no admin and no secrets.)
;
; What it installs (per user, no admin required):
;   - the hub files (hub.mjs, mcp*.mjs, kill-tree.mjs, ui\ including the tray)
;   - Start Menu icons: the tray (supervisor) and the web console
;   - optional: desktop icon, tray autostart (Startup shortcut - the tray
;     keeps the hub alive, the Windows replacement for systemd)
;   - the token file %USERPROFILE%\.config\a-pi-hub\env (created by
;     init-env.ps1 if missing, 0600-equivalent ACL; existing tokens kept)
;
; Requirements: Node.js 22.19+ and a-pi (like every platform; see README).
; The installer checks node and hints at `winget install OpenJS.NodeJS`.
;
; Uninstall: stops the tray + hub process tree (stop-hub.ps1), removes the
; files and the Startup shortcut, and ASKS before deleting the settings/tokens
; (default: keep). pi/a-pi data (~\.pi, ~\.a-pi) is never touched.
;
; AppVersion must match HUB_VERSION in hub.mjs / SERVER_INFO.version in mcp.mjs.

#define AppName "A-Pi-Hub"
#define AppVersion "0.1.3"

[Setup]
AppId={{8D0B7A62-3E1C-4A2A-9F5E-2FD21B1E5A77}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher=a-pi-hub project
AppPublisherURL=https://github.com/DaniK-51/a-pi-hub
DefaultDirName={autopf}\A-Pi-Hub
DefaultGroupName=A-Pi-Hub
; Per-user install: no admin prompt, files under the user's own profile area.
PrivilegesRequired=lowest
OutputDir=dist
; Not "setup.exe": Windows app-compat shims every setup.exe and loads extra
; DLLs (version.dll) from unsafe locations - Inno warns against that name
; (DLL hijacking when run from a writable folder like Downloads).
OutputBaseFilename=a-pi-hub-setup
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
; The hub listens on 127.0.0.1 only; nothing to unblock on the firewall.
ChangesAssociations=no

[Tasks]
Name: "trayautostart"; Description: "Start the A-Pi-Hub tray when I sign in (the tray keeps the hub running)"; GroupDescription: "Startup:"; Flags: checkedonce
Name: "desktopicon"; Description: "Create a desktop icon (web console)"; GroupDescription: "Additional icons:"; Flags: unchecked

[Files]
; The hub core - same layout as install.sh on POSIX (hub.mjs resolves mcp.mjs,
; kill-tree.mjs and ui\ next to itself).
Source: "..\..\hub.mjs"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\..\mcp.mjs"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\..\mcp-client.mjs"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\..\kill-tree.mjs"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\..\ui\*"; DestDir: "{app}\ui"; Flags: ignoreversion recursesubdirs
Source: "..\..\README.md"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\..\TUNNEL.md"; DestDir: "{app}"; Flags: ignoreversion
Source: "init-env.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "stop-hub.ps1"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{group}\A-Pi-Hub Tray"; Filename: "powershell.exe"; Parameters: "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File ""{app}\ui\tray.ps1"""; WorkingDir: "{app}"; Comment: "A-Pi-Hub tray: supervises the hub, settings, console"
Name: "{group}\A-Pi-Hub Console"; Filename: "http://127.0.0.1:8788/"; Comment: "A-Pi-Hub web console"
Name: "{userstartup}\A-Pi-Hub Tray"; Filename: "powershell.exe"; Parameters: "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File ""{app}\ui\tray.ps1"""; WorkingDir: "{app}"; Tasks: trayautostart; Comment: "A-Pi-Hub tray: supervises the hub"
Name: "{userdesktop}\A-Pi-Hub Console"; Filename: "http://127.0.0.1:8788/"; Tasks: desktopicon

[Run]
; Idempotent: creates the token file only when missing (existing tokens kept),
; protects it with the 0600-equivalent ACL.
Filename: "powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\init-env.ps1"""; StatusMsg: "Setting up hub tokens..."; Flags: runhidden
Filename: "powershell.exe"; Parameters: "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File ""{app}\ui\tray.ps1"""; Description: "Start the A-Pi-Hub tray now"; Flags: nowait postinstall skipifsilent runhidden

[UninstallRun]
; Stop the tray + hub process tree BEFORE the files are removed.
Filename: "powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\stop-hub.ps1"""; RunOnceId: "StopHubTree"; Flags: runhidden

[Code]
// Node.js >= 22.19 check (README "Requirements"). A missing/old node is a
// warning with the winget hint, not a hard stop: the files install fine and
// the tray reports the problem honestly at startup.
function ParseNodeVersion(const S: String; var Major, Minor: Integer): Boolean;
var
  T: String;
  P: Integer;
begin
  Result := False;
  Major := -1;
  Minor := -1;
  T := Trim(S);
  if (T <> '') and (T[1] = 'v') then
    Delete(T, 1, 1);
  P := Pos('.', T);
  if P = 0 then
    exit;
  Major := StrToIntDef(Copy(T, 1, P - 1), -1);
  Delete(T, 1, P);
  P := Pos('.', T);
  if P = 0 then
    P := Length(T) + 1;
  Minor := StrToIntDef(Copy(T, 1, P - 1), -1);
  if (Major < 0) or (Minor < 0) then
    exit;
  Result := True;
end;

function InitializeSetup(): Boolean;
var
  ResultCode, Major, Minor: Integer;
  TmpFile, Ver: String;
  Lines: TArrayOfString;
  OK: Boolean;
begin
  Result := True;
  Major := 0;
  Minor := 0;
  Ver := '';
  TmpFile := ExpandConstant('{tmp}\a-pi-hub-node-version.txt');
  if Exec('cmd.exe', '/c node --version > "' + TmpFile + '" 2>nul', '', SW_HIDE, ewWaitUntilTerminated, ResultCode) then
    if ResultCode = 0 then
      if LoadStringsFromFile(TmpFile, Lines) then
        if GetArrayLength(Lines) > 0 then
          Ver := Trim(Lines[0]);
  OK := False;
  if (Ver <> '') and ParseNodeVersion(Ver, Major, Minor) then
    OK := (Major > 22) or ((Major = 22) and (Minor >= 19));
  if not OK then begin
    if MsgBox('Node.js 22.19 or newer is required to run A-Pi-Hub (found: ' + Ver + ').' + #13#10 + #13#10 +
              'Install it with:' + #13#10 + '    winget install OpenJS.NodeJS' + #13#10 + #13#10 +
              'Continue installing anyway? The hub will not start until Node.js is installed.',
              mbConfirmation, MB_YESNO) = IDNO then
      Result := False;
  end;
end;

// Uninstall: ask before deleting settings/tokens (default: keep). pi/a-pi
// data (~\.pi, ~\.a-pi) is never touched by the uninstaller. Silent uninstalls
// (/SILENT, /VERYSILENT) always keep the settings - no blocking dialogs.
procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  ConfigDir: String;
  Keep: Boolean;
begin
  if CurUninstallStep = usPostUninstall then begin
    ConfigDir := AddBackslash(GetEnv('USERPROFILE')) + '.config\a-pi-hub';
    if DirExists(ConfigDir) then begin
      Keep := True;
      if not UninstallSilent() then
        Keep := MsgBox('Keep the A-Pi-Hub settings and tokens?' + #13#10 + ConfigDir + #13#10 + #13#10 +
                  'Yes keeps them (recommended). No deletes the settings and tokens.',
                  mbConfirmation, MB_YESNO) = IDYES;
      if not Keep then
        DelTree(ConfigDir, True, True, True);
    end;
  end;
end;
