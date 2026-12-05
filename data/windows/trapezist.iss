; Inno Setup script for the Windows installer. CI builds it from the bundle folder:
;   ISCC /DBundleDir=<bundle> trapezist.iss
; Everything it writes to the registry, it removes on uninstall.

#ifndef BundleDir
  #define BundleDir "..\..\trapezist-windows-x86_64"
#endif
; The version build.zig put in tpz.exe
#define AppVersion GetStringFileInfo(AddBackslash(BundleDir) + "bin\tpz.exe", "ProductVersion")
#if AppVersion == ""
  #error tpz.exe has no ProductVersion
#endif

; The file types Trapezist offers to open, as in the .desktop file
#define TypeCount 7
#dim Exts[TypeCount]
#dim TypeNames[TypeCount]
#define Exts[0] ".pdf"
#define TypeNames[0] "PDF Document"
#define Exts[1] ".epub"
#define TypeNames[1] "EPUB Book"
#define Exts[2] ".mobi"
#define TypeNames[2] "Mobipocket Book"
#define Exts[3] ".fb2"
#define TypeNames[3] "FictionBook"
#define Exts[4] ".xps"
#define TypeNames[4] "XPS Document"
#define Exts[5] ".oxps"
#define TypeNames[5] "OpenXPS Document"
#define Exts[6] ".cbz"
#define TypeNames[6] "Comic Book"

[Setup]
AppId={{86A7F5DA-5600-490F-A8EE-A8213223290C}
AppName=Trapezist
AppVersion={#AppVersion}
AppVerName=Trapezist {#AppVersion}
AppPublisherURL=https://github.com/arrufat/trapezist
; For the current user, in %LOCALAPPDATA%\Programs, without admin rights; the first page
; offers an install for all users instead
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
DefaultDirName={autopf}\Trapezist
DisableProgramGroupPage=yes
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
; Tell Explorer, after installing and uninstalling, that the file types changed
ChangesAssociations=yes
SetupIconFile=trapezist.ico
UninstallDisplayIcon={app}\bin\tpz.exe
UninstallDisplayName=Trapezist
OutputBaseFilename=trapezist-setup-x86_64
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern

[Tasks]
Name: fileassoc; Description: "Offer Trapezist to open PDF, EPUB, MOBI, FB2, XPS and CBZ files"; GroupDescription: "File types:"
Name: desktopicon; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#BundleDir}\*"; DestDir: "{app}"; Flags: recursesubdirs createallsubdirs ignoreversion

[Icons]
Name: "{autoprograms}\Trapezist"; Filename: "{app}\bin\tpz.exe"
Name: "{autodesktop}\Trapezist"; Filename: "{app}\bin\tpz.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\bin\tpz.exe"; Description: "{cm:LaunchProgram,Trapezist}"; Flags: nowait postinstall skipifsilent

; Windows lets only the user choose the default app for a type. These entries make
; Trapezist one of the choices: in Open with, and in Settings > Default apps. Each key the
; installer creates is deleted on uninstall; in keys it shares, such as .pdf, only its own
; values are.
[Registry]
; The app, for Open with
Root: HKA; Subkey: "Software\Classes\Applications\tpz.exe"; ValueType: string; ValueName: "FriendlyAppName"; ValueData: "Trapezist"; Flags: uninsdeletekey; Tasks: fileassoc
Root: HKA; Subkey: "Software\Classes\Applications\tpz.exe\shell\open\command"; ValueType: string; ValueData: """{app}\bin\tpz.exe"" ""%1"""; Tasks: fileassoc
; The app, for Default apps
Root: HKA; Subkey: "Software\Trapezist"; Flags: uninsdeletekey; Tasks: fileassoc
Root: HKA; Subkey: "Software\Trapezist\Capabilities"; ValueType: string; ValueName: "ApplicationName"; ValueData: "Trapezist"; Tasks: fileassoc
Root: HKA; Subkey: "Software\Trapezist\Capabilities"; ValueType: string; ValueName: "ApplicationDescription"; ValueData: "Read and annotate PDF, EPUB, XPS and comic book files"; Tasks: fileassoc
Root: HKA; Subkey: "Software\RegisteredApplications"; ValueType: string; ValueName: "Trapezist"; ValueData: "Software\Trapezist\Capabilities"; Flags: uninsdeletevalue; Tasks: fileassoc
; Each type: a ProgID of its own, which names the type and opens it
#sub TypeEntries
Root: HKA; Subkey: "Software\Classes\Trapezist{#Exts[I]}"; ValueType: string; ValueData: "{#TypeNames[I]}"; Flags: uninsdeletekey; Tasks: fileassoc
Root: HKA; Subkey: "Software\Classes\Trapezist{#Exts[I]}\DefaultIcon"; ValueType: string; ValueData: "{app}\bin\tpz.exe,0"; Tasks: fileassoc
Root: HKA; Subkey: "Software\Classes\Trapezist{#Exts[I]}\shell\open\command"; ValueType: string; ValueData: """{app}\bin\tpz.exe"" ""%1"""; Tasks: fileassoc
Root: HKA; Subkey: "Software\Classes\{#Exts[I]}\OpenWithProgids"; ValueType: string; ValueName: "Trapezist{#Exts[I]}"; ValueData: ""; Flags: uninsdeletevalue; Tasks: fileassoc
Root: HKA; Subkey: "Software\Classes\Applications\tpz.exe\SupportedTypes"; ValueType: string; ValueName: "{#Exts[I]}"; ValueData: ""; Tasks: fileassoc
Root: HKA; Subkey: "Software\Trapezist\Capabilities\FileAssociations"; ValueType: string; ValueName: "{#Exts[I]}"; ValueData: "Trapezist{#Exts[I]}"; Tasks: fileassoc
#endsub
#define I
#for {I = 0; I < TypeCount; I++} TypeEntries

[Code]
// The app keeps its settings and signatures in %LOCALAPPDATA%\trapezist, and copies of
// images in GLib's cache folder. The cache always goes; the rest, if the user says so.
procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Data: String;
begin
  if CurUninstallStep <> usPostUninstall then
    Exit;
  DelTree(ExpandConstant('{localappdata}\Microsoft\Windows\INetCache\trapezist'), True, True, True);
  Data := ExpandConstant('{localappdata}\trapezist');
  if DirExists(Data) and not UninstallSilent then
    if MsgBox('Also remove your Trapezist settings and saved signatures?',
              mbConfirmation, MB_YESNO or MB_DEFBUTTON2) = IDYES then
      DelTree(Data, True, True, True);
end;
