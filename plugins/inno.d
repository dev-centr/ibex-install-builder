module easyinstaller.plugins.inno;

import easyinstaller.plugin;
import easyinstaller.project : CliShimSpec, InstallerProject, effectiveShims, extra, extraFlag, filesIncludeName, startMenuShortcutWarnings, useLegacyRawPath, wantsStartMenuShortcut, writeUpdateConfigFile;
import easyinstaller.shim_registry : stageOshShimAssets;
import std.algorithm : canFind;
import std.array : appender;
import std.file : exists, isDir, mkdirRecurse, write;
import std.format : formattedWrite;
import std.path : buildPath, dirName;
import std.process : Config, environment, execute;
import std.stdio : stderr;
import std.string : replace, strip, toLower;

final class InnoPlugin : InstallerPlugin
{
    string id() { return "inno"; }
    string displayName() { return "Inno Setup"; }
    string[] targets() { return ["windows"]; }
    bool canBuild() { return detectTool().length > 0; }

    string detectTool()
    {
        auto w = which("ISCC");
        if (w.length)
            return w;
        version (Windows)
        {
            auto localAppData = environment.get("LOCALAPPDATA", "");
            string[] candidates;
            if (localAppData.length)
            {
                candidates ~= buildPath(localAppData, "Programs", "Inno Setup 7", "ISCC.exe");
                candidates ~= buildPath(localAppData, "Programs", "Inno Setup 6", "ISCC.exe");
            }
            candidates ~= [
                `C:\Program Files (x86)\Inno Setup 7\ISCC.exe`,
                `C:\Program Files\Inno Setup 7\ISCC.exe`,
                `C:\Program Files (x86)\Inno Setup 6\ISCC.exe`,
                `C:\Program Files\Inno Setup 6\ISCC.exe`,
            ];
            foreach (c; candidates)
                if (exists(c))
                    return c;
        }
        return "";
    }

    string guiName() { return "Inno Setup IDE"; }
    string guiInstallUrl() { return "https://jrsoftware.org/isdl.php"; }
    string guiDetectHint() { return "Install Inno Setup 6/7 (ISCC.exe)"; }
    string installPlaybook() { return "install-inno.cmk"; }
    ExtraField[] extrasSchema()
    {
        return [
            ExtraField("installDir", "string", "", "Inno DefaultDirName (default: {localappdata}\\<name> for user, {autopf}\\<name> for admin)"),
            ExtraField("compression", "string", "lzma", "Inno Compression (lzma, zip, none)"),
            ExtraField("solid", "bool", "true", "SolidCompression"),
            ExtraField("outputBaseFilename", "string", "", "OutputBaseFilename (default: <name>-setup)"),
            ExtraField("privilegesRequired", "string", "", "lowest (default for user scope) or admin (default for machine scope)"),
            ExtraField("allowMachineInstall", "bool", "true", "Show UAC-gated 'Install for all users (Program Files)' choice on user-scope installers"),
            ExtraField("startMenuName", "string", "", "Start menu shortcut name (defaults to project name)"),
            ExtraField("startMenuComment", "string", "", "Start menu shortcut description comment"),
        ];
    }
    string detectGui()
    {
        auto iscc = detectTool();
        if (iscc.length)
        {
            auto compil = buildPath(dirName(iscc), "Compil32.exe");
            if (exists(compil))
                return compil;
        }
        version (Windows)
        {
            auto localAppData = environment.get("LOCALAPPDATA", "");
            string[] candidates;
            if (localAppData.length)
            {
                candidates ~= buildPath(localAppData, "Programs", "Inno Setup 7", "Compil32.exe");
                candidates ~= buildPath(localAppData, "Programs", "Inno Setup 6", "Compil32.exe");
            }
            candidates ~= [
                `C:\Program Files (x86)\Inno Setup 7\Compil32.exe`,
                `C:\Program Files\Inno Setup 7\Compil32.exe`,
                `C:\Program Files (x86)\Inno Setup 6\Compil32.exe`,
                `C:\Program Files\Inno Setup 6\Compil32.exe`,
            ];
            foreach (c; candidates)
                if (exists(c))
                    return c;
        }
        return "";
    }
    string designerSource(const ref InstallerProject project, string outDir)
    {
        return buildPath(outDir, project.name ~ ".iss");
    }

    string emitSources(const ref InstallerProject project, string outDir)
    {
        if (!exists(outDir))
            mkdirRecurse(outDir);
        auto iss = buildPath(outDir, project.name ~ ".iss");
        auto compression = extra(project, "compression", "lzma");
        auto solid = extraFlag(project, "solid", true) ? "yes" : "no";
        auto baseNameOut = extra(project, "outputBaseFilename", project.name ~ "-setup");
        auto isMachineScope = project.shimScope.toLower == "machine";
        auto privReq = extra(project, "privilegesRequired", isMachineScope ? "admin" : "lowest");
        auto isAdmin = privReq.toLower == "admin";
        auto allowMachine = !isAdmin && extraFlag(project, "allowMachineInstall", true);
        auto defaultDir = (isAdmin || allowMachine) ? (`{autopf}\` ~ project.name) : (`{localappdata}\` ~ project.name);
        auto installDir = extra(project, "installDir", defaultDir);
        if (allowMachine)
            installDir = rewriteLocalAppDataToAutoPf(installDir, project.name);
        auto shims = effectiveShims(project);
        auto legacyPath = useLegacyRawPath(project);
        auto scopeArg = isMachineScope ? "Machine" : "User";
        auto runtimeScopeArg = allowMachine ? "{code:IbexScope}" : scopeArg;
        auto wantShortcut = wantsStartMenuShortcut(project);
        auto smName = extra(project, "startMenuName", project.name);
        auto smComment = extra(project, "startMenuComment", "");

        foreach (warning; startMenuShortcutWarnings(project))
            stderr.writeln("warning: ", warning);

        auto hasUpdates = project.updates.configured;
        if (hasUpdates)
            writeUpdateConfigFile(project, buildPath(outDir, "update-config.kdl"));

        if (shims.length > 0)
        {
            auto staged = stageOshShimAssets(outDir, shims[0].command, project.id);
            if (!staged.stubPath.length)
                stderr.writeln("warning: osh-shim.exe not found; Inno shim installers require osh-shim.exe (build with `dub build -c osh-shim` or set OSH_SHIM_STUB).");
        }

        auto appIdClean = formatInnoAppId(project.id);

        auto sb = appender!string();
        sb.formattedWrite("[Setup]\n");
        sb.formattedWrite("AppId={{%s}\n", appIdClean);
        sb.formattedWrite("AppName=%s\n", project.name);
        sb.formattedWrite("AppVersion=%s\n", project.version_);
        sb.formattedWrite("AppPublisher=%s\n", project.publisher);
        sb.formattedWrite("DefaultDirName=%s\n", installDir);
        sb.formattedWrite("PrivilegesRequired=%s\n", privReq);
        if (allowMachine)
            sb.formattedWrite("PrivilegesRequiredOverridesAllowed=dialog commandline\n");
        sb.formattedWrite("OutputDir=.\n");
        sb.formattedWrite("OutputBaseFilename=%s\n", baseNameOut);
        sb.formattedWrite("Compression=%s\n", compression);
        sb.formattedWrite("SolidCompression=%s\n", solid);
        sb.formattedWrite("CloseApplications=yes\n");
        sb.formattedWrite("SetupLogging=yes\n");
        if (shims.length > 0 || legacyPath)
            sb.formattedWrite("ChangesEnvironment=yes\n");
        if (project.components.length > 0)
        {
            sb.formattedWrite("\n[Components]\n");
            sb.formattedWrite("Name: \"core\"; Description: \"%s (required)\"; Types: full compact custom; Flags: fixed\n", project.name);
            foreach (c; project.components)
            {
                auto cid = sanitizeRunOnceId(c.id);
                auto desc = c.title.length ? c.title : c.id;
                if (c.defaultSelected)
                    sb.formattedWrite("Name: \"%s\"; Description: \"%s\"; Types: full compact\n", cid, desc);
                else
                    sb.formattedWrite("Name: \"%s\"; Description: \"%s\"; Types: full\n", cid, desc);
            }
        }
        sb.formattedWrite("\n[Files]\n");

        if (project.files.canFind("*"))
        {
            sb.formattedWrite("Source: \"..\\*\"; DestDir: \"{app}\"; Excludes: \"dist,dist\\*,.git,.git\\*,installer.kdl,ci-runner.sdl\"; Flags: ignoreversion recursesubdirs createallsubdirs\n");
        }
        else
        {
            foreach (f; project.files)
            {
                auto relWin = f.replace("/", `\`);
                auto absCheck = buildPath(project.rootDir, f);
                if (exists(absCheck) && isDir(absCheck))
                {
                    sb.formattedWrite("Source: \"..\\%s\\*\"; DestDir: \"{app}\\%s\"; Flags: ignoreversion recursesubdirs createallsubdirs\n", relWin, relWin);
                }
                else
                {
                    auto subDir = dirName(relWin);
                    string dest = (subDir.length && subDir != ".") ? (`{app}\` ~ subDir) : `{app}`;
                    sb.formattedWrite("Source: \"..\\%s\"; DestDir: \"%s\"; Flags: ignoreversion\n", relWin, dest);
                }
            }
        }

        if (hasUpdates && !filesIncludeName(project.files, "update-config.kdl"))
        {
            sb.formattedWrite("; Declarative runtime update config\n");
            sb.formattedWrite("Source: \"update-config.kdl\"; DestDir: \"{app}\"; Flags: ignoreversion\n");
        }

        if (shims.length > 0)
        {
            sb.formattedWrite("; FreeCLI CLI Shims (SH-n): immutable dispatcher + registrar (no per-app PATH pollution)\n");
            sb.formattedWrite("Source: \"osh-shim.exe\"; DestDir: \"{app}\"; Flags: ignoreversion\n");
            sb.formattedWrite("Source: \"register-osh-shim.ps1\"; DestDir: \"{app}\"; Flags: ignoreversion\n");
        }
        foreach (c; project.components)
        {
            auto cid = sanitizeRunOnceId(c.id);
            foreach (f; c.files)
            {
                auto absCheck = buildPath(project.rootDir, f);
                if (!exists(absCheck) && c.filesOptional)
                    continue;
                auto relWin = f.replace("/", `\`);
                if (exists(absCheck) && isDir(absCheck))
                    sb.formattedWrite("Source: \"..\\%s\\*\"; DestDir: \"{app}\\%s\"; Components: %s; Flags: ignoreversion recursesubdirs createallsubdirs\n", relWin, relWin, cid);
                else
                {
                    auto subDir = dirName(relWin);
                    string dest = (subDir.length && subDir != ".") ? (`{app}\` ~ subDir) : `{app}`;
                    sb.formattedWrite("Source: \"..\\%s\"; DestDir: \"%s\"; Components: %s; Flags: ignoreversion\n", relWin, dest, cid);
                }
            }
        }

        if (wantShortcut)
        {
            auto exeWin = project.exe.replace("/", `\`);
            sb.formattedWrite("\n[Icons]\n");
            if (smComment.length)
                sb.formattedWrite("Name: \"{autoprograms}\\%s\"; Filename: \"{app}\\%s\"; Comment: \"%s\"\n", smName, exeWin, smComment);
            else
                sb.formattedWrite("Name: \"{autoprograms}\\%s\"; Filename: \"{app}\\%s\"\n", smName, exeWin);
        }

        if (shims.length > 0 || project.postInstall.length > 0)
        {
            sb.formattedWrite("\n[Run]\n");
            foreach (s; shims)
            {
                auto targetWin = s.target.replace("/", `\`);
                sb.formattedWrite(
                    "Filename: \"{sys}\\WindowsPowerShell\\v1.0\\powershell.exe\"; Parameters: \"-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File \"\"{app}\\register-osh-shim.ps1\"\" -Action Register -Command \"\"%s\"\" -TargetExe \"\"{app}\\%s\"\" -StubExe \"\"{app}\\osh-shim.exe\"\" -Owner \"\"ibex\"\" -Package \"\"%s\"\" -PackageVersion \"\"%s\"\" -Scope %s\"; Flags: runhidden waituntilterminated\n",
                    s.command, targetWin, project.id, project.version_, runtimeScopeArg
                );
            }
            foreach (h; project.postInstall)
            {
                auto exeWin = h.exe.replace("/", `\`);
                auto argsExp = expandHookArgsInno(h.args);
                string flags;
                if (h.noWait && h.skipIfSilent)
                    flags = "nowait postinstall skipifsilent";
                else if (h.noWait)
                    flags = "nowait postinstall";
                else if (h.skipIfSilent)
                    flags = "runhidden waituntilterminated skipifsilent";
                else
                    flags = "runhidden waituntilterminated";
                if (argsExp.length)
                    sb.formattedWrite("Filename: \"{app}\\%s\"; Parameters: \"%s\"; Flags: %s\n", exeWin, argsExp, flags);
                else
                    sb.formattedWrite("Filename: \"{app}\\%s\"; Flags: %s\n", exeWin, flags);
            }
            foreach (c; project.components)
            {
                auto cid = sanitizeRunOnceId(c.id);
                foreach (h; c.postInstall)
                {
                    auto exeWin = h.exe.replace("/", `\`);
                    auto argsExp = expandHookArgsInno(h.args);
                    if (argsExp.length)
                        sb.formattedWrite("Filename: \"{app}\\%s\"; Parameters: \"%s\"; Components: %s; Flags: runhidden waituntilterminated\n", exeWin, argsExp, cid);
                    else
                        sb.formattedWrite("Filename: \"{app}\\%s\"; Components: %s; Flags: runhidden waituntilterminated\n", exeWin, cid);
                }
            }
        }

        if (shims.length > 0 || project.preUninstall.length > 0)
        {
            sb.formattedWrite("\n[UninstallRun]\n");
            foreach (h; project.preUninstall)
            {
                auto exeWin = h.exe.replace("/", `\`);
                auto argsExp = expandHookArgsInno(h.args);
                auto roId = "PreUninstall_" ~ sanitizeRunOnceId(h.exe ~ "_" ~ h.args);
                if (argsExp.length)
                    sb.formattedWrite("Filename: \"{app}\\%s\"; Parameters: \"%s\"; Flags: runhidden waituntilterminated; RunOnceId: \"%s\"\n", exeWin, argsExp, roId);
                else
                    sb.formattedWrite("Filename: \"{app}\\%s\"; Flags: runhidden waituntilterminated; RunOnceId: \"%s\"\n", exeWin, roId);
            }
            foreach (s; shims)
            {
                sb.formattedWrite(
                    "Filename: \"{sys}\\WindowsPowerShell\\v1.0\\powershell.exe\"; Parameters: \"-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File \"\"{app}\\register-osh-shim.ps1\"\" -Action Unregister -Command \"\"%s\"\" -Owner \"\"ibex\"\" -Package \"\"%s\"\" -Scope %s\"; Flags: runhidden waituntilterminated; RunOnceId: \"UnregisterOshShim_%s\"\n",
                    s.command, project.id, runtimeScopeArg, sanitizeRunOnceId(s.command)
                );
            }
        }
        if (allowMachine || (shims.length == 0 && legacyPath))
        {
            sb.formattedWrite("\n[Code]\n");
            if (allowMachine)
            {
                sb.formattedWrite("function IbexScope(Param: string): string;\n");
                sb.formattedWrite("begin\n");
                sb.formattedWrite("  if IsAdminInstallMode then Result := 'Machine' else Result := 'User';\n");
                sb.formattedWrite("end;\n");
            }
            if (shims.length == 0 && legacyPath)
            {
                auto innoHive = isAdmin ? "HKEY_LOCAL_MACHINE" : "HKEY_CURRENT_USER";
                auto innoSubKey = isAdmin ? `SYSTEM\CurrentControlSet\Control\Session Manager\Environment` : "Environment";
                // Explicit SH-15 legacy escape hatch (path-mode "legacy-path") supporting user/machine scope and uninstall cleanup.
                if (allowMachine)
                    sb.formattedWrite("\n");
                sb.formattedWrite("function NormalizePathList(S: string): string;\n");
                sb.formattedWrite("begin\n");
                sb.formattedWrite("  Result := S;\n");
                sb.formattedWrite("  while (Length(Result) > 0) and (Result[1] = ';') do Delete(Result, 1, 1);\n");
                sb.formattedWrite("  while (Length(Result) > 0) and (Result[Length(Result)] = ';') do Delete(Result, Length(Result), 1);\n");
                sb.formattedWrite("end;\n\n");
                sb.formattedWrite("procedure CurStepChanged(CurStep: TSetupStep);\n");
                sb.formattedWrite("var OrigPath, AppDir, NewPath, SubKey: string; RootKey: Integer;\n");
                sb.formattedWrite("begin\n");
                sb.formattedWrite("  if CurStep <> ssPostInstall then exit;\n");
                if (allowMachine)
                {
                    sb.formattedWrite("  if IsAdminInstallMode then begin RootKey := HKEY_LOCAL_MACHINE; SubKey := 'SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment'; end\n");
                    sb.formattedWrite("  else begin RootKey := HKEY_CURRENT_USER; SubKey := 'Environment'; end;\n");
                }
                else
                {
                    sb.formattedWrite("  RootKey := %s;\n", innoHive);
                    sb.formattedWrite("  SubKey := '%s';\n", innoSubKey);
                }
                sb.formattedWrite("  AppDir := RemoveBackslashUnlessRoot(ExpandConstant('{app}'));\n");
                sb.formattedWrite("  if not RegQueryStringValue(RootKey, SubKey, 'Path', OrigPath) then OrigPath := '';\n");
                sb.formattedWrite("  OrigPath := NormalizePathList(OrigPath);\n");
                sb.formattedWrite("  if Pos(';' + Uppercase(AppDir) + ';', ';' + Uppercase(OrigPath) + ';') > 0 then exit;\n");
                sb.formattedWrite("  if OrigPath = '' then NewPath := AppDir else NewPath := OrigPath + ';' + AppDir;\n");
                sb.formattedWrite("  RegWriteExpandStringValue(RootKey, SubKey, 'Path', NewPath);\n");
                sb.formattedWrite("end;\n\n");
                sb.formattedWrite("procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);\n");
                sb.formattedWrite("var OrigPath, AppDir, UpperApp, CleanPath, Part, OutPath, SubKey: string; P, RootKey: Integer;\n");
                sb.formattedWrite("begin\n");
                sb.formattedWrite("  if CurUninstallStep <> usPostUninstall then exit;\n");
                if (allowMachine)
                {
                    sb.formattedWrite("  if IsAdminInstallMode then begin RootKey := HKEY_LOCAL_MACHINE; SubKey := 'SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment'; end\n");
                    sb.formattedWrite("  else begin RootKey := HKEY_CURRENT_USER; SubKey := 'Environment'; end;\n");
                }
                else
                {
                    sb.formattedWrite("  RootKey := %s;\n", innoHive);
                    sb.formattedWrite("  SubKey := '%s';\n", innoSubKey);
                }
                sb.formattedWrite("  AppDir := RemoveBackslashUnlessRoot(ExpandConstant('{app}'));\n");
                sb.formattedWrite("  UpperApp := Uppercase(AppDir);\n");
                sb.formattedWrite("  if not RegQueryStringValue(RootKey, SubKey, 'Path', OrigPath) then exit;\n");
                sb.formattedWrite("  CleanPath := NormalizePathList(OrigPath);\n");
                sb.formattedWrite("  OutPath := '';\n");
                sb.formattedWrite("  while CleanPath <> '' do begin\n");
                sb.formattedWrite("    P := Pos(';', CleanPath);\n");
                sb.formattedWrite("    if P = 0 then begin Part := CleanPath; CleanPath := ''; end\n");
                sb.formattedWrite("    else begin Part := Copy(CleanPath, 1, P - 1); CleanPath := Copy(CleanPath, P + 1, Length(CleanPath)); end;\n");
                sb.formattedWrite("    if (Part <> '') and (Uppercase(RemoveBackslashUnlessRoot(Part)) <> UpperApp) then begin\n");
                sb.formattedWrite("      if OutPath = '' then OutPath := Part else OutPath := OutPath + ';' + Part;\n");
                sb.formattedWrite("    end;\n");
                sb.formattedWrite("  end;\n");
                sb.formattedWrite("  RegWriteExpandStringValue(RootKey, SubKey, 'Path', OutPath);\n");
                sb.formattedWrite("end;\n");
            }
        }

        write(iss, sb.data);
        return "Wrote " ~ iss;
    }

    string build(const ref InstallerProject project, string outDir)
    {
        auto msg = emitSources(project, outDir);
        if (effectiveShims(project).length > 0 && !exists(buildPath(outDir, "osh-shim.exe")))
            throw new Exception(msg ~ "\nosh-shim.exe not found; build with `dub build -c osh-shim` or set OSH_SHIM_STUB.");
        auto tool = detectTool();
        if (!tool.length)
            throw new Exception(msg ~ "\nISCC not found — run: ibex plugins install-tool inno");
        auto iss = buildPath(outDir, project.name ~ ".iss");
        auto r = execute([tool, iss], null, Config.suppressConsole);
        if (r.status != 0)
            throw new Exception(msg ~ "\nISCC failed (exit " ~ toStr(r.status) ~ "):\n" ~ r.output);
        return msg ~ "\n" ~ r.output;
    }
}

private string rewriteLocalAppDataToAutoPf(string installDir, string fallbackName) pure @safe
{
    auto lower = installDir.toLower;
    enum string p1 = `{localappdata}\programs\`;
    enum string p2 = `{localappdata}\`;
    if (lower.length >= p1.length && lower[0 .. p1.length] == p1)
        return `{autopf}\` ~ installDir[p1.length .. $];
    if (lower.length >= p2.length && lower[0 .. p2.length] == p2)
        return `{autopf}\` ~ installDir[p2.length .. $];
    if (!installDir.length)
        return `{autopf}\` ~ fallbackName;
    return installDir;
}

private string expandHookArgsInno(string args) pure @safe
{
    if (!args.length)
        return "";
    return args.replace("{instdir}", "{app}").replace(`"`, `""`);
}

private string formatInnoAppId(string id) pure @safe
{
    auto s = id.strip();
    if (s.length >= 2 && s[0] == '{' && s[$ - 1] == '}')
        s = s[1 .. $ - 1];
    return s.replace("{", "{{");
}

private string sanitizeRunOnceId(string s) pure @safe
{
    char[] outBuf;
    foreach (char c; s)
    {
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '.')
            outBuf ~= c;
        else
            outBuf ~= '_';
    }
    return outBuf.length ? outBuf.idup : "shim";
}

private string toStr(int n)
{
    import std.conv : to;
    return to!string(n);
}

shared static this()
{
    registerBuiltin(new InnoPlugin());
}

unittest
{
    import std.file : readText, rmdirRecurse, tempDir;
    auto tmp = buildPath(tempDir(), "ibex-inno-test");
    if (exists(tmp)) rmdirRecurse(tmp);
    mkdirRecurse(tmp);
    scope (exit) if (exists(tmp)) rmdirRecurse(tmp);

    InstallerProject p;
    p.rootDir = tmp;
    p.name = "SampleTool";
    p.id = "org.devcentr.sample";
    p.version_ = "1.2.3";
    p.publisher = "DevCentr";
    p.exe = "bin/sample.exe";
    p.appKind = "gui";
    p.addToPath = true;
    p.files = ["bin/sample.exe"];

    auto plug = new InnoPlugin();
    auto outDir = buildPath(tmp, "dist");
    plug.emitSources(p, outDir);
    auto issText = readText(buildPath(outDir, "SampleTool.iss"));
    assert(!issText.canFind(`{autopf}\\`));
    assert(!issText.canFind(`..\\`));
    assert(issText.canFind("CloseApplications=yes"));
    assert(issText.canFind("SetupLogging=yes"));
    assert(issText.canFind(`[Icons]`));
    assert(issText.canFind(`Name: "{autoprograms}\SampleTool"; Filename: "{app}\bin\sample.exe"`));
    assert(issText.canFind("register-osh-shim.ps1"));
    assert(issText.canFind("[UninstallRun]"));
    assert(!issText.canFind("{olddata};{app}"));

    // CLI app-kind skips [Icons]
    p.appKind = "cli";
    plug.emitSources(p, outDir);
    assert(!readText(buildPath(outDir, "SampleTool.iss")).canFind("[Icons]"));

    // legacy-path supports machine scope and uninstall cleanup without {olddata};{app}
    InstallerProject lp;
    lp.rootDir = tmp;
    lp.name = "LegacyInno";
    lp.id = "{DEADBEEF-0000-0000-0000-000000000001}";
    lp.version_ = "0.1.0";
    lp.publisher = "DevCentr";
    lp.addToPath = true;
    lp.pathMode = "legacy-path";
    lp.shimScope = "machine";
    lp.files = ["*"];
    plug.emitSources(lp, outDir);
    auto lpText = readText(buildPath(outDir, "LegacyInno.iss"));
    assert(lpText.canFind("AppId={{DEADBEEF-0000-0000-0000-000000000001}"));
    assert(lpText.canFind("HKEY_LOCAL_MACHINE"));
    assert(lpText.canFind("CurStepChanged"));
    assert(lpText.canFind("CurUninstallStepChanged"));

    // Declarative post-install and pre-uninstall hooks
    import easyinstaller.project : HookCommand;
    import std.string : indexOf;
    InstallerProject hp;
    hp.rootDir = tmp;
    hp.name = "HookInno";
    hp.id = "org.devcentr.hookinno";
    hp.version_ = "0.4.0";
    hp.exe = "hook.exe";
    hp.addToPath = true;
    hp.files = ["hook.exe"];
    hp.postInstall = [
        HookCommand("hook.exe", `sync --stub="{instdir}\osh-shim.exe"`, false, false),
        HookCommand("hook-gui.exe", "", true, true),
    ];
    hp.preUninstall = [
        HookCommand("hook.exe", "cleanup", false, false),
    ];
    plug.emitSources(hp, outDir);
    auto hpText = readText(buildPath(outDir, "HookInno.iss"));
    assert(hpText.canFind(`Parameters: "sync --stub=""{app}\osh-shim.exe"""`));
    assert(hpText.canFind(`Filename: "{app}\hook-gui.exe"; Flags: nowait postinstall skipifsilent`));
    assert(hpText.canFind(`PreUninstall_hook.exe_cleanup`));
    // preUninstall hook must appear before shim Unregister in [UninstallRun]
    assert(hpText.indexOf("PreUninstall_hook.exe_cleanup") < hpText.indexOf("UnregisterOshShim_hook"));

    // UAC-gated per-machine Program Files option (enabled by default on user-scope installers)
    InstallerProject mp;
    mp.rootDir = tmp;
    mp.name = "DualScopeInno";
    mp.id = "org.devcentr.dualscope";
    mp.version_ = "1.0.0";
    mp.exe = "dual.exe";
    mp.addToPath = true;
    mp.files = ["dual.exe"];
    mp.extras["installDir"] = `{localappdata}\Programs\DevCentr`;
    plug.emitSources(mp, outDir);
    auto mpText = readText(buildPath(outDir, "DualScopeInno.iss"));
    assert(mpText.canFind("PrivilegesRequired=lowest"));
    assert(mpText.canFind("PrivilegesRequiredOverridesAllowed=dialog commandline"));
    assert(mpText.canFind(`DefaultDirName={autopf}\DevCentr`));
    assert(mpText.canFind("IsAdminInstallMode"));
    assert(mpText.canFind("-Scope {code:IbexScope}"));

    // Explicit opt-out keeps user-only Inno installer without overrides
    mp.extras["allowMachineInstall"] = "false";
    plug.emitSources(mp, outDir);
    auto mpOff = readText(buildPath(outDir, "DualScopeInno.iss"));
    assert(!mpOff.canFind("PrivilegesRequiredOverridesAllowed"));
    assert(mpOff.canFind(`DefaultDirName={localappdata}\Programs\DevCentr`));
}
