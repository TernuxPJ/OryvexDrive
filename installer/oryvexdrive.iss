; OryvexDrive — Inno Setup Windows Installer Script
; Copyright (c) 2026 Oryvex

#define MyAppName "OryvexDrive"
#define MyAppVersion "1.0.10"
#define MyAppPublisher "Oryvex"
#define MyAppURL "https://github.com/oryvexofficial/OryvexDrive"
#define MyAppExeName "OryvexDrive.exe"
#define BuildDir "..\build\windows\x64\runner\Release"

[Setup]
AppId={{8D6B4F29-7F41-4A1E-9C30-6C2A8E4B2026}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppVerName={#MyAppName} {#MyAppVersion}
AppPublisher={#MyAppPublisher}
AppPublisherURL={#MyAppURL}
AppSupportURL={#MyAppURL}/issues
AppUpdatesURL={#MyAppURL}/releases
DefaultDirName={autopf}\{#MyAppName}
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
LicenseFile=..\LICENSE
OutputDir=output
OutputBaseFilename=OryvexDrive-v{#MyAppVersion}-Setup
SetupIconFile=..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#MyAppExeName}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=admin
CloseApplications=yes

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked
Name: "installwinfsp"; Description: "Install WinFsp filesystem driver (recommended for unlimited file sizes)"; GroupDescription: "Filesystem Driver:"

[Files]
Source: "{#BuildDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "..\vendor\rclone.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\vendor\tdlib\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs skipifsourcedoesntexist
Source: "..\vendor\winfsp.msi"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Run]
Filename: "msiexec.exe"; Parameters: "/i ""{app}\winfsp.msi"" /qn /norestart"; StatusMsg: "Installing WinFsp filesystem driver..."; Flags: runhidden waituntilterminated; Tasks: installwinfsp
Filename: "{app}\{#MyAppExeName}"; Description: "{cm:LaunchProgram,{#StringChange(MyAppName, '&', '&&')}}"; Flags: nowait postinstall skipifsilent
