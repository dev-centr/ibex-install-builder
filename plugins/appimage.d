module easyinstaller.plugins.appimage;

import easyinstaller.plugin;
import easyinstaller.project : InstallerProject, extra;
import std.file : copy, exists, isFile, mkdirRecurse, write;
import std.path : baseName, buildPath;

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
        auto binName = project.exe.length ? baseName(project.exe) : project.name;
        if (project.exe.length)
        {
            auto srcExe = buildPath(project.rootDir, project.exe);
            if (exists(srcExe) && isFile(srcExe))
                copy(srcExe, buildPath(usrBin, binName));
        }
        auto categories = extra(project, "categories", "Utility;");
        auto appRun = buildPath(dir, "AppRun");
        write(appRun, "#!/bin/sh\nexec \"$(dirname \"$0\")/usr/bin/"
            ~ binName ~ "\" \"$@\"\n");
        version (Posix)
        {
            import core.sys.posix.sys.stat : chmod;
            import std.string : toStringz;
            chmod(toStringz(appRun), octal!755);
        }
        write(buildPath(dir, project.name ~ ".desktop"),
            "[Desktop Entry]\nName=" ~ project.name ~ "\nExec=" ~ binName
            ~ "\nType=Application\nCategories=" ~ categories ~ "\n");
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
        import std.process : executeShell;
        auto r = executeShell(`"` ~ tool ~ `" "` ~ dir ~ `" "` ~ outFile ~ `"`);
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
