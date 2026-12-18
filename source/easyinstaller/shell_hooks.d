module easyinstaller.shell_hooks;

import std.file : thisExePath, exists, mkdirRecurse, write, copy, remove;
import std.path : buildPath, dirName;
import std.process : Config, execute;
import std.string : replace, strip;
import std.conv : to;

string installShell()
{
    version (Windows)
        return installWindowsShell();
    else version (OSX)
        return installMacShell();
    else
        return installLinuxShell();
}

string uninstallShell()
{
    version (Windows)
        return uninstallWindowsShell();
    else version (OSX)
        return "Remove Ibex Quick Actions from ~/Library/Services if you added them.";
    else
        return uninstallLinuxShell();
}

version (Windows)
{
    import core.sys.windows.windows;
    import std.utf : toUTF16z, toUTF8;

    private string regQuote(string s)
    {
        return s.replace(`"`, `\"`);
    }

    private string cascadeRoot(string classKey)
    {
        return `HKCU\Software\Classes\` ~ classKey ~ `\shell\Ibex`;
    }

    private string legacyCascadeRoot(string classKey)
    {
        return `HKCU\Software\Classes\` ~ classKey ~ `\shell\EasyInstaller`;
    }

    private string installClassicWindows()
    {
        auto exe = thisExePath();
        string[] errors;
        foreach (ck; [`Directory`, `Directory\Background`])
        {
            auto root = cascadeRoot(ck);
            void runReg(string[] args)
            {
                auto r = execute(["reg.exe"] ~ args, null, Config.suppressConsole);
                if (r.status != 0)
                    errors ~= r.output;
            }
            runReg(["add", root, "/v", "MUIVerb", "/d", "Ibex", "/f"]);
            runReg(["add", root, "/v", "SubCommands", "/d", "", "/f"]);
            runReg(["add", root, "/v", "Icon", "/d", exe, "/f"]);

            auto ip = root ~ `\shell\01inplace`;
            runReg(["add", ip, "/ve", "/d", "Install in-place (add to PATH)", "/f"]);
            runReg(["add", ip ~ `\command`, "/ve", "/d", `"` ~ exe ~ `" inplace-path add "%V"`, "/f"]);

            auto np = root ~ `\shell\02newproj`;
            runReg(["add", np, "/ve", "/d", "New Installer Project", "/f"]);
            runReg(["add", np ~ `\command`, "/ve", "/d", `"` ~ exe ~ `" new-project "%V"`, "/f"]);

            auto ci = root ~ `\shell\03emitci`;
            runReg(["add", ci, "/ve", "/d", "New Installer CI pipeline", "/f"]);
            runReg(["add", ci ~ `\command`, "/ve", "/d", `"` ~ exe ~ `" new-project "%V" --intent=ci-pipeline --runner=github-actions`, "/f"]);
        }

        execute(["reg.exe", "add", `HKCU\Software\Classes\.ibex`, "/ve", "/d", "Ibex.Project", "/f"], null, Config.suppressConsole);
        execute(["reg.exe", "add", `HKCU\Software\Classes\Ibex.Project`, "/ve", "/d", "Ibex Installer Project", "/f"], null, Config.suppressConsole);
        auto shellNew = `HKCU\Software\Classes\.ibex\ShellNew`;
        execute(["reg.exe", "add", shellNew, "/v", "NullFile", "/d", "", "/f"], null, Config.suppressConsole);
        execute(["reg.exe", "add", `HKCU\Software\Classes\Ibex.Project\shell\open\command`, "/ve", "/d", `"` ~ exe ~ `" new-project "%1"`, "/f"], null, Config.suppressConsole);

        if (errors.length)
            return "Classic menu installed with warnings.";
        return "Classic Explorer menu + New-menu type fallback installed (current user).";
    }

    private bool isWin11OrNewer()
    {
        HKEY hKey;
        LONG rc = RegOpenKeyExW(
            HKEY_LOCAL_MACHINE,
            toUTF16z(`SOFTWARE\Microsoft\Windows NT\CurrentVersion`),
            0,
            KEY_READ,
            &hKey
        );
        if (rc != ERROR_SUCCESS)
            return false;
        scope (exit) RegCloseKey(hKey);

        DWORD type = 0;
        DWORD bytes = 0;
        rc = RegQueryValueExW(hKey, toUTF16z("CurrentBuildNumber"), null, &type, null, &bytes);
        if (rc != ERROR_SUCCESS || bytes == 0)
            return false;

        auto buf = new wchar[(bytes / wchar.sizeof) + 2];
        DWORD readBytes = cast(DWORD)(buf.length * wchar.sizeof);
        rc = RegQueryValueExW(hKey, toUTF16z("CurrentBuildNumber"), null, &type, cast(ubyte*) buf.ptr, &readBytes);
        if (rc != ERROR_SUCCESS)
            return false;

        size_t chars = readBytes / wchar.sizeof;
        while (chars > 0 && buf[chars - 1] == 0)
            chars--;
        try
            return to!int(toUTF8(buf[0 .. chars]).strip) >= 22000;
        catch (Exception)
            return false;
    }

    private string tryModernSparse()
    {
        auto exeDir = dirName(thisExePath());
        string man = buildPath(exeDir, "shell", "sparse-package", "AppxManifest.xml");
        string dll = buildPath(exeDir, "shell", "explorer_command", "build", "EasyInstallerExplorerCommand.dll");
        if (!exists(man))
            man = buildPath(exeDir, "..", "shell", "sparse-package", "AppxManifest.xml");
        if (!exists(dll))
            dll = buildPath(exeDir, "..", "shell", "explorer_command", "build", "EasyInstallerExplorerCommand.dll");
        if (!exists(man) || !exists(dll))
            return "";
        auto staging = buildPath(exeDir, "shell-staging");
        mkdirRecurse(staging);
        mkdirRecurse(buildPath(staging, "Assets"));
        copy(dll, buildPath(staging, "EasyInstallerExplorerCommand.dll"));
        copy(man, buildPath(staging, "AppxManifest.xml"));
        copy(thisExePath(), buildPath(staging, "ibex.exe"));
        auto logoSrc = buildPath(dirName(man), "Assets", "StoreLogo.png");
        if (exists(logoSrc))
            copy(logoSrc, buildPath(staging, "Assets", "StoreLogo.png"));
        auto manifestSq = buildPath(staging, "AppxManifest.xml").replace("'", "''");
        auto r = execute([
            "powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden",
            "-Command", "Add-AppxPackage -Register '" ~ manifestSq ~ "'"
        ], null, Config.suppressConsole);
        if (r.status != 0)
            return "";
        return "Modern Win11 Explorer menu registered (sparse package).";
    }

    private string installWindowsShell()
    {
        if (isWin11OrNewer())
        {
            auto modern = tryModernSparse();
            if (modern.length)
                return modern;
            return "Modern sparse package unavailable (build shell DLL / Developer Mode). "
                ~ "Falling back to classic.\n" ~ installClassicWindows();
        }
        return installClassicWindows();
    }

    private string uninstallWindowsShell()
    {
        execute([
            "powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden",
            "-Command", "Get-AppxPackage -Name 'DevCentr.Ibex.Shell' -ErrorAction SilentlyContinue | Remove-AppxPackage -ErrorAction SilentlyContinue"
        ], null, Config.suppressConsole);
        execute([
            "powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden",
            "-Command", "Get-AppxPackage -Name 'DevCentr.EasyInstaller.Shell' -ErrorAction SilentlyContinue | Remove-AppxPackage -ErrorAction SilentlyContinue"
        ], null, Config.suppressConsole);
        foreach (ck; [`Directory`, `Directory\Background`])
        {
            execute(["reg.exe", "delete", cascadeRoot(ck), "/f"], null, Config.suppressConsole);
            execute(["reg.exe", "delete", legacyCascadeRoot(ck), "/f"], null, Config.suppressConsole);
        }
        execute(["reg.exe", "delete", `HKCU\Software\Classes\.ibex`, "/f"], null, Config.suppressConsole);
        execute(["reg.exe", "delete", `HKCU\Software\Classes\Ibex.Project`, "/f"], null, Config.suppressConsole);
        execute(["reg.exe", "delete", `HKCU\Software\Classes\.easyinstaller`, "/f"], null, Config.suppressConsole);
        execute(["reg.exe", "delete", `HKCU\Software\Classes\EasyInstaller.Project`, "/f"], null, Config.suppressConsole);
        return "Shell integration removed (best effort).";
    }
}
else version (OSX)
{
    private string installMacShell()
    {
        import std.path : expandTilde;
        auto services = expandTilde("~/Library/Services");
        mkdirRecurse(services);
        auto readme = buildPath(services, "Ibex-README.txt");
        write(readme, "Create a Quick Action in Automator:\n"
            ~ "1. Workflow receives folders in Finder\n"
            ~ "2. Run Shell Script: \"" ~ thisExePath() ~ "\" inplace-path add \"$@\"\n"
            ~ "Save as 'Ibex: Install in-place (add to PATH)'.\n");
        return "Wrote Finder Quick Action instructions to " ~ readme;
    }
}
else
{
    private string installLinuxShell()
    {
        import std.path : expandTilde;
        auto exe = thisExePath();
        auto actions = expandTilde("~/.local/share/file-manager/actions");
        mkdirRecurse(actions);
        void writeDesktop(string name, string label, string modeArgs)
        {
            write(buildPath(actions, name),
                "[Desktop Entry]\nType=Action\nName=" ~ label ~ "\n"
                ~ "Profiles=on_folder;\n\n[X-Action-Profile on_folder]\n"
                ~ "MimeTypes=inode/directory;\n"
                ~ "Exec=" ~ exe ~ " " ~ modeArgs ~ " %f\n");
        }
        writeDesktop("ibex-inplace.desktop",
            "Ibex: Install in-place (add to PATH)", "inplace-path add");
        writeDesktop("ibex-new.desktop",
            "Ibex: New Installer Project", "new-project");
        writeDesktop("ibex-emit-ci.desktop",
            "Ibex: New Installer CI pipeline", "new-project --intent=ci-pipeline --runner=github-actions");

        auto nemo = expandTilde("~/.local/share/nemo/actions");
        mkdirRecurse(nemo);
        write(buildPath(nemo, "ibex-inplace.nemo_action"),
            "[Nemo Action]\nName=Ibex: Install in-place (add to PATH)\n"
            ~ "Exec=" ~ exe ~ " inplace-path add %F\nSelection=s\nExtensions=dir;\n");
        write(buildPath(nemo, "ibex-emit-ci.nemo_action"),
            "[Nemo Action]\nName=Ibex: New Installer CI pipeline\n"
            ~ "Exec=" ~ exe ~ " new-project %F --intent=ci-pipeline --runner=github-actions\n"
            ~ "Selection=s\nExtensions=dir;\n");

        return "Linux file-manager actions installed under ~/.local/share/file-manager/actions.";
    }

    private string uninstallLinuxShell()
    {
        import std.path : expandTilde;
        string[] files = [
            expandTilde("~/.local/share/file-manager/actions/ibex-inplace.desktop"),
            expandTilde("~/.local/share/file-manager/actions/ibex-new.desktop"),
            expandTilde("~/.local/share/file-manager/actions/ibex-emit-ci.desktop"),
            expandTilde("~/.local/share/nemo/actions/ibex-inplace.nemo_action"),
            expandTilde("~/.local/share/nemo/actions/ibex-emit-ci.nemo_action"),
            // transitional cleanup
            expandTilde("~/.local/share/file-manager/actions/easy-installer-inplace.desktop"),
            expandTilde("~/.local/share/file-manager/actions/easy-installer-new.desktop"),
            expandTilde("~/.local/share/file-manager/actions/easy-installer-emit-ci.desktop"),
            expandTilde("~/.local/share/nemo/actions/easy-installer-inplace.nemo_action"),
            expandTilde("~/.local/share/nemo/actions/easy-installer-emit-ci.nemo_action"),
        ];
        foreach (f; files)
            if (exists(f))
                remove(f);
        return "Linux file-manager actions removed.";
    }
}
