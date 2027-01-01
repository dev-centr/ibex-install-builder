module easyinstaller.plugins.nsis;

import easyinstaller.plugin;
import easyinstaller.project : InstallerProject, OptionalComponent, defaultComponentSilentFlag, effectiveShims, extra, extraFlag, filesIncludeName, startMenuShortcutWarnings, useLegacyRawPath, wantsStartMenuShortcut, writeUpdateConfigFile;
import easyinstaller.shim_registry : stageOshShimAssets;
import std.algorithm : canFind, endsWith;
import std.array : appender;
import std.file : exists, isDir, mkdirRecurse, write;
import std.format : formattedWrite;
import std.path : buildPath, dirName;
import std.process : Config, environment, execute;
import std.stdio : stderr;
import std.string : indexOf, lastIndexOf, replace, split, strip, toLower;

final class NsisPlugin : InstallerPlugin
{
    string id() { return "nsis"; }
    string displayName() { return "NSIS"; }
    string[] targets() { return ["windows"]; }
    bool canBuild() { return detectTool().length > 0; }

    string detectTool()
    {
        auto w = which("makensis");
        if (w.length)
            return w;
        version (Windows)
        {
            auto localAppData = environment.get("LOCALAPPDATA", "");
            string[] candidates = [
                `C:\Program Files (x86)\NSIS\makensis.exe`,
                `C:\Program Files\NSIS\makensis.exe`,
            ];
            if (localAppData.length)
            {
                candidates ~= buildPath(localAppData, "Programs", "NSIS", "makensis.exe");
                candidates ~= buildPath(localAppData, "Programs", "NSIS-portable", "makensis.exe");
            }
            foreach (c; candidates)
                if (exists(c))
                    return c;
        }
        return "";
    }

    string guiName() { return "NSIS / HM NIS Edit"; }
    string guiInstallUrl() { return "https://nsis.sourceforge.io/Download"; }
    string guiDetectHint() { return "Install NSIS so makensis is on PATH"; }
    string installPlaybook() { return "install-nsis.cmk"; }
    ExtraField[] extrasSchema()
    {
        return [
            ExtraField("installDir", "string", "", `NSIS InstallDir (default: $LOCALAPPDATA\${PRODUCT_NAME} for user, $PROGRAMFILES64\${PRODUCT_NAME} for admin)`),
            ExtraField("requestExecutionLevel", "string", "", "user (default for user scope) or admin (default for machine scope)"),
            ExtraField("allowMachineInstall", "bool", "true", "Show UAC-gated 'Install for all users (Program Files)' radio option on user-scope installers"),
            ExtraField("machineInstallDir", "string", "", `Program Files install directory when All Users is selected (default: $PROGRAMFILES64\<leaf>)`),
            ExtraField("outFile", "string", "", "OutFile name (default: <name>-setup.exe)"),
            ExtraField("compressor", "string", "lzma", "NSIS compression method (lzma, zlib, bzip2, none)"),
            ExtraField("startMenuName", "string", "${PRODUCT_NAME}", "Start menu shortcut name"),
            ExtraField("startMenuFolder", "string", "", "Optional Start menu subfolder under $SMPROGRAMS (e.g. DevCentr)"),
            ExtraField("startMenuComment", "string", "", "Start menu shortcut description comment"),
            ExtraField("startMenuKeywords", "string", "", "Semicolon-separated Start menu search keywords written to the shortcut"),
            ExtraField("startMenuAliases", "string", "", "Comma-separated Start menu aliases as Name=exe. Each alias needs its own executable path so Windows keeps a separate Start entry"),
            ExtraField("legacyStartMenuNames", "string", "", "Comma-separated legacy Start menu shortcut names (relative to $SMPROGRAMS, without .lnk) to delete on install and uninstall"),
            ExtraField("appPathAliases", "string", "", "Comma-separated App Paths executable aliases (e.g. DevHome.exe,DevCentr.exe) registered under HKCU/HKLM App Paths"),
        ];
    }
    string detectGui()
    {
        auto mk = detectTool();
        if (mk.length)
        {
            auto nsis = buildPath(dirName(mk), "NSIS.exe");
            if (exists(nsis))
                return nsis;
        }
        version (Windows)
        {
            auto localAppData = environment.get("LOCALAPPDATA", "");
            string[] candidates = [
                `C:\Program Files (x86)\NSIS\NSIS.exe`,
                `C:\Program Files\NSIS\NSIS.exe`,
            ];
            if (localAppData.length)
            {
                candidates ~= buildPath(localAppData, "Programs", "NSIS", "NSIS.exe");
                candidates ~= buildPath(localAppData, "Programs", "NSIS-portable", "NSIS.exe");
            }
            foreach (c; candidates)
                if (exists(c))
                    return c;
        }
        return "";
    }
    string designerSource(const ref InstallerProject project, string outDir)
    {
        return buildPath(outDir, project.name ~ ".nsi");
    }

    string emitSources(const ref InstallerProject project, string outDir)
    {
        if (!exists(outDir))
            mkdirRecurse(outDir);
        auto nsi = buildPath(outDir, project.name ~ ".nsi");
        auto outFile = extra(project, "outFile", project.name ~ "-setup.exe");
        auto isMachineScope = project.shimScope.toLower == "machine";
        auto execLevel = extra(project, "requestExecutionLevel", isMachineScope ? "admin" : "user");
        auto isAdmin = execLevel.toLower == "admin";
        auto allowMachine = !isAdmin && extraFlag(project, "allowMachineInstall", true);
        auto defaultInstallDir = isAdmin
            ? `$PROGRAMFILES64\${PRODUCT_NAME}`
            : `$LOCALAPPDATA\${PRODUCT_NAME}`;
        auto installDir = extra(project, "installDir", defaultInstallDir);
        auto machineDir = extra(project, "machineInstallDir", deriveMachineInstallDir(installDir));
        auto regRoot = isAdmin ? "HKLM" : "HKCU";
        auto shims = effectiveShims(project);
        auto legacyPath = useLegacyRawPath(project);
        auto scopeArg = isMachineScope ? "Machine" : "User";
        auto compressor = extra(project, "compressor", "lzma").toLower;
        auto hasUpdates = project.updates.configured;
        if (hasUpdates)
            writeUpdateConfigFile(project, buildPath(outDir, "update-config.kdl"));

        if (shims.length > 0)
        {
            auto staged = stageOshShimAssets(outDir, shims[0].command, project.id);
            if (!staged.stubPath.length)
            {
                stderr.writeln("warning: osh-shim.exe not found; NSIS shim installers require osh-shim.exe (build with `dub build -c osh-shim` or set OSH_SHIM_STUB).");
            }
        }

        auto wantShortcut = wantsStartMenuShortcut(project);
        auto smName = extra(project, "startMenuName", "${PRODUCT_NAME}");
        auto smFolder = normalizeRelBackslash(extra(project, "startMenuFolder", ""));
        auto smComment = extra(project, "startMenuComment", "");
        auto smKeywords = extra(project, "startMenuKeywords", "");
        auto smAliases = parseStartMenuAliases(extra(project, "startMenuAliases", ""));
        auto legacySmNames = parseLegacyShortcutList(extra(project, "legacyStartMenuNames", ""));
        auto appPathAliases = parseCsvList(extra(project, "appPathAliases", ""));
        if (smKeywords.length)
            write(buildPath(outDir, "set-start-keywords.ps1"), startKeywordsScript());
        foreach (warning; startMenuShortcutWarnings(project))
        {
            stderr.writeln("warning: ", warning);
        }

        auto sb = appender!string();
        auto hasComponents = project.components.length > 0;
        sb.formattedWrite("Unicode true\n");
        sb.formattedWrite("!include \"FileFunc.nsh\"\n");
        sb.formattedWrite("!include \"LogicLib.nsh\"\n");
        if (hasComponents)
            sb.formattedWrite("!include \"Sections.nsh\"\n");
        if (allowMachine)
        {
            sb.formattedWrite("!include \"nsDialogs.nsh\"\n");
            sb.formattedWrite("!include \"WinMessages.nsh\"\n");
        }
        if (compressor == "none")
            sb.formattedWrite("SetCompress off\n");
        else if (compressor.length)
            sb.formattedWrite("SetCompressor %s\n", compressor);
        sb.formattedWrite("!define PRODUCT_NAME \"%s\"\n", escapeNsisLiteral(project.name));
        sb.formattedWrite("!define PRODUCT_VERSION \"%s\"\n", escapeNsisLiteral(project.version_));
        sb.formattedWrite("!define PRODUCT_PUBLISHER \"%s\"\n", escapeNsisLiteral(project.publisher));
        sb.formattedWrite("!define PRODUCT_ID \"%s\"\n", escapeNsisLiteral(uninstallKey(project)));
        sb.formattedWrite("Name \"${PRODUCT_NAME}\"\n");
        sb.formattedWrite("OutFile \"%s\"\n", escapeNsisQuotesOnly(outFile));
        sb.formattedWrite("InstallDir \"%s\"\n", escapeNsisQuotesOnly(installDir));
        sb.formattedWrite("!define UNINSTALL_KEY \"Software\\\\Microsoft\\\\Windows\\\\CurrentVersion\\\\Uninstall\\\\${PRODUCT_ID}\"\n");
        sb.formattedWrite("InstallDirRegKey %s \"${UNINSTALL_KEY}\" \"InstallLocation\"\n", regRoot);
        sb.formattedWrite("RequestExecutionLevel %s\n", execLevel);
        if (allowMachine)
            sb.formattedWrite("Page custom IbexScopePageCreate IbexScopePageLeave\n");
        if (hasComponents)
            sb.formattedWrite("Page components\n");
        sb.formattedWrite("Page directory\n");
        sb.formattedWrite("Page instfiles\n");
        sb.formattedWrite("UninstPage uninstConfirm\n");
        sb.formattedWrite("UninstPage instfiles\n\n");

        sb.put("Var IbexLogPath\n");
        sb.put("Var IbexVerbose\n");
        sb.put("Var IbexStdOut\n");
        sb.put("Var IbexStdErr\n");
        if (!allowMachine && hasComponents)
            sb.put("Var IbexCmdParams\n");
        if (allowMachine)
        {
            sb.put("Var IbexIsAllUsers\n");
            sb.put("Var IbexScopeDlg\n");
            sb.put("Var IbexRadioUser\n");
            sb.put("Var IbexRadioAll\n");
            sb.put("Var IbexCmdParams\n");
            sb.put("Var IbexScopeArg\n");
            sb.formattedWrite("\nFunction .onInit\n");
            sb.put("  StrCpy $IbexIsAllUsers \"0\"\n");
            sb.put("  StrCpy $IbexScopeArg \"User\"\n");
            sb.put("  SetShellVarContext current\n");
            sb.put("  ${GetParameters} $IbexCmdParams\n");
            sb.put("  ClearErrors\n");
            sb.put("  ${GetOptions} $IbexCmdParams \"/ALLUSERS\" $R0\n");
            sb.put("  ${IfNot} ${Errors}\n");
            sb.put("    UserInfo::GetAccountType\n");
            sb.put("    Pop $R1\n");
            sb.put("    ${If} $R1 == \"Admin\"\n");
            sb.put("      StrCpy $IbexIsAllUsers \"1\"\n");
            sb.put("      StrCpy $IbexScopeArg \"Machine\"\n");
            sb.put("      SetShellVarContext all\n");
            sb.put("      SetRegView 64\n");
            sb.put("      ClearErrors\n");
            sb.put("      ${GetOptions} $IbexCmdParams \"/D=\" $R2\n");
            sb.put("      ${If} ${Errors}\n");
            sb.put("        ReadRegStr $R3 HKLM \"${UNINSTALL_KEY}\" \"InstallLocation\"\n");
            sb.put("        ${If} $R3 != \"\"\n");
            sb.put("          StrCpy $INSTDIR $R3\n");
            sb.put("        ${Else}\n");
            sb.formattedWrite("          StrCpy $INSTDIR \"%s\"\n", escapeNsisQuotesOnly(machineDir));
            sb.put("        ${EndIf}\n");
            sb.put("      ${EndIf}\n");
            sb.put("    ${Else}\n");
            sb.put("      ExecShell \"runas\" \"$EXEPATH\" \"$IbexCmdParams\"\n");
            sb.put("      Quit\n");
            sb.put("    ${EndIf}\n");
            sb.put("  ${EndIf}\n");
            if (hasComponents)
                sb.put("  Call IbexApplyComponentFlags\n");
            sb.put("FunctionEnd\n\n");

            sb.put("Function IbexScopeOnChange\n");
            sb.put("  Pop $0\n");
            sb.put("  ${NSD_GetState} $IbexRadioAll $0\n");
            sb.put("  GetDlgItem $1 $HWNDPARENT 1\n");
            sb.put("  ${If} $0 == ${BST_CHECKED}\n");
            sb.put("    SendMessage $1 0x160C 0 1\n"); // BCM_SETSHIELD
            sb.put("  ${Else}\n");
            sb.put("    SendMessage $1 0x160C 0 0\n");
            sb.put("  ${EndIf}\n");
            sb.put("FunctionEnd\n\n");

            sb.put("Function IbexScopePageCreate\n");
            sb.put("  ${If} ${Silent}\n");
            sb.put("    Abort\n");
            sb.put("  ${EndIf}\n");
            sb.put("  ${If} $IbexIsAllUsers == \"1\"\n");
            sb.put("    Abort\n");
            sb.put("  ${EndIf}\n");
            sb.put("  nsDialogs::Create 1018\n");
            sb.put("  Pop $IbexScopeDlg\n");
            sb.put("  ${If} $IbexScopeDlg == error\n");
            sb.put("    Abort\n");
            sb.put("  ${EndIf}\n");
            sb.put("  ${NSD_CreateLabel} 0 0 100% 18u \"Choose who should be able to use ${PRODUCT_NAME}:\"\n");
            sb.put("  Pop $0\n");
            sb.put("  ${NSD_CreateRadioButton} 8u 24u 95% 14u \"Install just for me (recommended)\"\n");
            sb.put("  Pop $IbexRadioUser\n");
            sb.put("  ${NSD_Check} $IbexRadioUser\n");
            sb.put("  ${NSD_OnClick} $IbexRadioUser IbexScopeOnChange\n");
            sb.put("  ${NSD_CreateLabel} 20u 39u 90% 24u \"Installs to your user folder with silent automatic updates (no admin prompt).\"\n");
            sb.put("  Pop $0\n");
            sb.put("  ${NSD_CreateRadioButton} 8u 70u 95% 14u \"Install for all users (Program Files)\"\n");
            sb.put("  Pop $IbexRadioAll\n");
            sb.put("  ${NSD_OnClick} $IbexRadioAll IbexScopeOnChange\n");
            sb.put("  ${NSD_CreateLabel} 20u 85u 90% 26u \"Installs for all Windows accounts in Program Files (requires administrator approval via UAC).\"\n");
            sb.put("  Pop $0\n");
            sb.put("  GetDlgItem $1 $HWNDPARENT 1\n");
            sb.put("  SendMessage $1 0x160C 0 0\n");
            sb.put("  nsDialogs::Show\n");
            sb.put("FunctionEnd\n\n");

            sb.put("Function IbexScopePageLeave\n");
            sb.put("  ${NSD_GetState} $IbexRadioAll $0\n");
            sb.put("  ${If} $0 == ${BST_CHECKED}\n");
            sb.put("    UserInfo::GetAccountType\n");
            sb.put("    Pop $R1\n");
            sb.put("    ${If} $R1 == \"Admin\"\n");
            sb.put("      StrCpy $IbexIsAllUsers \"1\"\n");
            sb.put("      StrCpy $IbexScopeArg \"Machine\"\n");
            sb.put("      SetShellVarContext all\n");
            sb.put("      SetRegView 64\n");
            sb.formattedWrite("      StrCpy $INSTDIR \"%s\"\n", escapeNsisQuotesOnly(machineDir));
            sb.put("    ${Else}\n");
            sb.put("      ClearErrors\n");
            sb.put("      ExecShell \"runas\" \"$EXEPATH\" \"/ALLUSERS $IbexCmdParams\"\n");
            sb.put("      ${If} ${Errors}\n");
            sb.put("        Abort\n");
            sb.put("      ${EndIf}\n");
            sb.put("      Quit\n");
            sb.put("    ${EndIf}\n");
            sb.put("  ${EndIf}\n");
            sb.put("FunctionEnd\n\n");

            sb.put("Function un.onInit\n");
            sb.put("  StrCpy $IbexIsAllUsers \"0\"\n");
            sb.put("  StrCpy $IbexScopeArg \"User\"\n");
            sb.put("  SetShellVarContext current\n");
            sb.put("  SetRegView 64\n");
            sb.put("  ReadRegStr $R0 HKLM \"${UNINSTALL_KEY}\" \"InstallLocation\"\n");
            sb.put("  ${If} $R0 != \"\"\n");
            sb.put("  ${AndIf} $R0 == $INSTDIR\n");
            sb.put("    StrCpy $IbexIsAllUsers \"1\"\n");
            sb.put("    StrCpy $IbexScopeArg \"Machine\"\n");
            sb.put("    SetShellVarContext all\n");
            sb.put("    UserInfo::GetAccountType\n");
            sb.put("    Pop $R1\n");
            sb.put("    ${If} $R1 != \"Admin\"\n");
            sb.put("      ${GetParameters} $R2\n");
            sb.put("      ExecShell \"runas\" \"$EXEPATH\" \"$R2\"\n");
            sb.put("      Quit\n");
            sb.put("    ${EndIf}\n");
            sb.put("  ${EndIf}\n");
            sb.put("FunctionEnd\n");
        }
        sb.put("\n");
        sb.put("!macro DEFINE_IBEX_LOG PREFIX DEFAULT_DIR DEFAULT_FILE\n");
        sb.put("Function ${PREFIX}IbexLogInit\n");
        sb.put("  Push $R0\n  Push $R1\n  Push $R2\n");
        sb.put("  StrCpy $IbexVerbose \"0\"\n");
        sb.put("  StrCpy $IbexLogPath \"${DEFAULT_DIR}\\${DEFAULT_FILE}\"\n");
        sb.put("  ${GetParameters} $R0\n");
        sb.put("  ClearErrors\n");
        sb.put("  ${GetOptions} $R0 \"/LOG=\" $R1\n");
        sb.put("  ${IfNot} ${Errors}\n");
        sb.put("    ${If} $R1 != \"\"\n");
        sb.put("      StrCpy $IbexLogPath $R1\n");
        sb.put("    ${EndIf}\n");
        sb.put("  ${EndIf}\n");
        sb.put("  ClearErrors\n");
        sb.put("  ${GetOptions} $R0 \"/HEADLESS\" $R1\n");
        sb.put("  ${IfNot} ${Errors}\n");
        sb.put("    StrCpy $IbexVerbose \"1\"\n");
        sb.put("  ${EndIf}\n");
        sb.put("  ClearErrors\n");
        sb.put("  ${GetOptions} $R0 \"/VERBOSE\" $R1\n");
        sb.put("  ${IfNot} ${Errors}\n");
        sb.put("    StrCpy $IbexVerbose \"1\"\n");
        sb.put("  ${EndIf}\n");
        sb.put("  ClearErrors\n");
        sb.put("  ${GetParent} $IbexLogPath $R2\n");
        sb.put("  ${If} $R2 != \"\"\n");
        sb.put("    CreateDirectory $R2\n");
        sb.put("  ${EndIf}\n");
        sb.put("  System::Call 'kernel32::GetStdHandle(i -11) p .r1'\n");
        sb.put("  StrCpy $IbexStdOut $1\n");
        sb.put("  System::Call 'kernel32::GetStdHandle(i -12) p .r1'\n");
        sb.put("  StrCpy $IbexStdErr $1\n");
        sb.put("  ${If} $IbexStdOut == 0\n");
        sb.put("  ${OrIf} $IbexStdOut == -1\n");
        sb.put("    ${If} $IbexStdErr == 0\n");
        sb.put("    ${OrIf} $IbexStdErr == -1\n");
        sb.put("      ${If} ${Silent}\n");
        sb.put("      ${OrIf} $IbexVerbose == \"1\"\n");
        sb.put("        System::Call 'kernel32::AttachConsole(i -1) i .r2'\n");
        sb.put("        ${If} $2 != 0\n");
        sb.put("          System::Call 'kernel32::GetStdHandle(i -11) p .r1'\n");
        sb.put("          StrCpy $IbexStdOut $1\n");
        sb.put("          System::Call 'kernel32::GetStdHandle(i -12) p .r1'\n");
        sb.put("          StrCpy $IbexStdErr $1\n");
        sb.put("        ${EndIf}\n");
        sb.put("      ${EndIf}\n");
        sb.put("    ${EndIf}\n");
        sb.put("  ${EndIf}\n");
        sb.put("  Pop $R2\n  Pop $R1\n  Pop $R0\n");
        sb.put("FunctionEnd\n\n");
        sb.put("Function ${PREFIX}IbexLogWrite\n");
        sb.put("  ; Stack: msg, level (INF|ERR|FATAL)\n");
        sb.put("  Exch $R4\n  Exch\n  Exch $R5\n");
        sb.put("  Push $0\n  Push $1\n  Push $2\n  Push $3\n  Push $R6\n");
        sb.put("  StrCpy $0 \"[ibex][$R4] $R5\"\n");
        sb.put("  ${If} $IbexLogPath != \"\"\n");
        sb.put("    ClearErrors\n");
        sb.put("    FileOpen $R6 $IbexLogPath a\n");
        sb.put("    ${IfNot} ${Errors}\n");
        sb.put("      FileSeek $R6 0 END\n");
        sb.put("      FileWrite $R6 \"$0$\\r$\\n\"\n");
        sb.put("      FileClose $R6\n");
        sb.put("    ${EndIf}\n");
        sb.put("  ${EndIf}\n");
        sb.put("  StrCpy $1 \"0\"\n");
        sb.put("  ${If} $R4 == \"ERR\"\n");
        sb.put("  ${OrIf} $R4 == \"FATAL\"\n");
        sb.put("    StrCpy $1 $IbexStdErr\n");
        sb.put("  ${ElseIf} $IbexVerbose == \"1\"\n");
        sb.put("    StrCpy $1 $IbexStdOut\n");
        sb.put("  ${EndIf}\n");
        sb.put("  ${If} $1 != \"\"\n");
        sb.put("  ${AndIf} $1 != 0\n");
        sb.put("  ${AndIf} $1 != -1\n");
        sb.put("    StrCpy $0 \"$0$\\r$\\n\"\n");
        sb.put("    StrLen $2 $0\n");
        sb.put("    System::Call 'kernel32::WriteFile(p r1, m r0, i r2, *i .r3, p 0)'\n");
        sb.put("  ${EndIf}\n");
        sb.put("  Pop $R6\n  Pop $3\n  Pop $2\n  Pop $1\n  Pop $0\n  Pop $R5\n  Pop $R4\n");
        sb.put("FunctionEnd\n");
        sb.put("!macroend\n");
        sb.put("!insertmacro DEFINE_IBEX_LOG \"\" \"$LOCALAPPDATA\\ibex\\logs\" \"${PRODUCT_ID}-install.log\"\n");
        sb.put("!insertmacro DEFINE_IBEX_LOG \"un.\" \"$LOCALAPPDATA\\ibex\\logs\" \"${PRODUCT_ID}-uninstall.log\"\n");
        sb.put("!macro IBEX_LOG LEVEL MSG\n");
        sb.put("  Push `${MSG}`\n  Push `${LEVEL}`\n  Call IbexLogWrite\n");
        sb.put("!macroend\n");
        sb.put("!macro IBEX_UNLOG LEVEL MSG\n");
        sb.put("  Push `${MSG}`\n  Push `${LEVEL}`\n  Call un.IbexLogWrite\n");
        sb.put("!macroend\n\n");

        enum string stopProcsBlock =
            "  ; Resolve native 64-bit PowerShell when running under 32-bit WOW64 so Get-Process reads 64-bit process paths\n"
            ~ "  StrCpy $R9 \"$SYSDIR\\WindowsPowerShell\\v1.0\\powershell.exe\"\n"
            ~ "  IfFileExists \"$WINDIR\\Sysnative\\WindowsPowerShell\\v1.0\\powershell.exe\" 0 +2\n"
            ~ "  StrCpy $R9 \"$WINDIR\\Sysnative\\WindowsPowerShell\\v1.0\\powershell.exe\"\n"
            ~ "  ; Stop any running processes launched from $INSTDIR so upgrade/uninstall files are not locked\n"
            ~ "  System::Call 'Kernel32::SetEnvironmentVariable(t \"IBEX_INSTDIR\", t \"$INSTDIR\")'\n"
            ~ "  nsExec::ExecToStack /TIMEOUT=25000 `\"$R9\" -NoProfile -InputFormat None -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -Command \"$$d=$$env:IBEX_INSTDIR; if ($$d -and (Test-Path -LiteralPath $$d)) { $$p=[IO.Path]::GetFullPath($$d).TrimEnd([char]92)+[char]92; $$procs=@(Get-Process | Where-Object { $$_.Id -ne $$PID -and $$_.Path -and [IO.Path]::GetFullPath($$_.Path).StartsWith($$p,[StringComparison]::OrdinalIgnoreCase) }); if ($$procs.Count -gt 0) { $$procs | Stop-Process -Force -ErrorAction SilentlyContinue; $$procs | Wait-Process -Timeout 2 -ErrorAction SilentlyContinue } }\"`\n"
            ~ "  Pop $0\n"
            ~ "  Pop $1\n";

        if (hasComponents)
        {
            sb.formattedWrite("Section \"${PRODUCT_NAME} (required)\"\n");
            sb.put("  SectionIn RO\n");
        }
        else
        {
            sb.formattedWrite("Section \"Install\"\n");
        }
        sb.put("  Call IbexLogInit\n");
        sb.put("  !insertmacro IBEX_LOG \"INF\" \"Start install ${PRODUCT_NAME} ${PRODUCT_VERSION} instdir=$INSTDIR\"\n");
        sb.put(stopProcsBlock);
        sb.put("  !insertmacro IBEX_LOG \"INF\" \"stop-procs exit=$0\"\n");
        sb.put("  ${If} $0 != 0\n");
        sb.put("    !insertmacro IBEX_LOG \"ERR\" \"stop-procs failed (exit=$0): $1\"\n");
        sb.put("  ${ElseIf} $1 != \"\"\n");
        sb.put("    !insertmacro IBEX_LOG \"INF\" \"stop-procs output: $1\"\n");
        sb.put("  ${EndIf}\n");
        sb.formattedWrite("  SetOverwrite on\n");
        sb.formattedWrite("  SetOutPath \"$INSTDIR\"\n");
        const mainExeWin = project.exe.length ? escapeNsisLiteral(project.exe.replace("/", `\`)) : "";
        if (mainExeWin.length)
        {
            sb.formattedWrite("  ; Safe rename-aside so silent upgrades never leave a locked executable behind\n");
            sb.formattedWrite("  Delete \"$INSTDIR\\%s.old\"\n", mainExeWin);
            sb.formattedWrite("  IfFileExists \"$INSTDIR\\%s\" 0 +4\n", mainExeWin);
            sb.formattedWrite("    Delete \"$INSTDIR\\%s\"\n", mainExeWin);
            sb.formattedWrite("    IfFileExists \"$INSTDIR\\%s\" 0 +2\n", mainExeWin);
            sb.formattedWrite("      Rename \"$INSTDIR\\%s\" \"$INSTDIR\\%s.old\"\n", mainExeWin, mainExeWin);
        }
        sb.formattedWrite("  ClearErrors\n");
        if (project.files.canFind("*"))
        {
            sb.formattedWrite("  File /r /x dist /x .git /x installer.kdl /x ci-runner.sdl \"..\\*.*\"\n");
        }
        else
        {
            string curOutPath = "$INSTDIR";
            foreach (f; project.files)
            {
                auto relWin = f.replace("/", `\`);
                auto absCheck = buildPath(project.rootDir, f);
                if (exists(absCheck) && isDir(absCheck))
                {
                    auto targetOut = `$INSTDIR\` ~ relWin;
                    if (targetOut != curOutPath)
                    {
                        sb.formattedWrite("  SetOutPath \"%s\"\n", escapeNsisQuotesOnly(targetOut));
                        curOutPath = targetOut;
                    }
                    sb.formattedWrite("  File /r \"..\\%s\\*.*\"\n", escapeNsisLiteral(relWin));
                }
                else
                {
                    auto subDir = dirName(relWin);
                    auto targetOut = (subDir.length && subDir != ".")
                        ? (`$INSTDIR\` ~ subDir)
                        : "$INSTDIR";
                    if (targetOut != curOutPath)
                    {
                        sb.formattedWrite("  SetOutPath \"%s\"\n", escapeNsisQuotesOnly(targetOut));
                        curOutPath = targetOut;
                    }
                    sb.formattedWrite("  File \"..\\%s\"\n", escapeNsisLiteral(relWin));
                }
            }
            if (curOutPath != "$INSTDIR")
                sb.formattedWrite("  SetOutPath \"$INSTDIR\"\n");
        }
        sb.formattedWrite("  ${If} ${Errors}\n");
        sb.put("    !insertmacro IBEX_LOG \"ERR\" \"File write failed; retrying after 1s\"\n");
        sb.formattedWrite("    Sleep 1000\n");
        sb.formattedWrite("    ClearErrors\n");
        if (mainExeWin.length)
            sb.formattedWrite("    File \"..\\%s\"\n", mainExeWin);
        else
            sb.formattedWrite("    Nop\n");
        sb.formattedWrite("  ${EndIf}\n");
        sb.formattedWrite("  ${If} ${Errors}\n");
        sb.put("    !insertmacro IBEX_LOG \"FATAL\" \"Failed to write installed files (file locked); exit=5\"\n");
        sb.formattedWrite("    SetErrorLevel 5\n");
        sb.formattedWrite("    Abort \"Failed to write installed files (file locked)\"\n");
        sb.formattedWrite("  ${EndIf}\n");
        if (mainExeWin.length)
            sb.formattedWrite("  Delete /REBOOTOK \"$INSTDIR\\%s.old\"\n", mainExeWin);
        sb.put("  !insertmacro IBEX_LOG \"INF\" \"Files extracted successfully\"\n");

        if (hasUpdates && !filesIncludeName(project.files, "update-config.kdl"))
        {
            sb.formattedWrite("  ; Declarative runtime update config\n");
            sb.formattedWrite("  File \"update-config.kdl\"\n");
        }

        if (shims.length > 0)
        {
            sb.formattedWrite("  ; FreeCLI CLI Shims (SH-n): immutable dispatcher + registrar\n");
            sb.formattedWrite("  File \"osh-shim.exe\"\n");
            sb.formattedWrite("  File \"register-osh-shim.ps1\"\n");
            foreach (s; shims)
            {
                auto targetWin = s.target.replace("/", `\`);
                auto runtimeScope = allowMachine ? "$IbexScopeArg" : scopeArg;
                sb.formattedWrite(
                    "  nsExec::Exec /TIMEOUT=30000 `\"$R9\" -NoProfile -InputFormat None -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File \"$INSTDIR\\register-osh-shim.ps1\" -Action Register -Command \"%s\" -TargetExe \"$INSTDIR\\%s\" -StubExe \"$INSTDIR\\osh-shim.exe\" -Owner \"ibex\" -Package \"%s\" -PackageVersion \"${PRODUCT_VERSION}\" -Scope %s`\n",
                    escapeNsisLiteral(s.command), escapeNsisLiteral(targetWin), escapeNsisLiteral(project.id), runtimeScope
                );
                sb.formattedWrite("  Pop $0\n");
            }
        }
        else if (legacyPath)
        {
            auto hiveExpr = isAdmin ? "[Microsoft.Win32.Registry]::LocalMachine" : "[Microsoft.Win32.Registry]::CurrentUser";
            auto regSubKey = isAdmin ? `SYSTEM\CurrentControlSet\Control\Session Manager\Environment` : "Environment";
            // Explicit SH-15 legacy escape hatch (path-mode "legacy-path") without third-party EnVar plugin.
            sb.formattedWrite("  ; Legacy PATH append (path-mode=legacy-path)\n");
            sb.formattedWrite("  System::Call 'Kernel32::SetEnvironmentVariable(t \"IBEX_INSTDIR\", t \"$INSTDIR\")'\n");
            if (allowMachine)
            {
                sb.formattedWrite("  ${If} $IbexIsAllUsers == \"1\"\n");
                sb.formattedWrite(
                    "    nsExec::Exec /TIMEOUT=25000 `\"$R9\" -NoProfile -InputFormat None -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -Command \"$$d=$$env:IBEX_INSTDIR; if ($$d) { $$norm=[IO.Path]::GetFullPath($$d).TrimEnd([char]92); $$k=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment',$$true); if ($$k) { try { $$t=$$k.GetValueKind('Path') } catch { $$t=[Microsoft.Win32.RegistryValueKind]::ExpandString }; $$v=[string]$$k.GetValue('Path','',[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames); $$parts=@($$v -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($$_) }); $$has=$$false; foreach ($$p in $$parts) { if (([Environment]::ExpandEnvironmentVariables($$p).Trim().TrimEnd([char]92)) -ieq $$norm) { $$has=$$true; break } }; if (-not $$has) { $$k.SetValue('Path',((@($$parts+$$d)) -join ';'),$$t) }; $$k.Close() } }\"`\n"
                );
                sb.formattedWrite("  ${Else}\n");
                sb.formattedWrite(
                    "    nsExec::Exec /TIMEOUT=25000 `\"$R9\" -NoProfile -InputFormat None -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -Command \"$$d=$$env:IBEX_INSTDIR; if ($$d) { $$norm=[IO.Path]::GetFullPath($$d).TrimEnd([char]92); $$k=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment',$$true); if ($$k) { try { $$t=$$k.GetValueKind('Path') } catch { $$t=[Microsoft.Win32.RegistryValueKind]::ExpandString }; $$v=[string]$$k.GetValue('Path','',[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames); $$parts=@($$v -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($$_) }); $$has=$$false; foreach ($$p in $$parts) { if (([Environment]::ExpandEnvironmentVariables($$p).Trim().TrimEnd([char]92)) -ieq $$norm) { $$has=$$true; break } }; if (-not $$has) { $$k.SetValue('Path',((@($$parts+$$d)) -join ';'),$$t) }; $$k.Close() } }\"`\n"
                );
                sb.formattedWrite("  ${EndIf}\n");
            }
            else
            {
                sb.formattedWrite(
                    "  nsExec::Exec /TIMEOUT=25000 `\"$R9\" -NoProfile -InputFormat None -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -Command \"$$d=$$env:IBEX_INSTDIR; if ($$d) { $$norm=[IO.Path]::GetFullPath($$d).TrimEnd([char]92); $$k=%s.OpenSubKey('%s',$$true); if ($$k) { try { $$t=$$k.GetValueKind('Path') } catch { $$t=[Microsoft.Win32.RegistryValueKind]::ExpandString }; $$v=[string]$$k.GetValue('Path','',[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames); $$parts=@($$v -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($$_) }); $$has=$$false; foreach ($$p in $$parts) { if (([Environment]::ExpandEnvironmentVariables($$p).Trim().TrimEnd([char]92)) -ieq $$norm) { $$has=$$true; break } }; if (-not $$has) { $$newVal=(@($$parts+$$d) -join ';'); $$k.SetValue('Path',$$newVal,$$t) }; $$k.Close() } }\"`\n",
                    hiveExpr, regSubKey
                );
            }
            sb.formattedWrite("  Pop $0\n");
            sb.formattedWrite("  SendMessage 0xffff 0x001A 0 \"STR:Environment\" /TIMEOUT=5000\n");
        }

        if (wantShortcut)
        {
            auto exeWin = escapeNsisLiteral(project.exe.replace("/", `\`));
            auto smNameEsc = escapeNsisQuotesOnly(smName);
            auto smFolderEsc = escapeNsisQuotesOnly(smFolder);
            auto smLnkRel = smFolder.length ? (smFolderEsc ~ `\` ~ smNameEsc) : smNameEsc;
            sb.formattedWrite("\n  ; Start menu shortcut\n");
            if (!allowMachine)
                sb.formattedWrite("  SetShellVarContext %s\n", isAdmin ? "all" : "current");
            foreach (leg; legacySmNames)
            {
                auto legEsc = escapeNsisQuotesOnly(leg);
                sb.formattedWrite("  Delete \"$SMPROGRAMS\\%s.lnk\"\n", legEsc);
                auto legParent = parentBackslash(leg);
                if (legParent.length && legParent.toLower != smFolder.toLower)
                    sb.formattedWrite("  RMDir \"$SMPROGRAMS\\%s\"\n", escapeNsisQuotesOnly(legParent));
            }
            if (smFolder.length)
                sb.formattedWrite("  CreateDirectory \"$SMPROGRAMS\\%s\"\n", smFolderEsc);
            sb.formattedWrite("  Delete \"$SMPROGRAMS\\%s.lnk\"\n", smLnkRel);
            if (smComment.length)
                sb.formattedWrite(
                    "  CreateShortcut \"$SMPROGRAMS\\%s.lnk\" \"$INSTDIR\\%s\" \"\" \"$INSTDIR\\%s\" 0 SW_SHOWNORMAL \"\" \"%s\"\n",
                    smLnkRel, exeWin, exeWin, escapeNsisLiteral(smComment));
            else
                sb.formattedWrite("  CreateShortcut \"$SMPROGRAMS\\%s.lnk\" \"$INSTDIR\\%s\" \"\" \"$INSTDIR\\%s\" 0\n",
                    smLnkRel, exeWin, exeWin);
            foreach (aliasItem; smAliases)
            {
                auto aliasNameEsc = escapeNsisQuotesOnly(aliasItem.name);
                auto aliasExeEsc = escapeNsisLiteral(aliasItem.exe);
                auto aliasLnkRel = smFolder.length ? (smFolderEsc ~ `\` ~ aliasNameEsc) : aliasNameEsc;
                sb.formattedWrite("  Delete \"$SMPROGRAMS\\%s.lnk\"\n", aliasLnkRel);
                if (smComment.length)
                    sb.formattedWrite(
                        "  CreateShortcut \"$SMPROGRAMS\\%s.lnk\" \"$INSTDIR\\%s\" \"\" \"$INSTDIR\\%s\" 0 SW_SHOWNORMAL \"\" \"%s\"\n",
                        aliasLnkRel, aliasExeEsc, aliasExeEsc, escapeNsisLiteral(smComment));
                else
                    sb.formattedWrite("  CreateShortcut \"$SMPROGRAMS\\%s.lnk\" \"$INSTDIR\\%s\" \"\" \"$INSTDIR\\%s\" 0\n",
                        aliasLnkRel, aliasExeEsc, aliasExeEsc);
                sb.formattedWrite("  System::Call 'shell32::SHChangeNotify(i 0x00002000, i 0x0005, w \"$SMPROGRAMS\\%s.lnk\", i 0)'\n", aliasLnkRel);
            }
            if (smKeywords.length)
            {
                sb.formattedWrite("  File \"set-start-keywords.ps1\"\n");
                sb.formattedWrite(
                    "  nsExec::Exec /TIMEOUT=20000 `\"$R9\" -NoProfile -InputFormat None -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File \"$INSTDIR\\set-start-keywords.ps1\" -Shortcut \"$SMPROGRAMS\\%s.lnk\" -Keywords \"%s\"`\n",
                    smLnkRel, escapeNsisLiteral(smKeywords));
                sb.formattedWrite("  Pop $0\n");
                foreach (aliasItem; smAliases)
                {
                    auto aliasNameEsc = escapeNsisQuotesOnly(aliasItem.name);
                    auto aliasLnkRel = smFolder.length ? (smFolderEsc ~ `\` ~ aliasNameEsc) : aliasNameEsc;
                    sb.formattedWrite(
                        "  nsExec::Exec /TIMEOUT=20000 `\"$R9\" -NoProfile -InputFormat None -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File \"$INSTDIR\\set-start-keywords.ps1\" -Shortcut \"$SMPROGRAMS\\%s.lnk\" -Keywords \"%s\"`\n",
                        aliasLnkRel, escapeNsisLiteral(smKeywords));
                    sb.formattedWrite("  Pop $0\n");
                }
            }
            sb.formattedWrite("  System::Call 'shell32::SHChangeNotify(i 0x00002000, i 0x0005, w \"$INSTDIR\\%s\", i 0)'\n", exeWin);
            sb.formattedWrite("  System::Call 'shell32::SHChangeNotify(i 0x00002000, i 0x0005, w \"$SMPROGRAMS\\%s.lnk\", i 0)'\n", smLnkRel);
            if (smFolder.length)
                sb.formattedWrite("  System::Call 'shell32::SHChangeNotify(i 0x00001000, i 0x0005, w \"$SMPROGRAMS\\%s\", i 0)'\n", smFolderEsc);
            sb.formattedWrite("  System::Call 'shell32::SHChangeNotify(i 0x00001000, i 0x0005, w \"$SMPROGRAMS\", i 0)'\n");
            sb.formattedWrite("  System::Call 'shell32::SHChangeNotify(i 0x08000000, i 0x0000, i 0, i 0)'\n");
            sb.put("  nsExec::Exec /TIMEOUT=25000 `\"$R9\" -NoProfile -InputFormat None -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -Command \"$$d=@('Microsoft.Windows.StartMenuExperienceHost_*','MicrosoftWindows.Client.CBS_*','Microsoft.Windows.Search_*')|%{Join-Path $$env:LOCALAPPDATA ('Packages\\'+$$_+'\\TempState')}|Resolve-Path -EA 0;if($$d){for($$i=0;$$i -lt 2;$$i++){Stop-Process -Name StartMenuExperienceHost,SearchHost -Force -EA 0;sleep -m 250;$$l=0;foreach($$p in $$d){gci -LiteralPath $$p.ProviderPath -File -EA 0|?{$$_.Name -like 'TileCache_*' -or $$_.Name -like '*UnifiedTileModelCache.dat'}|%{rm -LiteralPath $$_.FullName -Force -EA 0;if(Test-Path -LiteralPath $$_.FullName){$$l++}}};if(!$$l){break}}}\"`\n");
            sb.put("  Pop $0\n");
            sb.put("  nsExec::Exec /TIMEOUT=3000 `\"$SYSDIR\\ie4uinit.exe\" -show`\n");
            sb.put("  Pop $0\n");
        }
        if (appPathAliases.length && project.exe.length)
        {
            auto exeWin = escapeNsisLiteral(project.exe.replace("/", `\`));
            sb.formattedWrite("\n  ; App Paths aliases for Start menu search & Run\n");
            if (allowMachine)
            {
                sb.formattedWrite("  ${If} $IbexIsAllUsers == \"1\"\n");
                foreach (aliasName; appPathAliases)
                {
                    auto aEsc = escapeNsisLiteral(aliasName);
                    sb.formattedWrite("    WriteRegStr HKLM \"Software\\Microsoft\\Windows\\CurrentVersion\\App Paths\\%s\" \"\" \"$INSTDIR\\%s\"\n", aEsc, exeWin);
                    sb.formattedWrite("    WriteRegStr HKLM \"Software\\Microsoft\\Windows\\CurrentVersion\\App Paths\\%s\" \"Path\" \"$INSTDIR\"\n", aEsc);
                }
                sb.formattedWrite("  ${Else}\n");
                foreach (aliasName; appPathAliases)
                {
                    auto aEsc = escapeNsisLiteral(aliasName);
                    sb.formattedWrite("    WriteRegStr HKCU \"Software\\Microsoft\\Windows\\CurrentVersion\\App Paths\\%s\" \"\" \"$INSTDIR\\%s\"\n", aEsc, exeWin);
                    sb.formattedWrite("    WriteRegStr HKCU \"Software\\Microsoft\\Windows\\CurrentVersion\\App Paths\\%s\" \"Path\" \"$INSTDIR\"\n", aEsc);
                }
                sb.formattedWrite("  ${EndIf}\n");
            }
            else
            {
                foreach (aliasName; appPathAliases)
                {
                    auto aEsc = escapeNsisLiteral(aliasName);
                    sb.formattedWrite("  WriteRegStr %s \"Software\\Microsoft\\Windows\\CurrentVersion\\App Paths\\%s\" \"\" \"$INSTDIR\\%s\"\n", regRoot, aEsc, exeWin);
                    sb.formattedWrite("  WriteRegStr %s \"Software\\Microsoft\\Windows\\CurrentVersion\\App Paths\\%s\" \"Path\" \"$INSTDIR\"\n", regRoot, aEsc);
                }
            }
        }

        sb.formattedWrite("\n  ; Installed apps entry (Settings > Apps > Installed apps, and Programs and Features)\n");
        void writeUninstallMeta(string hive, string indent)
        {
            sb.formattedWrite("%sWriteRegStr %s \"${UNINSTALL_KEY}\" \"DisplayName\" \"${PRODUCT_NAME}\"\n", indent, hive);
            sb.formattedWrite("%sWriteRegStr %s \"${UNINSTALL_KEY}\" \"DisplayVersion\" \"${PRODUCT_VERSION}\"\n", indent, hive);
            sb.formattedWrite("%sWriteRegStr %s \"${UNINSTALL_KEY}\" \"Publisher\" \"${PRODUCT_PUBLISHER}\"\n", indent, hive);
            if (project.description.length)
                sb.formattedWrite("%sWriteRegStr %s \"${UNINSTALL_KEY}\" \"Comments\" \"%s\"\n", indent, hive, escapeNsisLiteral(project.description));
            if (project.exe.length)
                sb.formattedWrite("%sWriteRegStr %s \"${UNINSTALL_KEY}\" \"DisplayIcon\" \"$INSTDIR\\%s\"\n", indent, hive,
                    escapeNsisLiteral(project.exe.replace("/", `\`)));
            sb.formattedWrite("%sWriteRegStr %s \"${UNINSTALL_KEY}\" \"InstallLocation\" \"$INSTDIR\"\n", indent, hive);
            sb.formattedWrite("%sWriteRegStr %s \"${UNINSTALL_KEY}\" \"UninstallString\" '\"$INSTDIR\\uninstall.exe\"'\n", indent, hive);
            sb.formattedWrite("%sWriteRegStr %s \"${UNINSTALL_KEY}\" \"QuietUninstallString\" '\"$INSTDIR\\uninstall.exe\" /S'\n", indent, hive);
            sb.formattedWrite("%sWriteRegDWORD %s \"${UNINSTALL_KEY}\" \"NoModify\" 1\n", indent, hive);
            sb.formattedWrite("%sWriteRegDWORD %s \"${UNINSTALL_KEY}\" \"NoRepair\" 1\n", indent, hive);
        }
        if (allowMachine)
        {
            sb.formattedWrite("  ${If} $IbexIsAllUsers == \"1\"\n");
            writeUninstallMeta("HKLM", "    ");
            sb.formattedWrite("  ${Else}\n");
            writeUninstallMeta("HKCU", "    ");
            sb.formattedWrite("  ${EndIf}\n");
        }
        else
        {
            writeUninstallMeta(regRoot, "  ");
        }
        sb.formattedWrite("  WriteUninstaller \"$INSTDIR\\uninstall.exe\"\n");
        auto legacyOldPath = extra(project, "legacyInstallPath", "");
        if (legacyOldPath.length > 0)
        {
            auto legacyName = escapeNsisLiteral(extra(project, "legacyInstallName", project.name ~ " (previous)"));
            sb.put("\n  ; Coupled-companion legacy install cleanup (skipped under /S silent installs)\n");
            sb.put("  ${IfNot} ${Silent}\n");
            sb.put("    ${If} ${FileExists} \"$INSTDIR\\ibex-cleanup.exe\"\n");
            sb.formattedWrite("      ${If} ${FileExists} \"%s\\*.*\"\n", escapeNsisQuotesOnly(legacyOldPath));
            sb.formattedWrite("        Exec `\"$INSTDIR\\ibex-cleanup.exe\" --parent-hwnd=$HWNDPARENT --old-name=\"%s\" --old-path=\"%s\" --new-version=\"${PRODUCT_VERSION}\"`\n",
                legacyName, escapeNsisQuotesOnly(legacyOldPath));
            sb.put("      ${EndIf}\n");
            sb.put("    ${EndIf}\n");
            sb.put("  ${EndIf}\n");
        }
        if (project.postInstall.length > 0)
        {
            sb.put("\n  ; Declarative post-install hooks\n");
            foreach (h; project.postInstall)
            {
                auto exeWin = escapeNsisLiteral(h.exe.replace("/", `\`));
                auto argsExp = expandHookArgsNsis(h.args);
                auto cmdLine = argsExp.length
                    ? (`"$INSTDIR\` ~ exeWin ~ `" ` ~ argsExp)
                    : (`"$INSTDIR\` ~ exeWin ~ `"`);
                if (h.skipIfSilent)
                    sb.put("  ${IfNot} ${Silent}\n");
                if (h.noWait)
                {
                    sb.formattedWrite("    Exec `%s`\n", cmdLine);
                    sb.formattedWrite("    !insertmacro IBEX_LOG \"INF\" \"post-install launch %s\"\n", exeWin);
                }
                else
                {
                    sb.formattedWrite("    nsExec::ExecToStack /TIMEOUT=30000 `%s`\n", cmdLine);
                    sb.put("    Pop $0\n");
                    sb.put("    Pop $1\n");
                    sb.put("    ${If} $0 != 0\n");
                    sb.formattedWrite("      !insertmacro IBEX_LOG \"ERR\" \"post-install %s exit=$0: $1\"\n", exeWin);
                    sb.put("    ${Else}\n");
                    sb.formattedWrite("      !insertmacro IBEX_LOG \"INF\" \"post-install %s exit=0\"\n", exeWin);
                    sb.put("    ${EndIf}\n");
                }
                if (h.skipIfSilent)
                    sb.put("  ${EndIf}\n");
            }
        }
        sb.put("  !insertmacro IBEX_LOG \"INF\" \"Install complete (exit=0)\"\n");
        sb.formattedWrite("SectionEnd\n\n");

        if (hasComponents)
        {
            foreach (c; project.components)
            {
                auto secId = "Sec_" ~ sanitizeNsisIdent(c.id);
                auto title = escapeNsisLiteral(c.title.length ? c.title : c.id);
                if (c.defaultSelected)
                    sb.formattedWrite("Section \"%s\" %s\n", title, secId);
                else
                    sb.formattedWrite("Section /o \"%s\" %s\n", title, secId);

                string curOutPath = "$INSTDIR";
                foreach (f; c.files)
                {
                    auto absCheck = buildPath(project.rootDir, f);
                    if (!exists(absCheck) && c.filesOptional)
                    {
                        sb.formattedWrite("  ; optional file not staged: %s\n", f);
                        continue;
                    }
                    auto relWin = f.replace("/", `\`);
                    if (exists(absCheck) && isDir(absCheck))
                    {
                        auto targetOut = `$INSTDIR\` ~ relWin;
                        if (targetOut != curOutPath)
                        {
                            sb.formattedWrite("  SetOutPath \"%s\"\n", escapeNsisQuotesOnly(targetOut));
                            curOutPath = targetOut;
                        }
                        sb.formattedWrite("  File /r \"..\\%s\\*.*\"\n", escapeNsisLiteral(relWin));
                    }
                    else
                    {
                        auto subDir = dirName(relWin);
                        auto targetOut = (subDir.length && subDir != ".")
                            ? (`$INSTDIR\` ~ subDir)
                            : "$INSTDIR";
                        if (targetOut != curOutPath)
                        {
                            sb.formattedWrite("  SetOutPath \"%s\"\n", escapeNsisQuotesOnly(targetOut));
                            curOutPath = targetOut;
                        }
                        sb.formattedWrite("  File \"..\\%s\"\n", escapeNsisLiteral(relWin));
                    }
                }
                if (curOutPath != "$INSTDIR")
                    sb.put("  SetOutPath \"$INSTDIR\"\n");

                foreach (h; c.postInstall)
                {
                    auto exeWin = escapeNsisLiteral(h.exe.replace("/", `\`));
                    auto argsExp = expandHookArgsNsis(h.args);
                    auto cmdLine = argsExp.length
                        ? (`"$INSTDIR\` ~ exeWin ~ `" ` ~ argsExp)
                        : (`"$INSTDIR\` ~ exeWin ~ `"`);
                    sb.formattedWrite("  !insertmacro IBEX_LOG \"INF\" \"component %s post-install: %s\"\n",
                        escapeNsisLiteral(c.id), exeWin);
                    sb.formattedWrite("  nsExec::ExecToStack /TIMEOUT=120000 `%s`\n", cmdLine);
                    sb.put("  Pop $0\n");
                    sb.put("  Pop $1\n");
                    sb.put("  ${If} $0 != 0\n");
                    sb.formattedWrite("    !insertmacro IBEX_LOG \"WARN\" \"component %s hook exit=$0 (non-fatal): $1\"\n",
                        escapeNsisLiteral(c.id));
                    sb.put("  ${Else}\n");
                    sb.formattedWrite("    !insertmacro IBEX_LOG \"INF\" \"component %s hook exit=0: $1\"\n",
                        escapeNsisLiteral(c.id));
                    sb.put("  ${EndIf}\n");
                }
                sb.formattedWrite("SectionEnd\n\n");
            }

            sb.put("Function IbexApplyComponentFlags\n");
            foreach (c; project.components)
            {
                if (c.defaultSelected)
                    continue;
                auto secId = "Sec_" ~ sanitizeNsisIdent(c.id);
                auto flag = c.silentFlag.length ? c.silentFlag : defaultComponentSilentFlag(c.id);
                sb.put("  ClearErrors\n");
                sb.formattedWrite("  ${GetOptions} $IbexCmdParams \"%s\" $R0\n", escapeNsisLiteral(flag));
                sb.put("  ${IfNot} ${Errors}\n");
                sb.formattedWrite("    SectionGetFlags ${%s} $R1\n", secId);
                sb.put("    IntOp $R1 $R1 | ${SF_SELECTED}\n");
                sb.formattedWrite("    SectionSetFlags ${%s} $R1\n", secId);
                sb.put("  ${EndIf}\n");
            }
            sb.put("FunctionEnd\n\n");
            if (!allowMachine)
            {
                sb.put("Function .onInit\n");
                sb.put("  ${GetParameters} $IbexCmdParams\n");
                sb.put("  Call IbexApplyComponentFlags\n");
                sb.put("FunctionEnd\n\n");
            }
        }

        sb.formattedWrite("Section \"Uninstall\"\n");
        sb.put("  Call un.IbexLogInit\n");
        sb.put("  !insertmacro IBEX_UNLOG \"INF\" \"Start uninstall ${PRODUCT_NAME} ${PRODUCT_VERSION} instdir=$INSTDIR\"\n");
        sb.put(stopProcsBlock);
        sb.put("  !insertmacro IBEX_UNLOG \"INF\" \"stop-procs exit=$0\"\n");
        if (project.preUninstall.length > 0)
        {
            sb.put("\n  ; Declarative pre-uninstall hooks\n");
            foreach (h; project.preUninstall)
            {
                auto exeWin = escapeNsisLiteral(h.exe.replace("/", `\`));
                auto argsExp = expandHookArgsNsis(h.args);
                auto cmdLine = argsExp.length
                    ? (`"$INSTDIR\` ~ exeWin ~ `" ` ~ argsExp)
                    : (`"$INSTDIR\` ~ exeWin ~ `"`);
                sb.formattedWrite("  ${If} ${FileExists} \"$INSTDIR\\%s\"\n", exeWin);
                sb.formattedWrite("    nsExec::ExecToStack /TIMEOUT=30000 `%s`\n", cmdLine);
                sb.put("    Pop $0\n");
                sb.put("    Pop $1\n");
                sb.put("    ${If} $0 != 0\n");
                sb.formattedWrite("      !insertmacro IBEX_UNLOG \"ERR\" \"pre-uninstall %s exit=$0: $1\"\n", exeWin);
                sb.put("    ${Else}\n");
                sb.formattedWrite("      !insertmacro IBEX_UNLOG \"INF\" \"pre-uninstall %s exit=0\"\n", exeWin);
                sb.put("    ${EndIf}\n");
                sb.put("  ${EndIf}\n");
            }
        }
        foreach (s; shims)
        {
            auto runtimeScope = allowMachine ? "$IbexScopeArg" : scopeArg;
            sb.formattedWrite(
                "  nsExec::Exec /TIMEOUT=30000 `\"$R9\" -NoProfile -InputFormat None -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File \"$INSTDIR\\register-osh-shim.ps1\" -Action Unregister -Command \"%s\" -Owner \"ibex\" -Package \"%s\" -Scope %s`\n",
                escapeNsisLiteral(s.command), escapeNsisLiteral(project.id), runtimeScope
            );
            sb.formattedWrite("  Pop $0\n");
        }
        if (shims.length == 0 && legacyPath)
        {
            auto hiveExpr = isAdmin ? "[Microsoft.Win32.Registry]::LocalMachine" : "[Microsoft.Win32.Registry]::CurrentUser";
            auto regSubKey = isAdmin ? `SYSTEM\CurrentControlSet\Control\Session Manager\Environment` : "Environment";
            sb.formattedWrite("  System::Call 'Kernel32::SetEnvironmentVariable(t \"IBEX_INSTDIR\", t \"$INSTDIR\")'\n");
            if (allowMachine)
            {
                sb.formattedWrite("  ${If} $IbexIsAllUsers == \"1\"\n");
                sb.formattedWrite(
                    "    nsExec::Exec /TIMEOUT=25000 `\"$R9\" -NoProfile -InputFormat None -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -Command \"$$d=$$env:IBEX_INSTDIR; if ($$d) { $$norm=[IO.Path]::GetFullPath($$d).TrimEnd([char]92); $$k=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment',$$true); if ($$k) { try { $$t=$$k.GetValueKind('Path') } catch { $$t=[Microsoft.Win32.RegistryValueKind]::ExpandString }; $$v=[string]$$k.GetValue('Path','',[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames); $$parts=@($$v -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($$_) -and (([Environment]::ExpandEnvironmentVariables($$_).Trim().TrimEnd([char]92)) -ine $$norm) }); $$k.SetValue('Path',($$parts -join ';'),$$t); $$k.Close() } }\"`\n"
                );
                sb.formattedWrite("  ${Else}\n");
                sb.formattedWrite(
                    "    nsExec::Exec /TIMEOUT=25000 `\"$R9\" -NoProfile -InputFormat None -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -Command \"$$d=$$env:IBEX_INSTDIR; if ($$d) { $$norm=[IO.Path]::GetFullPath($$d).TrimEnd([char]92); $$k=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment',$$true); if ($$k) { try { $$t=$$k.GetValueKind('Path') } catch { $$t=[Microsoft.Win32.RegistryValueKind]::ExpandString }; $$v=[string]$$k.GetValue('Path','',[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames); $$parts=@($$v -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($$_) -and (([Environment]::ExpandEnvironmentVariables($$_).Trim().TrimEnd([char]92)) -ine $$norm) }); $$k.SetValue('Path',($$parts -join ';'),$$t); $$k.Close() } }\"`\n"
                );
                sb.formattedWrite("  ${EndIf}\n");
            }
            else
            {
                sb.formattedWrite(
                    "  nsExec::Exec /TIMEOUT=25000 `\"$R9\" -NoProfile -InputFormat None -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -Command \"$$d=$$env:IBEX_INSTDIR; if ($$d) { $$norm=[IO.Path]::GetFullPath($$d).TrimEnd([char]92); $$k=%s.OpenSubKey('%s',$$true); if ($$k) { try { $$t=$$k.GetValueKind('Path') } catch { $$t=[Microsoft.Win32.RegistryValueKind]::ExpandString }; $$v=[string]$$k.GetValue('Path','',[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames); $$parts=@($$v -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($$_) -and (([Environment]::ExpandEnvironmentVariables($$_).Trim().TrimEnd([char]92)) -ine $$norm) }); $$k.SetValue('Path',($$parts -join ';'),$$t); $$k.Close() } }\"`\n",
                    hiveExpr, regSubKey
                );
            }
            sb.formattedWrite("  Pop $0\n");
            sb.formattedWrite("  SendMessage 0xffff 0x001A 0 \"STR:Environment\" /TIMEOUT=5000\n");
        }
        if (wantShortcut)
        {
            auto smNameEsc = escapeNsisQuotesOnly(smName);
            auto smFolderEsc = escapeNsisQuotesOnly(smFolder);
            auto smLnkRel = smFolder.length ? (smFolderEsc ~ `\` ~ smNameEsc) : smNameEsc;
            if (!allowMachine)
                sb.formattedWrite("  SetShellVarContext %s\n", isAdmin ? "all" : "current");
            sb.formattedWrite("  Delete \"$SMPROGRAMS\\%s.lnk\"\n", smLnkRel);
            foreach (aliasItem; smAliases)
            {
                auto aliasNameEsc = escapeNsisQuotesOnly(aliasItem.name);
                auto aliasLnkRel = smFolder.length ? (smFolderEsc ~ `\` ~ aliasNameEsc) : aliasNameEsc;
                sb.formattedWrite("  Delete \"$SMPROGRAMS\\%s.lnk\"\n", aliasLnkRel);
            }
            if (smKeywords.length)
                sb.formattedWrite("  Delete \"$INSTDIR\\set-start-keywords.ps1\"\n");
            if (smFolder.length)
                sb.formattedWrite("  RMDir \"$SMPROGRAMS\\%s\"\n", smFolderEsc);
            foreach (leg; legacySmNames)
            {
                auto legEsc = escapeNsisQuotesOnly(leg);
                sb.formattedWrite("  Delete \"$SMPROGRAMS\\%s.lnk\"\n", legEsc);
                auto legParent = parentBackslash(leg);
                if (legParent.length)
                    sb.formattedWrite("  RMDir \"$SMPROGRAMS\\%s\"\n", escapeNsisQuotesOnly(legParent));
            }
            sb.formattedWrite("  System::Call 'shell32::SHChangeNotify(i 0x00001000, i 0x0005, w \"$SMPROGRAMS\", i 0)'\n");
            sb.formattedWrite("  System::Call 'shell32::SHChangeNotify(i 0x08000000, i 0x0000, i 0, i 0)'\n");
        }
        if (appPathAliases.length && project.exe.length)
        {
            if (allowMachine)
            {
                sb.formattedWrite("  ${If} $IbexIsAllUsers == \"1\"\n");
                foreach (aliasName; appPathAliases)
                    sb.formattedWrite("    DeleteRegKey HKLM \"Software\\Microsoft\\Windows\\CurrentVersion\\App Paths\\%s\"\n", escapeNsisLiteral(aliasName));
                sb.formattedWrite("  ${Else}\n");
                foreach (aliasName; appPathAliases)
                    sb.formattedWrite("    DeleteRegKey HKCU \"Software\\Microsoft\\Windows\\CurrentVersion\\App Paths\\%s\"\n", escapeNsisLiteral(aliasName));
                sb.formattedWrite("  ${EndIf}\n");
            }
            else
            {
                foreach (aliasName; appPathAliases)
                    sb.formattedWrite("  DeleteRegKey %s \"Software\\Microsoft\\Windows\\CurrentVersion\\App Paths\\%s\"\n", regRoot, escapeNsisLiteral(aliasName));
            }
        }
        if (allowMachine)
        {
            sb.formattedWrite("  ${If} $IbexIsAllUsers == \"1\"\n");
            sb.formattedWrite("    DeleteRegKey HKLM \"${UNINSTALL_KEY}\"\n");
            sb.formattedWrite("  ${Else}\n");
            sb.formattedWrite("    DeleteRegKey HKCU \"${UNINSTALL_KEY}\"\n");
            sb.formattedWrite("  ${EndIf}\n");
        }
        else
        {
            sb.formattedWrite("  DeleteRegKey %s \"${UNINSTALL_KEY}\"\n", regRoot);
        }
        sb.formattedWrite("  RMDir /r \"$INSTDIR\"\n");
        sb.put("  !insertmacro IBEX_UNLOG \"INF\" \"Uninstall complete (exit=0)\"\n");
        sb.formattedWrite("SectionEnd\n");

        write(nsi, sb.data);
        return "Wrote " ~ nsi;
    }

    string build(const ref InstallerProject project, string outDir)
    {
        auto msg = emitSources(project, outDir);
        if (effectiveShims(project).length > 0 && !exists(buildPath(outDir, "osh-shim.exe")))
        {
            throw new Exception(msg ~ "\nosh-shim.exe not found; build with `dub build -c osh-shim` or set OSH_SHIM_STUB.");
        }
        auto tool = detectTool();
        if (!tool.length)
            throw new Exception(msg ~ "\nmakensis not found — run: ibex plugins install-tool nsis");
        auto nsi = buildPath(outDir, project.name ~ ".nsi");
        auto r = execute([tool, nsi], null, Config.suppressConsole);
        if (r.status != 0)
            throw new Exception(msg ~ "\nmakensis failed (exit " ~ toStr(r.status) ~ "):\n" ~ r.output);
        return msg ~ "\n" ~ r.output;
    }
}

private string deriveMachineInstallDir(string userInstallDir) pure @safe
{
    auto lower = userInstallDir.toLower;
    enum string p1 = `$localappdata\programs\`;
    enum string p2 = `$localappdata\`;
    if (lower.length >= p1.length && lower[0 .. p1.length] == p1)
        return `$PROGRAMFILES64\` ~ userInstallDir[p1.length .. $];
    if (lower.length >= p2.length && lower[0 .. p2.length] == p2)
        return `$PROGRAMFILES64\` ~ userInstallDir[p2.length .. $];
    return `$PROGRAMFILES64\${PRODUCT_NAME}`;
}

private string escapeNsisLiteral(string s) pure @safe
{
    return s.replace("$", "$$")
            .replace(`"`, `$\"`)
            .replace("\r", `$\r`)
            .replace("\n", `$\n`)
            .replace("\t", `$\t`);
}

private string escapeNsisQuotesOnly(string s) pure @safe
{
    return s.replace(`"`, `$\"`);
}

private string normalizeRelBackslash(string s) pure @safe
{
    auto r = s.strip.replace("/", `\`);
    while (r.length && r[0] == '\\')
        r = r[1 .. $];
    while (r.length && r[$ - 1] == '\\')
        r = r[0 .. $ - 1];
    return r;
}

private string parentBackslash(string rel) pure @safe
{
    auto idx = rel.lastIndexOf('\\');
    if (idx <= 0)
        return "";
    return rel[0 .. idx];
}

private string[] parseCsvList(string raw) pure @safe
{
    string[] res;
    if (!raw.length)
        return res;
    foreach (part; raw.split(","))
    {
        auto t = part.strip;
        if (t.length)
            res ~= t;
    }
    return res;
}

private struct StartMenuAlias
{
    string name;
    string exe;
}

private StartMenuAlias[] parseStartMenuAliases(string raw) pure @safe
{
    StartMenuAlias[] res;
    foreach (part; parseCsvList(raw))
    {
        auto eq = part.indexOf("=");
        if (eq <= 0 || eq + 1 >= part.length)
            continue;
        StartMenuAlias item;
        item.name = part[0 .. eq].strip;
        item.exe = part[eq + 1 .. $].strip.replace("/", `\`);
        if (item.name.length && item.exe.length)
            res ~= item;
    }
    return res;
}

private string startKeywordsScript()
{
    return q"PS
param(
  [Parameter(Mandatory = $true)][string]$Shortcut,
  [Parameter(Mandatory = $true)][string]$Keywords
)
$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class IbexLnkKeywords {
  [StructLayout(LayoutKind.Sequential, Pack=4)]
  public struct PROPERTYKEY { public Guid fmtid; public uint pid; }
  [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  public interface IPropertyStore {
    void GetCount(out uint cProps);
    void GetAt(uint iProp, out PROPERTYKEY pkey);
    void GetValue(ref PROPERTYKEY key, IntPtr pv);
    void SetValue(ref PROPERTYKEY key, IntPtr pv);
    void Commit();
  }
  [DllImport("shell32.dll", CharSet=CharSet.Unicode)]
  public static extern int SHGetPropertyStoreFromParsingName(string pszPath, IntPtr pbc, uint flags, ref Guid riid, out IPropertyStore ppv);
  [DllImport("propsys.dll", CharSet=CharSet.Unicode)]
  public static extern int PSGetPropertyKeyFromName(string pszName, out PROPERTYKEY pkey);
  [DllImport("propsys.dll", CharSet=CharSet.Unicode)]
  public static extern int InitPropVariantFromStringAsVector(string psz, IntPtr ppropvar);
  [DllImport("ole32.dll")]
  public static extern int PropVariantClear(IntPtr pvar);
  public static void SetKeywords(string path, string keywords) {
    Guid iid = typeof(IPropertyStore).GUID;
    IPropertyStore store;
    int hr = SHGetPropertyStoreFromParsingName(path, IntPtr.Zero, 2, ref iid, out store);
    if (hr != 0) throw new Exception("SHGetPropertyStore hr=" + hr);
    PROPERTYKEY key;
    hr = PSGetPropertyKeyFromName("System.Keywords", out key);
    if (hr != 0) throw new Exception("PSGetPropertyKeyFromName hr=" + hr);
    IntPtr pv = Marshal.AllocCoTaskMem(32);
    for (int i = 0; i < 32; i++) Marshal.WriteByte(pv, i, 0);
    hr = InitPropVariantFromStringAsVector(keywords, pv);
    if (hr != 0) throw new Exception("InitPropVariant hr=" + hr);
    store.SetValue(ref key, pv);
    store.Commit();
    PropVariantClear(pv);
    Marshal.FreeCoTaskMem(pv);
  }
}
"@
[IbexLnkKeywords]::SetKeywords($Shortcut, $Keywords)
PS";
}

private string[] parseLegacyShortcutList(string raw) pure @safe
{
    string[] res;
    foreach (item; parseCsvList(raw))
    {
        auto t = normalizeRelBackslash(item);
        if (t.length >= 4 && t[$ - 4 .. $].toLower == ".lnk")
            t = t[0 .. $ - 4];
        if (t.length)
            res ~= t;
    }
    return res;
}

private string expandHookArgsNsis(string args) pure @safe
{
    if (!args.length)
        return "";
    return args.replace("$", "$$")
               .replace("{instdir}", "$INSTDIR")
               .replace(`"`, `$\"`)
               .replace("\r", `$\r`)
               .replace("\n", `$\n`)
               .replace("\t", `$\t`);
}


/// Registry subkey name for the Installed apps entry: the project id, with characters that are
/// not allowed in a key name replaced. Falls back to the product name.
private string uninstallKey(const ref InstallerProject project)
{
    auto src = project.id.length ? project.id : project.name;
    string o;
    foreach (c; src)
        o ~= (c == '\\' || c == '/' || c == '"' || c == '$') ? '_' : c;
    return o.length ? o : "ibex-app";
}

private string toStr(int n)
{
    import std.conv : to;
    return to!string(n);
}

shared static this()
{
    registerBuiltin(new NsisPlugin());
}

unittest
{
    import std.file : readText, rmdirRecurse, tempDir;
    auto tmp = buildPath(tempDir(), "ibex-nsis-test");
    if (exists(tmp)) rmdirRecurse(tmp);
    mkdirRecurse(tmp);
    scope (exit) if (exists(tmp)) rmdirRecurse(tmp);

    InstallerProject p;
    p.rootDir = tmp;
    p.name = "SampleTool";
    p.id = "org.devcentr.sample";
    p.version_ = "1.2.3";
    p.publisher = "DevCentr";
    p.exe = "sample.exe";
    p.appKind = "gui";
    p.addToPath = true;
    p.files = ["sample.exe", "README.md"];

    auto plug = new NsisPlugin();
    auto outDir = buildPath(tmp, "dist");
    plug.emitSources(p, outDir);
    auto nsiText = readText(buildPath(outDir, "SampleTool.nsi"));
    assert(nsiText.canFind("Unicode true"));
    assert(nsiText.canFind("SetCompressor lzma"));
    assert(nsiText.canFind(`InstallDirRegKey HKCU "${UNINSTALL_KEY}" "InstallLocation"`));
    assert(!nsiText.canFind(`$PROGRAMFILES\\`));
    assert(!nsiText.canFind(`..\\`));
    assert(nsiText.canFind(`$LOCALAPPDATA\${PRODUCT_NAME}`));
    assert(nsiText.canFind("register-osh-shim.ps1"));
    assert(nsiText.canFind("nsExec::ExecToStack /TIMEOUT="));
    assert(nsiText.canFind("$$d=$$env:IBEX_INSTDIR"));
    assert(nsiText.canFind("Pop $0"));
    assert(!nsiText.canFind("ExecWait"));
    assert(nsiText.canFind("FileFunc.nsh"));
    assert(nsiText.canFind("/LOG="));
    assert(nsiText.canFind("AttachConsole"));
    assert(nsiText.canFind("GetStdHandle"));
    assert(nsiText.canFind("WriteFile"));
    assert(nsiText.canFind("FileOpen"));
    assert(nsiText.canFind("-NonInteractive -WindowStyle Hidden"));
    assert(nsiText.canFind(`Section "Uninstall"`));
    assert(!nsiText.canFind("EnVar::AddValue"));
    import std.algorithm : count;
    assert(nsiText.canFind(`CreateShortcut "$SMPROGRAMS\${PRODUCT_NAME}.lnk" "$INSTDIR\sample.exe"`));
    assert(nsiText.count(`Delete "$SMPROGRAMS\${PRODUCT_NAME}.lnk"`) == 2);
    assert(nsiText.canFind(`SHChangeNotify(i 0x00002000, i 0x0005, w "$INSTDIR\sample.exe", i 0)`));
    assert(nsiText.canFind(`SHChangeNotify(i 0x00002000, i 0x0005, w "$SMPROGRAMS\${PRODUCT_NAME}.lnk", i 0)`));
    assert(nsiText.canFind(`SHChangeNotify(i 0x00001000, i 0x0005, w "$SMPROGRAMS", i 0)`));
    assert(nsiText.canFind(`SHChangeNotify(i 0x08000000, i 0x0000, i 0, i 0)`));
    assert(nsiText.canFind("-InputFormat None"));
    assert(nsiText.canFind(`$WINDIR\Sysnative\WindowsPowerShell\v1.0\powershell.exe`));
    assert(nsiText.canFind("/TIMEOUT=25000"));
    assert(!nsiText.canFind("(try "));
    assert(nsiText.canFind("Microsoft.Windows.StartMenuExperienceHost_*"));
    assert(!nsiText.canFind("%%{"));
    assert(nsiText.canFind("TileCache_*"));
    assert(nsiText.canFind("ie4uinit.exe"));
    import std.string : lineSplitter;
    foreach (ln; nsiText.lineSplitter)
    {
        if (ln.canFind("nsExec::Exec"))
            assert(ln.length < 900);
    }
    assert(nsiText.canFind(`WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayName" "${PRODUCT_NAME}"`));
    assert(nsiText.canFind(`!define PRODUCT_ID "org.devcentr.sample"`));
    assert(nsiText.canFind(`Delete "$SMPROGRAMS\${PRODUCT_NAME}.lnk"`));
    assert(nsiText.canFind(`DeleteRegKey HKCU "${UNINSTALL_KEY}"`));

    // Deduplicated SetOutPath for consecutive root files: only 1 SetOutPath "$INSTDIR"
    assert(nsiText.count(`SetOutPath "$INSTDIR"`) == 1);
    assert(nsiText.canFind("File write failed; retrying after 1s"));
    assert(nsiText.canFind("SetErrorLevel 5"));
    assert(nsiText.canFind(`Rename "$INSTDIR\sample.exe" "$INSTDIR\sample.exe.old"`));
    assert(nsiText.canFind(`Delete /REBOOTOK "$INSTDIR\sample.exe.old"`));

    // legacy-path with machine scope uses backtick quoting, LocalMachine, and uninstall removal
    InstallerProject lp;
    lp.rootDir = tmp;
    lp.name = "LegacyTool";
    lp.id = "org.devcentr.legacy";
    lp.version_ = "0.1.0";
    lp.publisher = "DevCentr";
    lp.addToPath = true;
    lp.pathMode = "legacy-path";
    lp.shimScope = "machine";
    lp.files = ["*"];
    plug.emitSources(lp, outDir);
    auto lpText = readText(buildPath(outDir, "LegacyTool.nsi"));
    assert(lpText.canFind("[Microsoft.Win32.Registry]::LocalMachine"));
    assert(!lpText.canFind("''Environment''"));
    assert(lpText.canFind(`InstallDirRegKey HKLM "${UNINSTALL_KEY}" "InstallLocation"`));
    assert(lpText.canFind(`SendMessage 0xffff 0x001A 0 "STR:Environment" /TIMEOUT=5000`));
    // Both Install and Uninstall touch PATH in legacy-path mode
    assert(lpText.count(`SendMessage 0xffff 0x001A 0 "STR:Environment"`) == 2);

    // Declarative updates { ... } emits update-config.kdl and bundles it in NSIS
    InstallerProject up;
    up.rootDir = tmp;
    up.name = "UpdateApp";
    up.id = "org.devcentr.updateapp";
    up.version_ = "0.3.2";
    up.exe = "updateapp.exe";
    up.files = ["updateapp.exe"];
    up.updates.repo = "dev-centr/updateapp";
    up.updates.feeds = ["https://github.com/dev-centr/updateapp/releases/latest/download/latest.json"];
    plug.emitSources(up, outDir);
    assert(exists(buildPath(outDir, "update-config.kdl")));
    auto upText = readText(buildPath(outDir, "UpdateApp.nsi"));
    assert(upText.canFind(`File "update-config.kdl"`));

    // Declarative post-install and pre-uninstall hooks
    import easyinstaller.project : HookCommand;
    InstallerProject hp;
    hp.rootDir = tmp;
    hp.name = "HookApp";
    hp.id = "org.devcentr.hookapp";
    hp.version_ = "0.4.0";
    hp.exe = "hookapp.exe";
    hp.files = ["hookapp.exe"];
    hp.postInstall = [
        HookCommand("hookapp.exe", `sync --stub="{instdir}\osh-shim.exe"`, false, false),
        HookCommand("hookapp-gui.exe", "", true, true),
    ];
    hp.preUninstall = [
        HookCommand("hookapp.exe", "uninstall-hook", false, false),
    ];
    plug.emitSources(hp, outDir);
    auto hpText = readText(buildPath(outDir, "HookApp.nsi"));
    assert(hpText.canFind("nsExec::ExecToStack /TIMEOUT=30000 `\"$INSTDIR\\hookapp.exe\" sync --stub=$\\\"$INSTDIR\\osh-shim.exe$\\\"`")
        || hpText.canFind("nsExec::ExecToStack /TIMEOUT=30000 `\"$INSTDIR\\hookapp.exe\" sync --stub=$\\\"$INSTDIR\\osh-shim.exe$\\\"`")
        || hpText.canFind("sync --stub=$\\\"$INSTDIR\\osh-shim.exe$\\\""));
    assert(hpText.canFind("post-install launch hookapp-gui.exe"));
    assert(hpText.canFind("${IfNot} ${Silent}"));
    assert(hpText.canFind("Exec `\"$INSTDIR\\hookapp-gui.exe\"`"));
    assert(hpText.canFind("${If} ${FileExists} \"$INSTDIR\\hookapp.exe\""));
    assert(hpText.canFind("pre-uninstall hookapp.exe"));
    foreach (ln; hpText.lineSplitter)
    {
        if (ln.canFind("nsExec::Exec"))
            assert(ln.length < 900);
    }
}

unittest
{
    // start-menu-shortcut: auto (default), true, false.
    import std.algorithm : count;
    import std.file : readText, rmdirRecurse, tempDir, write;
    auto tmp = buildPath(tempDir(), "ibex-nsis-shortcut-test");
    if (exists(tmp)) rmdirRecurse(tmp);
    mkdirRecurse(tmp);
    scope (exit) if (exists(tmp)) rmdirRecurse(tmp);

    ubyte[] fakePe(ushort subsystem)
    {
        auto b = new ubyte[0x200];
        b[0] = 'M'; b[1] = 'Z';
        b[0x3c] = 0x80; // e_lfanew
        b[0x80] = 'P'; b[0x81] = 'E';
        auto off = 0x80 + 24 + 68;
        b[off] = cast(ubyte)(subsystem & 0xff);
        b[off + 1] = cast(ubyte)(subsystem >> 8);
        return b;
    }
    write(buildPath(tmp, "gui.exe"), fakePe(2));
    write(buildPath(tmp, "cli.exe"), fakePe(3));

    auto plug = new NsisPlugin();
    auto outDir = buildPath(tmp, "dist");
    string emit(string exe, string mode, string kind = "")
    {
        InstallerProject p;
        p.rootDir = tmp;
        p.name = "SampleTool";
        p.id = "org.devcentr.sample";
        p.version_ = "1.0.0";
        p.publisher = "DevCentr";
        p.exe = exe;
        p.startMenuShortcut = mode;
        p.appKind = kind;
        p.files = ["*"];
        plug.emitSources(p, outDir);
        return readText(buildPath(outDir, "SampleTool.nsi"));
    }
    auto shortcut = `CreateShortcut "$SMPROGRAMS\${PRODUCT_NAME}.lnk"`;
    auto removal = `Delete "$SMPROGRAMS\${PRODUCT_NAME}.lnk"`;
    auto installedApps = `WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayName"`;

    // auto follows app-kind: gui gets a shortcut; cli and undeclared do not
    auto t = emit("gui.exe", "auto", "gui");
    assert(t.canFind(shortcut) && t.count(removal) == 2);
    assert(t.canFind("SHChangeNotify") && t.canFind("TileCache_*"));
    t = emit("cli.exe", "auto", "cli");
    assert(!t.canFind(shortcut) && !t.canFind(removal));
    assert(!t.canFind("SHChangeNotify") && !t.canFind("TileCache_*"));
    assert(t.canFind(installedApps));
    t = emit("gui.exe", "auto");
    assert(!t.canFind(shortcut));
    t = emit("", "auto", "gui");
    assert(!t.canFind(shortcut));

    // auto ignores the exe's PE subsystem: a contradiction only warns
    t = emit("cli.exe", "auto", "gui");
    assert(t.canFind(shortcut));

    // true: shortcut even for a CLI app
    t = emit("cli.exe", "true", "cli");
    assert(t.canFind(shortcut) && t.count(removal) == 2);
    assert(t.canFind("SHChangeNotify") && t.canFind("TileCache_*"));

    // false: no shortcut even for a GUI app; Installed apps entry remains
    t = emit("gui.exe", "false", "gui");
    assert(!t.canFind(shortcut) && !t.canFind(removal));
    assert(!t.canFind("SHChangeNotify") && !t.canFind("TileCache_*"));
    assert(t.canFind(installedApps));
    assert(t.canFind(`DeleteRegKey HKCU "${UNINSTALL_KEY}"`));

    // warnings: undeclared app-kind, and app-kind contradicting the exe
    InstallerProject q;
    q.rootDir = tmp;
    q.exe = "gui.exe";
    assert(startMenuShortcutWarnings(q).length == 1);
    q.appKind = "gui";
    assert(startMenuShortcutWarnings(q).length == 0);
    q.appKind = "cli";
    assert(startMenuShortcutWarnings(q).length == 1);
    q.exe = "cli.exe";
    assert(startMenuShortcutWarnings(q).length == 0);
    q.appKind = "gui";
    assert(startMenuShortcutWarnings(q).length == 1);
}

unittest
{
    import std.algorithm : count;
    import std.file : readText, rmdirRecurse, tempDir;
    auto tmp = buildPath(tempDir(), "ibex-nsis-folder-alias-test");
    if (exists(tmp)) rmdirRecurse(tmp);
    mkdirRecurse(tmp);
    scope (exit) if (exists(tmp)) rmdirRecurse(tmp);

    InstallerProject p;
    p.rootDir = tmp;
    p.name = "DevHome";
    p.id = "org.devcentr.DevHome";
    p.version_ = "0.8.0";
    p.publisher = "DevCentr";
    p.exe = "DevHome.exe";
    p.appKind = "gui";
    p.files = ["DevHome.exe"];
    p.extras["startMenuFolder"] = "DevCentr";
    p.extras["startMenuName"] = "DevHome";
    p.extras["startMenuComment"] = "DevCentr — Development Orchestration Suite";
    p.extras["legacyStartMenuNames"] = `DevCentr Vibrato, DevCentr\DevCentr.lnk`;
    p.extras["appPathAliases"] = "DevHome.exe, DevCentr.exe";
    p.extras["startMenuKeywords"] = "orchestrate;dev home";
    p.extras["startMenuAliases"] = "DevHome Orchestrate=DevHomeAlias.exe";

    auto plug = new NsisPlugin();
    auto outDir = buildPath(tmp, "dist");
    plug.emitSources(p, outDir);
    auto t = readText(buildPath(outDir, "DevHome.nsi"));

    // Subfolder creation, shortcut creation, and uninstall cleanup
    assert(t.canFind(`CreateDirectory "$SMPROGRAMS\DevCentr"`));
    assert(t.canFind(`CreateShortcut "$SMPROGRAMS\DevCentr\DevHome.lnk" "$INSTDIR\DevHome.exe"`));
    assert(t.canFind(`CreateShortcut "$SMPROGRAMS\DevCentr\DevHome Orchestrate.lnk" "$INSTDIR\DevHomeAlias.exe"`));
    assert(t.canFind(`set-start-keywords.ps1`));
    assert(t.count(`Delete "$SMPROGRAMS\DevCentr\DevHome Orchestrate.lnk"`) == 2);
    assert(exists(buildPath(outDir, "set-start-keywords.ps1")));
    auto kwText = readText(buildPath(outDir, "set-start-keywords.ps1"));
    assert(kwText.canFind(`Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99")`));
    assert(!kwText.canFind(`Guid(""`));
    assert(t.count(`Delete "$SMPROGRAMS\DevCentr\DevHome.lnk"`) == 2);
    assert(t.canFind(`SHChangeNotify(i 0x00001000, i 0x0005, w "$SMPROGRAMS\DevCentr", i 0)`));
    assert(t.canFind(`RMDir "$SMPROGRAMS\DevCentr"`));

    // Legacy shortcuts cleaned up on both install and uninstall
    assert(t.count(`Delete "$SMPROGRAMS\DevCentr Vibrato.lnk"`) == 2);
    assert(t.count(`Delete "$SMPROGRAMS\DevCentr\DevCentr.lnk"`) == 2);
    // During install, don't RMDir the active startMenuFolder ("DevCentr")
    auto uninstIdx = t.indexOf(`Section "Uninstall"`);
    assert(uninstIdx > 0);
    assert(!t[0 .. uninstIdx].canFind(`RMDir "$SMPROGRAMS\DevCentr"`));

    // App Paths aliases registered on install and removed on uninstall
    assert(t.canFind(`WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\App Paths\DevHome.exe" "" "$INSTDIR\DevHome.exe"`));
    assert(t.canFind(`WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\App Paths\DevHome.exe" "Path" "$INSTDIR"`));
    assert(t.canFind(`WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\App Paths\DevCentr.exe" "" "$INSTDIR\DevHome.exe"`));
    assert(t.canFind(`WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\App Paths\DevCentr.exe" "Path" "$INSTDIR"`));
    assert(t.canFind(`DeleteRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\App Paths\DevHome.exe"`));
    assert(t.canFind(`DeleteRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\App Paths\DevCentr.exe"`));

    // UAC-gated per-machine Program Files option enabled by default on user-scope installers
    assert(t.canFind("IbexScopePageCreate"));
    assert(t.canFind("0x160C 0 1"));
    assert(t.canFind("/ALLUSERS"));
    assert(t.canFind(`ExecShell "runas"`));
    assert(t.canFind(`WriteRegStr HKLM "${UNINSTALL_KEY}" "DisplayName"`));
    assert(t.canFind("Function un.onInit"));

    // Opt-out removes the scope selector page and HKLM branches
    p.extras["allowMachineInstall"] = "false";
    plug.emitSources(p, outDir);
    auto off = readText(buildPath(outDir, "DevHome.nsi"));
    assert(!off.canFind("IbexScopePageCreate"));
    assert(!off.canFind(`ExecShell "runas"`));
    assert(!off.canFind(`WriteRegStr HKLM "${UNINSTALL_KEY}"`));
}

private string sanitizeNsisIdent(string s) pure @safe
{
    char[] outBuf;
    foreach (char c; s)
    {
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_')
            outBuf ~= c;
        else
            outBuf ~= '_';
    }
    return outBuf.length ? outBuf.idup : "opt";
}

unittest
{
    import std.file : rmdirRecurse, tempDir, mkdirRecurse, readText;
    import std.uuid : randomUUID;

    auto root = buildPath(tempDir, "ibex-nsis-comp-" ~ randomUUID.toString());
    auto outDir = buildPath(root, "dist");
    mkdirRecurse(root);
    scope (exit)
        if (exists(root)) rmdirRecurse(root);

    InstallerProject p;
    p.name = "agent-bus";
    p.version_ = "0.5.1";
    p.id = "DevCentr.AgentBus";
    p.exe = "agent-bus.exe";
    p.appKind = "cli";
    p.rootDir = root;
    p.files = ["agent-bus.exe"];
    OptionalComponent c;
    c.id = "grok-bot-cli";
    c.title = "Grok Bot CLI fallback";
    c.defaultSelected = false;
    c.silentFlag = "/WITH_GROK_BOT_CLI";
    c.filesOptional = true;
    c.files = ["vendor/grok-bot-cli.tgz"];
    p.components = [c];

    auto plug = new NsisPlugin();
    plug.emitSources(p, outDir);
    auto t = readText(buildPath(outDir, "agent-bus.nsi"));
    assert(t.canFind("Page components"));
    assert(t.canFind("SectionIn RO"));
    assert(t.canFind(`Section /o "Grok Bot CLI fallback" Sec_grok_bot_cli`));
    assert(t.canFind("/WITH_GROK_BOT_CLI"));
    assert(t.canFind("optional file not staged: vendor/grok-bot-cli.tgz"));
}
