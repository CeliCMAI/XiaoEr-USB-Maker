; Inno Setup script - builds XiaoEr-USB-Maker-Setup-<version>.exe
; Compiled by Build-Installer.ps1 (passes /DAppVersion=... and /DOutDir=...)
#ifndef AppVersion
  #define AppVersion "3.0.0"
#endif
#ifndef OutDir
  #define OutDir "..\dist"
#endif
#define AppName "XiaoEr USB-Maker"
#define AppExe  "XiaoEr USB-Maker.exe"

[Setup]
AppId={{6B0F7C1E-3D52-4A7B-9C61-5E2A8D9F4B10}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher=NEKOFLY
DefaultDirName={autopf}\{#AppName}
DefaultGroupName={#AppName}
UninstallDisplayIcon={app}\{#AppExe}
SetupIconFile=..\icon.ico
OutputDir={#OutDir}
OutputBaseFilename=XiaoEr-USB-Maker-Setup-{#AppVersion}
Compression=lzma2
SolidCompression=yes
PrivilegesRequired=admin
ArchitecturesInstallIn64BitMode=x64compatible
WizardStyle=modern
DisableProgramGroupPage=yes

[Tasks]
Name: "desktopicon"; Description: "Create a &desktop shortcut"; GroupDescription: "Additional shortcuts:"

[Files]
Source: "..\{#AppExe}"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\icon.ico";  DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\{#AppName}"; Filename: "{app}\{#AppExe}"; IconFilename: "{app}\icon.ico"
Name: "{autodesktop}\{#AppName}";  Filename: "{app}\{#AppExe}"; IconFilename: "{app}\icon.ico"; Tasks: desktopicon

[Run]
Filename: "{app}\{#AppExe}"; Description: "Launch {#AppName}"; Flags: nowait postinstall skipifsilent runascurrentuser
