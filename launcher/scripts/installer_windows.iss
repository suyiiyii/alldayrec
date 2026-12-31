; Inno Setup 6 installer script for AllDayRec Windows Desktop Launcher
;
; Invoked by launcher\scripts\package_windows.ps1 -BuildInstaller:
;   ISCC.exe /DMyAppVersion=0.1.0 /DMyStageDir=..\dist\AllDayRec-0.1.0-windows-x64 /DMyOutputDir=..\dist installer_windows.iss
;
; SmartScreen note:
;   Community builds are unsigned unless you configure Inno Setup's SignTool with an
;   Authenticode certificate. Users should verify SHA256SUMS.txt before bypassing SmartScreen.

#ifndef MyAppVersion
  #define MyAppVersion "0.1.0"
#endif
#ifndef MyStageDir
  #define MyStageDir "..\dist\AllDayRec-0.1.0-windows-x64"
#endif
#ifndef MyOutputDir
  #define MyOutputDir "..\dist"
#endif

[Setup]
AppId=com.alldayrec.launcher
AppName=AllDayRec
AppVersion={#MyAppVersion}
AppPublisher=AllDayRec Contributors
AppPublisherURL=https://alldayrec.suyiiyii.top/
AppSupportURL=https://github.com/suyiiyii/alldayrec/issues
DefaultDirName={localappdata}\Programs\AllDayRec
DefaultGroupName=AllDayRec
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
SetupIconFile=..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\alldayrec_launcher.exe
OutputDir={#MyOutputDir}
OutputBaseFilename=AllDayRec-{#MyAppVersion}-windows-x64-setup
LicenseFile=..\THIRD_PARTY_NOTICES.md

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Create a &desktop shortcut"; GroupDescription: "Additional icons:"; Flags: unchecked
Name: "autostart"; Description: "Start AllDayRec automatically when I sign in to Windows"; GroupDescription: "Startup:"; Flags: unchecked

[Files]
Source: "{#MyStageDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\AllDayRec"; Filename: "{app}\alldayrec_launcher.exe"
Name: "{autodesktop}\AllDayRec"; Filename: "{app}\alldayrec_launcher.exe"; Tasks: desktopicon

[Registry]
; Quoted executable path matching DesktopBridge::FormatQuotedRunValue
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "AllDayRec"; ValueData: """{app}\alldayrec_launcher.exe"""; Flags: uninsdeletevalue; Tasks: autostart

[Run]
Filename: "{app}\alldayrec_launcher.exe"; Description: "Launch AllDayRec"; Flags: nowait postinstall skipifsilent
