module easyinstaller.plugins.inno;

import easyinstaller.plugin;
import easyinstaller.project : CliShimSpec, InstallerProject, effectiveShims, extra, extraFlag, useLegacyRawPath;
import easyinstaller.shim_registry : stageOshShimAssets;
import std.algorithm : canFind;
import std.array : appender;
import std.file : exists, isDir, mkdirRecurse, write;
import std.format : formattedWrite;
import std.path : buildPath, dirName;
import std.process : executeShell;
import std.string : replace, toLower;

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
            string[] candidates = [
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
    string guiDetectHint() { return "Install Inno Setup 6 (ISCC.exe)"; }
    string installPlaybook() { return "install-inno.cmk"; }
    ExtraField[] extrasSchema()
    {
        return [
            ExtraField("compression", "string", "lzma", "Inno Compression (lzma, zip, none)"),
            ExtraField("solid", "bool", "true", "SolidCompression"),
            ExtraField("outputBaseFilename", "string", "", "OutputBaseFilename (default: <name>-setup)"),
            ExtraField("privilegesRequired", "string", "", "lowest (default for user scope) or admin (default for machine scope)"),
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
            foreach (c; [
                `C:\Program Files (x86)\Inno Setup 6\Compil32.exe`,
                `C:\Program Files\Inno Setup 6\Compil32.exe`,
            ])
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
        auto isMachine = project.shimScope.toLower == "machine";
        auto privReq = extra(project, "privilegesRequired", isMachine ? "admin" : "lowest");
        auto defaultDir = isMachine ? (`{autopf}\` ~ project.name) : (`{localappdata}\` ~ project.name);
        auto shims = effectiveShims(project);
        auto legacyPath = useLegacyRawPath(project);
        auto scopeArg = isMachine ? "Machine" : "User";

        if (shims.length > 0)
        {
            stageOshShimAssets(outDir, shims[0].command, project.id);
        }

        auto sb = appender!string();
        sb.formattedWrite("[Setup]\n");
        sb.formattedWrite("AppId={{%s}\n", project.id);
        sb.formattedWrite("AppName=%s\n", project.name);
        sb.formattedWrite("AppVersion=%s\n", project.version_);
        sb.formattedWrite("AppPublisher=%s\n", project.publisher);
        sb.formattedWrite("DefaultDirName=%s\n", defaultDir);
        sb.formattedWrite("PrivilegesRequired=%s\n", privReq);
        sb.formattedWrite("OutputDir=.\n");
        sb.formattedWrite("OutputBaseFilename=%s\n", baseNameOut);
        sb.formattedWrite("Compression=%s\n", compression);
        sb.formattedWrite("SolidCompression=%s\n", solid);
        if (shims.length > 0 || legacyPath)
            sb.formattedWrite("ChangesEnvironment=yes\n");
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

        if (shims.length > 0)
        {
            sb.formattedWrite("; FreeCLI CLI Shims (SH-n): immutable dispatcher + registrar (no per-app PATH pollution)\n");
            sb.formattedWrite("Source: \"osh-shim.exe\"; DestDir: \"{app}\"; Flags: ignoreversion\n");
            sb.formattedWrite("Source: \"register-osh-shim.ps1\"; DestDir: \"{app}\"; Flags: ignoreversion\n");

            sb.formattedWrite("\n[Run]\n");
            foreach (s; shims)
            {
                auto targetWin = s.target.replace("/", `\`);
                sb.formattedWrite(
                    "Filename: \"{sys}\\WindowsPowerShell\\v1.0\\powershell.exe\"; Parameters: \"-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File \"\"{app}\\register-osh-shim.ps1\"\" -Action Register -Command \"\"%s\"\" -TargetExe \"\"{app}\\%s\"\" -StubExe \"\"{app}\\osh-shim.exe\"\" -Owner \"\"ibex\"\" -Package \"\"%s\"\" -PackageVersion \"\"%s\"\" -Scope %s\"; Flags: runhidden waituntilterminated\n",
                    s.command, targetWin, project.id, project.version_, scopeArg
                );
            }

            sb.formattedWrite("\n[UninstallRun]\n");
            foreach (s; shims)
            {
                sb.formattedWrite(
                    "Filename: \"{sys}\\WindowsPowerShell\\v1.0\\powershell.exe\"; Parameters: \"-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File \"\"{app}\\register-osh-shim.ps1\"\" -Action Unregister -Command \"\"%s\"\" -Owner \"\"ibex\"\" -Scope %s\"; Flags: runhidden waituntilterminated; RunOnceId: \"UnregisterOshShim_%s\"\n",
                    s.command, scopeArg, s.command
                );
            }
        }
        else if (legacyPath)
        {
            // Explicit SH-15 legacy escape hatch (path-mode "legacy-path") with duplicate guard.
            sb.formattedWrite("\n[Code]\n");
            sb.formattedWrite("function NeedsAddPath(Param: string): boolean;\n");
            sb.formattedWrite("var OrigPath: string;\n");
            sb.formattedWrite("begin\n");
            sb.formattedWrite("  if not RegQueryStringValue(HKEY_CURRENT_USER, 'Environment', 'Path', OrigPath) then begin Result := True; exit; end;\n");
            sb.formattedWrite("  Result := Pos(';' + Uppercase(Param) + ';', ';' + Uppercase(OrigPath) + ';') = 0;\n");
            sb.formattedWrite("end;\n\n");
            sb.formattedWrite("[Registry]\n");
            sb.formattedWrite("Root: HKCU; Subkey: \"Environment\"; ValueType: expandsz; ValueName: \"Path\"; ValueData: \"{olddata};{app}\"; Flags: preservestringtype; Check: NeedsAddPath(ExpandConstant('{app}'))\n");
        }

        write(iss, sb.data);
        return "Wrote " ~ iss;
    }

    string build(const ref InstallerProject project, string outDir)
    {
        auto msg = emitSources(project, outDir);
        auto tool = detectTool();
        if (!tool.length)
            throw new Exception(msg ~ "\nISCC not found — run: ibex plugins install-tool inno");
        auto iss = buildPath(outDir, project.name ~ ".iss");
        auto r = executeShell(`"` ~ tool ~ `" "` ~ iss ~ `"`);
        if (r.status != 0)
            throw new Exception(msg ~ "\nISCC failed (exit " ~ toStr(r.status) ~ "):\n" ~ r.output);
        return msg ~ "\n" ~ r.output;
    }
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
    p.addToPath = true;
    p.files = ["bin/sample.exe"];

    auto plug = new InnoPlugin();
    auto outDir = buildPath(tmp, "dist");
    plug.emitSources(p, outDir);
    auto issText = readText(buildPath(outDir, "SampleTool.iss"));
    assert(!issText.canFind(`{autopf}\\`));
    assert(!issText.canFind(`..\\`));
    assert(issText.canFind("register-osh-shim.ps1"));
    assert(issText.canFind("[UninstallRun]"));
    assert(!issText.canFind("{olddata};{app}"));
}
