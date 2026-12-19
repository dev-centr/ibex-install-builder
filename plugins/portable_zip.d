module easyinstaller.plugins.portable_zip;

import easyinstaller.plugin;
import easyinstaller.project : CliShimSpec, InstallerProject, effectiveShims, filesIncludeName, toUpdateConfigKdl;
import easyinstaller.shim_registry : emitRegisterOshShimPs1, findDispatcherStub;
import std.algorithm : canFind, endsWith;
import std.array : appender, replace;
import std.file : exists, mkdirRecurse, dirEntries, SpanMode, read, write, isDir, isFile;
import std.format : formattedWrite;
import std.path : absolutePath, baseName, buildNormalizedPath, buildPath, relativePath;
import std.stdio : stderr;
import std.string : startsWith, toLower;
import std.zip;

final class PortableZipPlugin : InstallerPlugin
{
    string id() { return "portable-zip"; }
    string displayName() { return "Portable ZIP"; }
    string[] targets() { return ["all"]; }
    bool canBuild() { return true; }
    string detectTool() { return "(built-in)"; }
    string guiName() { return ""; }
    string guiInstallUrl() { return ""; }
    string guiDetectHint() { return ""; }
    string detectGui() { return ""; }
    string installPlaybook() { return ""; }
    ExtraField[] extrasSchema() { return noExtras(); }
    string designerSource(const ref InstallerProject project, string outDir)
    {
        return "";
    }

    string emitSources(const ref InstallerProject project, string outDir)
    {
        if (!exists(outDir))
            mkdirRecurse(outDir);
        return "portable-zip has no intermediate sources; use build.";
    }

    string build(const ref InstallerProject project, string outDir)
    {
        if (!exists(outDir))
            mkdirRecurse(outDir);
        auto outFile = buildPath(outDir, project.name ~ "-" ~ project.version_ ~ ".zip");
        auto normOutFile = buildNormalizedPath(absolutePath(outFile)).toLower();
        auto zip = new ZipArchive();
        auto root = project.rootDir;

        void addBytes(string zipName, const(ubyte)[] data)
        {
            auto norm = zipName.replace(`\`, "/");
            auto member = new ArchiveMember();
            member.name = norm;
            member.expandedData = data.dup;
            member.compressionMethod = CompressionMethod.deflate;
            zip.addMember(member);
        }

        void addFile(string absPath)
        {
            if (!exists(absPath) || !isFile(absPath))
                return;
            auto normAbs = buildNormalizedPath(absolutePath(absPath)).toLower();
            if (normAbs == normOutFile)
                return;
            auto rel = relativePath(absPath, root).replace(`\`, "/");
            if (rel == "dist" || rel.startsWith("dist/") || rel == "installer.kdl" || rel == "ci-runner.sdl")
                return;
            addBytes(rel, cast(const(ubyte)[]) read(absPath));
        }

        void walk(string dir)
        {
            foreach (e; dirEntries(dir, SpanMode.shallow))
            {
                auto name = baseName(e.name);
                if (name == "." || name == ".." || name == "dist" || name == ".git")
                    continue;
                if (e.isDir)
                    walk(e.name);
                else
                    addFile(e.name);
            }
        }

        bool globAll = project.files.canFind("*");
        if (globAll)
            walk(root);
        else
        {
            foreach (f; project.files)
            {
                auto abs = buildPath(root, f);
                if (exists(abs) && isDir(abs))
                    walk(abs);
                else
                    addFile(abs);
            }
        }

        if (project.updates.configured && !filesIncludeName(project.files, "update-config.kdl"))
            addBytes("update-config.kdl", cast(const(ubyte)[]) toUpdateConfigKdl(project));

        // SH-15: Bundle FreeCLI CLI shim assets + one-command register/unregister helpers.
        auto shims = effectiveShims(project);
        if (shims.length > 0)
        {
            auto scopeArg = (project.shimScope.toLower == "machine") ? "Machine" : "User";
            addBytes("register-osh-shim.ps1", cast(const(ubyte)[]) emitRegisterOshShimPs1(shims[0].command, project.id, "ibex"));

            auto stub = findDispatcherStub();
            if (stub.length > 0 && exists(stub))
                addBytes("osh-shim.exe", cast(const(ubyte)[]) read(stub));
            else
                stderr.writeln("warning: osh-shim.exe not found; install-shim.ps1 in portable-zip will require -StubExe or osh-shim.exe.");

            auto escSq = (string s) => s.replace("'", "''");
            auto reg = appender!string();
            reg.formattedWrite("# Register %s CLI shim(s) via FreeCLI SH-n (no per-app PATH pollution)\n", project.name);
            reg.formattedWrite("$ErrorActionPreference = 'Stop'\n");
            foreach (s; shims)
            {
                auto targetWin = s.target.replace("/", `\`);
                reg.formattedWrite(
                    "& (Join-Path $PSScriptRoot 'register-osh-shim.ps1') -Action Register -Command '%s' -TargetExe (Join-Path $PSScriptRoot '%s') -StubExe (Join-Path $PSScriptRoot 'osh-shim.exe') -Owner 'ibex' -Package '%s' -PackageVersion '%s' -Scope %s\n",
                    escSq(s.command), escSq(targetWin), escSq(project.id), escSq(project.version_), scopeArg
                );
            }
            addBytes("install-shim.ps1", cast(const(ubyte)[]) reg.data);

            auto unreg = appender!string();
            unreg.formattedWrite("# Unregister %s CLI shim(s) via FreeCLI SH-n\n", project.name);
            unreg.formattedWrite("$ErrorActionPreference = 'Stop'\n");
            foreach (s; shims)
            {
                unreg.formattedWrite(
                    "& (Join-Path $PSScriptRoot 'register-osh-shim.ps1') -Action Unregister -Command '%s' -Owner 'ibex' -Package '%s' -Scope %s\n",
                    escSq(s.command), escSq(project.id), scopeArg
                );
            }
            addBytes("uninstall-shim.ps1", cast(const(ubyte)[]) unreg.data);
        }

        write(outFile, zip.build());
        return "Wrote " ~ outFile;
    }
}

shared static this()
{
    registerBuiltin(new PortableZipPlugin());
}

unittest
{
    import std.file : rmdirRecurse, tempDir;
    auto tmp = buildPath(tempDir(), "ibex-zip-test");
    if (exists(tmp)) rmdirRecurse(tmp);
    mkdirRecurse(buildPath(tmp, "bin"));
    mkdirRecurse(buildPath(tmp, "assets"));
    scope (exit) if (exists(tmp)) rmdirRecurse(tmp);

    write(buildPath(tmp, "bin", "demo.exe"), "fake-exe");
    write(buildPath(tmp, "distribution.txt"), "keep-me");
    write(buildPath(tmp, "assets", "sample.zip"), "keep-zip-asset");

    InstallerProject p;
    p.rootDir = tmp;
    p.name = "DemoZip";
    p.id = "org.devcentr.demozip";
    p.version_ = "0.1.0";
    p.exe = "bin/demo.exe";
    p.addToPath = true;
    p.files = ["*"];

    auto plug = new PortableZipPlugin();
    auto outDir = buildPath(tmp, "dist");
    plug.build(p, outDir);
    auto archive = new ZipArchive(read(buildPath(outDir, "DemoZip-0.1.0.zip")));
    assert("bin/demo.exe" in archive.directory);
    assert("distribution.txt" in archive.directory);
    assert("assets/sample.zip" in archive.directory);
    assert("register-osh-shim.ps1" in archive.directory);
    assert("install-shim.ps1" in archive.directory);
    assert("uninstall-shim.ps1" in archive.directory);
}
