; InkFetch「本地安装版」打包脚本（Inno Setup 6）
;
;   scripts\build_installer.ps1 负责探测 ISCC 并调用它：
;     ISCC.exe /Qp /DMyAppVersion=2.9.1 /O<dist> scripts\installer\InkFetch.iss
;
; 与「免安装单文件版」的分工：
;   * 单文件版：拷到哪都能跑，靠自研 SFX 解到 %TEMP%，适合 U 盘/临时用；
;   * 安装版（本脚本）：装到用户目录、有开始菜单与桌面快捷方式、
;     支持覆盖升级与正常卸载，是日常使用的形态。
;
; 为什么单独做这个：自解压壳每次启动都要解包，且这种形态最容易触发
; Windows 的「未知发布者 / 此应用可能不安全」提示。安装版只在**安装那一次**
; 面对 SmartScreen，之后从快捷方式启动的是普通的本地程序，不再反复被拦。

#define MyAppName "墨取 InkFetch"
#define MyAppExeName "InkFetch.exe"
#define MyAppPublisher "app.inkfetch"
#define MyAppUrl "https://www.roambus.me/inkfetch/"

; 版本号由构建脚本通过 /DMyAppVersion=... 注入；缺省值只是防御，
; 正常构建一定带参（见 build_installer.ps1）。
#ifndef MyAppVersion
  #define MyAppVersion "0.0.0"
#endif
; Windows 版本资源需要纯数字版本号；预发布版展示用 MyAppVersion，资源用这个。
#ifndef MyAppNumericVersion
  #define MyAppNumericVersion "0.0.0"
#endif

; 某些由低完整性进程创建的工作区（例如浏览器/沙箱工具的目录）会带
; Mandatory Label\Low。新产生的 Setup EXE 会继承该标签，从那里启动时
; 也以 Low 完整性运行，进而无法写普通用户的 Temp、桌面、开始菜单和 HKCU。
; 编译前让 dist 目录恢复普通用户的 Medium 可继承标签。
#define InkFetchDistDir AddBackslash(SourcePath) + "..\..\dist"
#define InkFetchIcacls AddBackslash(SysPath) + "icacls.exe"
#if FileExists(InkFetchIcacls)
  #if Exec(InkFetchIcacls, AddQuotes(InkFetchDistDir) + " /setintegritylevel (OI)(CI)medium /C /Q", AddBackslash(SourcePath), 1, 0) != 0
    #error "无法将 dist 目录的完整性级别规范为 Medium（icacls 失败）"
  #endif
#endif

[Setup]
; AppId 是「同一个应用」的唯一凭据，**一旦发布就不要再改**。
; 覆盖安装（升级）靠的就是它：同 AppId 再跑一次安装器会原地升级，
; 控制面板里始终只有一条记录，用户目录与上次的快捷方式选择也会沿用。
AppId={{8E6E4C1A-2F3B-4D7A-9C51-6B0D2A4E7F13}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppVerName={#MyAppName} {#MyAppVersion}
AppPublisher={#MyAppPublisher}
AppPublisherURL={#MyAppUrl}
AppSupportURL={#MyAppUrl}
AppUpdatesURL={#MyAppUrl}
VersionInfoVersion={#MyAppNumericVersion}
VersionInfoCompany={#MyAppPublisher}
VersionInfoDescription={#MyAppName} 安装程序
VersionInfoProductName={#MyAppName}
VersionInfoProductVersion={#MyAppNumericVersion}

; 装到当前用户目录：全程不需要管理员权限，因此**不会**弹 UAC 的
; 「你要允许此应用对你的设备进行更改吗（发布者：未知）」那一屏。
; 这是「没有代码签名」时能少掉的一半提示。
DefaultDirName={localappdata}\Programs\InkFetch
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
; 允许从命令行覆盖（供需要装到 Program Files 的高级用户用）。
PrivilegesRequiredOverridesAllowed=commandline

OutputDir=..\..\dist
OutputBaseFilename=InkFetch-{#MyAppVersion}-windows-x64-setup
SetupIconFile=..\..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#MyAppExeName}
UninstallDisplayName={#MyAppName}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
ArchitecturesInstallIn64BitMode=x64compatible

; 覆盖安装时自动关掉正在运行的旧版本，避免「文件被占用」失败。
CloseApplications=yes
RestartApplications=yes

[Languages]
; 简体中文语言文件随仓库一起放（scripts\installer\languages\），
; 不依赖 Inno Setup 安装目录里是否恰好带了这个翻译：
;   * 官方安装包只自带 28 种语言，简体中文不在其中（要另下载）；
;   * 构建机上装没装过、装的是哪个版本，都不该影响能否出包。
Name: "chinesesimplified"; MessagesFile: "languages\ChineseSimplified.isl"

[Tasks]
; 两个**平级**任务 → 安装向导里就是两个独立复选框，用户可分别勾选。
; 注意不要写成 "快捷方式\开始菜单" 这种带反斜杠的形式：那会变成父子级联，
; 勾父项会强制勾子项，就不是「分别选择」了。
Name: "startmenu"; Description: "创建开始菜单快捷方式"; GroupDescription: "附加快捷方式（可多选）："
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "附加快捷方式（可多选）："

[InstallDelete]
; Flutter 的 data\ 是整目录替换（资源清单、shader、字体都在这儿）。
; 升级时先清掉旧目录，避免旧 AssetManifest 或旧 shader 残留导致
; 「界面资源错乱」这类很难查的问题。
Type: filesandordirs; Name: "{app}\data"

[Files]
Source: "..\..\build\windows\x64\runner\Release\*"; DestDir: "{app}"; \
  Flags: ignoreversion recursesubdirs createallsubdirs

; VC++ 运行时随应用一起装（app-local）。
;
; 为什么必须带上：InkFetch.exe 链接了 MSVC 运行时，而 Flutter 的 Release
; 目录里**不含**这几个 DLL。干净机器（没装过 VS 或 VC++ Redist 的）双击会
; 报「找不到 VCRUNTIME140.dll」直接起不来。
;
; 用 app-local 而不是让用户去装 VC++ Redist：少一个前置条件，少一次失败；
; 且不会因为 redist 版本/位数装错而再次失败。
; 这些 DLL 取自 VS 的 Redist 目录（不是 System32），随应用私有，互不干扰。
Source: "redist\vcruntime140.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "redist\vcruntime140_1.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "redist\msvcp140.dll"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
; Tasks: 关联让图标只在用户勾选了对应项时才创建。
; 这类带 Tasks 的图标**不受**「不要创建开始菜单文件夹」选项影响。
Name: "{autoprograms}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; \
  WorkingDir: "{app}"; Tasks: startmenu
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; \
  WorkingDir: "{app}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "立即运行 {#MyAppName}"; \
  Flags: nowait postinstall skipifsilent

[UninstallDelete]
; 只清理安装目录里由我们生成的残留；**不要**删 HKCU\Software\InkFetch
; （用户的设置、下载历史、续传状态都在那儿，卸载再装回来应该还在）。
Type: filesandordirs; Name: "{app}\data"

[Code]
procedure NormalizeInstalledExecutable(const FileName: String);
var
  ResultCode: Integer;
  IcaclsPath: String;
begin
  IcaclsPath := ExpandConstant('{sys}\icacls.exe');
  if not FileExists(IcaclsPath) then
  begin
    Log('icacls.exe not found; skipping integrity label normalization.');
    Exit;
  end;
  if not FileExists(FileName) then
  begin
    Log('Installed executable not found for label normalization: ' + FileName);
    Exit;
  end;

  // 只处理明确的文件，不递归遍历用户选择的已有目录。DACL 不变。
  if Exec(IcaclsPath,
      '"' + FileName + '" /setintegritylevel medium /C /Q',
      '', SW_HIDE, ewWaitUntilTerminated, ResultCode) and
     (ResultCode = 0) then
    Log('Normalized executable integrity label to Medium: ' + FileName)
  else
    Log(Format('Failed to normalize executable integrity label: %s (exit %d)', [FileName, ResultCode]));
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  ResultCode: Integer;
  IcaclsPath: String;
  AppDir: String;
begin
  if CurStep <> ssPostInstall then
    Exit;

  // 即使 Setup 自身以 Medium 运行，安装到带 Low 继承标签的目录时，
  // 新文件仍会继承 Low。Low 主程序无法写 %APPDATA%，Low 卸载器无法删除
  // HKCU 卸载项，而且后者可能只在日志记录 “Deletion failed (5)” 却返回成功。
  // 仅修改 {app} 目录本身的可继承标签（不 /T），让以后升级生成的文件也
  // 恢复 Medium；再修正本次两个关键 EXE，避免遍历目录中的其他文件。
  IcaclsPath := ExpandConstant('{sys}\icacls.exe');
  AppDir := ExpandConstant('{app}');
  if FileExists(IcaclsPath) then
  begin
    if Exec(IcaclsPath,
        '"' + AppDir + '" /setintegritylevel (OI)(CI)medium /C /Q',
        '', SW_HIDE, ewWaitUntilTerminated, ResultCode) and
       (ResultCode = 0) then
      Log('Normalized app directory inheritable integrity label to Medium: ' + AppDir)
    else
      Log(Format('Failed to normalize app directory integrity label (exit %d)', [ResultCode]));
  end;
  NormalizeInstalledExecutable(AppDir + '\InkFetch.exe');
  NormalizeInstalledExecutable(AppDir + '\unins000.exe');
end;
