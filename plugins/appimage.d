module easyinstaller.plugins.appimage;

import easyinstaller.plugin;
import easyinstaller.project : InstallerProject, extra;
import std.algorithm : canFind;
import std.file : copy, dirEntries, exists, isDir, isFile, mkdirRecurse, SpanMode, write;
import std.path : baseName, buildPath, dirName, relativePath;
import std.process : Config, execute;
import std.string : replace, startsWith;

final class AppImagePlugin : InstallerPlugin
{
    string id() { return "appimage"; }
    string displayName() { return "AppImage"; }
    string[] targets() { return ["linux"]; }
    bool canBuild() { return which("appimagetool").length > 0; }
    string detectTool() { return which("appimagetool"); }
    string guiName() { return "appimagetool"; }
    string guiInstallUrl() { return "https://github.com/AppImage/appimagetool"; }
    string guiDetectHint() { return "Install appimagetool on PATH"; }
    string detectGui() { return ""; }
    string installPlaybook() { return "install-appimagetool.cmk"; }
    ExtraField[] extrasSchema()
    {
        return [
            ExtraField("categories", "string", "Utility;", "Desktop Categories"),
            ExtraField("icon", "string", "", "Desktop Icon name (defaults to project name)"),
        ];
    }
    string designerSource(const ref InstallerProject project, string outDir)
    {
        return buildPath(outDir, project.name ~ ".AppDir", project.name ~ ".desktop");
    }

    string emitSources(const ref InstallerProject project, string outDir)
    {
        if (!exists(outDir))
            mkdirRecurse(outDir);
        auto dir = buildPath(outDir, project.name ~ ".AppDir");
        auto usrBin = buildPath(dir, "usr", "bin");
        mkdirRecurse(usrBin);

        void copyPayloadFile(string absPath)
        {
            if (!exists(absPath) || !isFile(absPath))
                return;
            auto rel = relativePath(absPath, project.rootDir).replace(`\`, "/");
            if (rel == "dist" || rel.startsWith("dist/") || rel == ".git" || rel.startsWith(".git/")
                || rel == "installer.kdl" || rel == "ci-runner.sdl")
                return;
            auto dest = buildPath(usrBin, rel);
            mkdirRecurse(dirName(dest));
            copy(absPath, dest);
        }

        void walkPayloadDir(string d)
        {
            foreach (e; dirEntries(d, SpanMode.shallow))
            {
                auto nm = baseName(e.name);
                if (nm == "." || nm == ".." || nm == "dist" || nm == ".git")
                    continue;
                if (e.isDir)
                    walkPayloadDir(e.name);
                else
                    copyPayloadFile(e.name);
            }
        }

        if (project.files.canFind("*"))
        {
            if (exists(project.rootDir) && isDir(project.rootDir))
                walkPayloadDir(project.rootDir);
        }
        else
        {
            foreach (f; project.files)
            {
                auto abs = buildPath(project.rootDir, f);
                if (exists(abs) && isDir(abs))
                    walkPayloadDir(abs);
                else
                    copyPayloadFile(abs);
            }
        }

        auto exeRel = project.exe.length ? project.exe.replace(`\`, "/") : project.name;
        auto exeDest = buildPath(usrBin, exeRel);
        if (project.exe.length)
        {
            auto srcExe = buildPath(project.rootDir, project.exe);
            if (exists(srcExe) && isFile(srcExe) && !exists(exeDest))
            {
                mkdirRecurse(dirName(exeDest));
                copy(srcExe, exeDest);
            }
        }
        auto categories = extra(project, "categories", "Utility;");
        auto iconName = extra(project, "icon", project.name);
        auto appRun = buildPath(dir, "AppRun");
        write(appRun, "#!/bin/sh\nexec \"$(dirname \"$0\")/usr/bin/"
            ~ exeRel ~ "\" \"$@\"\n");
        version (Posix)
        {
            import core.sys.posix.sys.stat : chmod;
            import std.string : toStringz;
            chmod(toStringz(appRun), octal!755);
            if (exists(exeDest))
                chmod(toStringz(exeDest), octal!755);
        }
        write(buildPath(dir, project.name ~ ".desktop"),
            "[Desktop Entry]\nName=" ~ project.name ~ "\nExec=" ~ baseName(exeRel)
            ~ "\nIcon=" ~ iconName ~ "\nType=Application\nCategories=" ~ categories ~ "\n");
        return "Wrote AppDir skeleton at " ~ dir;
    }

    string build(const ref InstallerProject project, string outDir)
    {
        auto msg = emitSources(project, outDir);
        auto tool = detectTool();
        if (!tool.length)
            throw new Exception(msg ~ "\nappimagetool not found — " ~ guiDetectHint());
        auto dir = buildPath(outDir, project.name ~ ".AppDir");
        auto outFile = buildPath(outDir, project.name ~ "-" ~ project.version_ ~ ".AppImage");
        auto r = execute([tool, dir, outFile], null, Config.suppressConsole);
        if (r.status != 0)
            throw new Exception(msg ~ "\nappimagetool failed:\n" ~ r.output);
        return msg ~ "\n" ~ r.output;
    }
}

version (Posix)
{
    import std.conv : octal;
}

shared static this()
{
    registerBuiltin(new AppImagePlugin());
}
