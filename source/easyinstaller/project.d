module easyinstaller.project;

import std.algorithm : canFind, filter, map, sort;
import std.array : array, join, split;
import std.conv : to;
import std.file : exists, mkdirRecurse, readText, write;
import std.path : absolutePath, baseName, buildPath, dirName, stripExtension;
import std.string : strip, splitLines, startsWith, indexOf, replace, toLower;

/// Explicit CLI shim entry declared in `installer.kdl` (`shims { ... }`).
struct CliShimSpec
{
    string command; /// Canonical command name (SH-7), e.g. "rundock"
    string target;  /// Relative path inside install dir, e.g. "engine/rundock.exe" (defaults to `<command>.exe` or `project.exe`)
}

/// Declarative runtime update metadata declared in `installer.kdl` (`updates { ... }`).
struct UpdateConfig
{
    string channel = "stable";
    string repo;           /// GitHub `owner/repo` slug
    string[] feeds;        /// Ordered primary feed URLs (`feed "..."`)
    string[] mirrors;      /// Secondary/marketing mirror URLs (`mirror "..."`)
    string wingetId;       /// `winget-id "..."`
    string homebrewCask;   /// `homebrew-cask "..."`
    string msStoreUrl;     /// `ms-store-url "..."`
    string policy;         /// Optional default policy (`auto` | `notify_only` | `disabled`)

    bool configured() const @safe pure nothrow
    {
        return repo.length > 0 || feeds.length > 0 || mirrors.length > 0
            || wingetId.length > 0 || homebrewCask.length > 0 || msStoreUrl.length > 0;
    }
}

/// Declarative command hook run after install or before uninstall (`post-install { run ... }` / `pre-uninstall { run ... }`).
struct HookCommand
{
    string exe;          /// Relative path inside install dir, e.g. "pathman.exe"
    string args;         /// Command arguments; `{instdir}` expands to the install directory
    bool skipIfSilent;   /// Skip when installer runs silently (`/S` / `/SILENT`)
    bool noWait;         /// Launch asynchronously without waiting for exit
}

/// Optional selectable installer component (`components { component "<id>" { ... } }`).
struct OptionalComponent
{
    string id;
    string title;
    string description;
    bool defaultSelected;
    string silentFlag;       /// e.g. "/WITH_GROK_BOT_CLI"; auto-derived when empty
    string[] files;
    bool filesOptional;      /// skip missing files cleanly on slim builds
    HookCommand[] postInstall;
}

/// Derive a default silent CLI flag such as `/WITH_GROK_BOT_CLI` from a component id.
string defaultComponentSilentFlag(string id) pure @safe
{
    char[] outBuf;
    foreach (char c; id.strip)
    {
        if (c >= 'a' && c <= 'z')
            outBuf ~= cast(char)(c - 'a' + 'A');
        else if ((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'))
            outBuf ~= c;
        else if (c == '-' || c == '_' || c == '.' || c == ' ')
            outBuf ~= '_';
    }
    return "/WITH_" ~ (outBuf.length ? outBuf.idup : "COMPONENT");
}

/// Installer project model (serialized as installer.kdl).
struct InstallerProject
{
    string name = "MyApp";
    string version_ = "1.0.0";
    string id = "com.example.myapp";
    string publisher = "Example";
    string description = "";
    string plugin = "portable-zip";
    string[] files; /// relative or absolute paths to include
    string exe; /// primary executable (optional)
    bool addToPath; /// expose CLI on PATH (uses SH-n shim by default unless pathMode == "legacy-path")
    string pathMode = "shim"; /// "shim" (SH-15 default), "legacy-path", or "none"
    string shimScope = "user"; /// "user" (%USERPROFILE%\.local\bin) or "machine" (%ProgramData%\osh\bin)
    CliShimSpec[] shims; /// explicit CLI shims; if empty and addToPath && pathMode=="shim", derived from exe/name
    HookCommand[] postInstall; /// declarative commands run after files and shims are installed
    HookCommand[] preUninstall; /// declarative commands run before shims and files are removed
    OptionalComponent[] components; /// optional selectable installer components
    string appKind; /// "gui", "cli", or "" (not declared); decides `start-menu-shortcut auto`
    string startMenuShortcut = "auto"; /// "auto" (shortcut only when app-kind is gui), "true", or "false"
    UpdateConfig updates; /// declarative update feeds and channel ownership (`updates { ... }`)
    string[string] extras; /// plugin-owned overlay (installer.kdl extras {})
    string rootDir; /// directory containing installer.kdl
}

/// Resolve the effective list of CLI shims an installer should register (SH-15 default).
CliShimSpec[] effectiveShims(const ref InstallerProject p)
{
    auto mode = p.pathMode.length ? p.pathMode.toLower : "shim";
    if (mode == "none" || mode == "legacy-path")
        return [];
    if (p.shims.length > 0)
    {
        CliShimSpec[] resolved;
        foreach (s; p.shims)
        {
            CliShimSpec c = s;
            if (!c.target.length)
                c.target = p.exe.length ? p.exe : (c.command ~ ".exe");
            resolved ~= c;
        }
        return resolved;
    }
    if (!p.addToPath)
        return [];

    string target = p.exe.length ? p.exe : (p.name ~ ".exe");
    string cmd = canonicalCmdFromExe(p.exe.length ? p.exe : p.name);
    return [CliShimSpec(cmd, target)];
}

/// Whether raw private-directory PATH mutation should be emitted (explicit SH-15 legacy escape hatch only).
bool useLegacyRawPath(const ref InstallerProject p)
{
    return p.addToPath && p.pathMode.toLower == "legacy-path";
}

private string canonicalCmdFromExe(string exeOrName)
{
    auto b = baseName(exeOrName.strip);
    auto low = b.toLower;
    if (low.endsWith(".exe") || low.endsWith(".cmd") || low.endsWith(".bat"))
        return b[0 .. $ - 4];
    return b;
}

private bool endsWith(string s, string suffix) pure @safe
{
    return s.length >= suffix.length && s[$ - suffix.length .. $] == suffix;
}

/// Normalize `start-menu-shortcut`: true/yes/1 -> "true", false/no/0 -> "false", anything else -> "auto".
string normalizeStartMenuShortcut(string v) pure @safe
{
    auto l = v.strip.toLower;
    if (l == "true" || l == "yes" || l == "1")
        return "true";
    if (l == "false" || l == "no" || l == "0")
        return "false";
    return "auto";
}

/// Normalize `app-kind`: "gui" or "cli"; anything else (including empty) -> "" (not declared).
string normalizeAppKind(string v) pure @safe
{
    auto l = v.strip.toLower;
    if (l == "gui" || l == "cli")
        return l;
    return "";
}

/// PE subsystem of the project `exe` (2 = Windows GUI, 3 = console), or 0 when `exe` is empty,
/// missing, or not a PE file. Used only for the build-time app-kind consistency warning.
ushort exePeSubsystem(const ref InstallerProject p)
{
    if (!p.exe.length)
        return 0;
    auto path = buildPath(p.rootDir, p.exe);
    if (!exists(path))
        return 0;
    try
    {
        import std.stdio : File;
        auto f = File(path, "rb");
        ubyte[64] dos;
        if (f.rawRead(dos[]).length < 64 || dos[0] != 'M' || dos[1] != 'Z')
            return 0;
        uint pe = dos[0x3c] | (dos[0x3d] << 8) | (dos[0x3e] << 16) | (cast(uint) dos[0x3f] << 24);
        f.seek(pe);
        ubyte[26 + 68] head; // PE signature (4) + COFF header (20) + optional header up to Subsystem (offset 68, 2 bytes)
        if (f.rawRead(head[]).length < head.length)
            return 0;
        if (head[0] != 'P' || head[1] != 'E' || head[2] != 0 || head[3] != 0)
            return 0;
        return cast(ushort)(head[24 + 68] | (head[24 + 69] << 8));
    }
    catch (Exception)
        return 0;
}

/// Whether an installer should create a Start menu shortcut for this project.
/// `start-menu-shortcut true` always (when `exe` is set), `false` never, `auto` only when
/// `app-kind gui` is declared. The executable itself is never inspected to decide.
bool wantsStartMenuShortcut(const ref InstallerProject p)
{
    if (!p.exe.length)
        return false;
    auto mode = normalizeStartMenuShortcut(p.startMenuShortcut);
    if (mode == "true")
        return true;
    if (mode == "false")
        return false;
    return normalizeAppKind(p.appKind) == "gui";
}

/// Build-time warnings about the Start menu shortcut decision: `auto` with no `app-kind`, or an
/// `app-kind` that contradicts the staged Windows executable. Warnings never change the decision.
string[] startMenuShortcutWarnings(const ref InstallerProject p)
{
    string[] w;
    if (!p.exe.length)
        return w;
    auto kind = normalizeAppKind(p.appKind);
    auto mode = normalizeStartMenuShortcut(p.startMenuShortcut);
    if (!kind.length && mode == "auto")
        w ~= "installer.kdl sets no app-kind, so start-menu-shortcut auto creates no Start menu shortcut. Set app-kind gui (shortcut) or app-kind cli (none).";
    auto subsystem = exePeSubsystem(p);
    if (kind == "gui" && subsystem == 3)
        w ~= "app-kind is gui, but " ~ p.exe ~ " is a console (CLI) executable.";
    else if (kind == "cli" && subsystem == 2)
        w ~= "app-kind is cli, but " ~ p.exe ~ " is a Windows GUI executable.";
    return w;
}

string extra(const ref InstallerProject p, string key, string fallback = "")
{
    auto e = key in p.extras;
    if (e is null || !(*e).length)
        return fallback;
    return *e;
}

bool extraFlag(const ref InstallerProject p, string key, bool fallback = false)
{
    auto s = extra(p, key, "");
    if (!s.length)
        return fallback;
    auto l = s.toLower;
    if (l == "true" || l == "yes" || l == "1")
        return true;
    if (l == "false" || l == "no" || l == "0")
        return false;
    return fallback;
}

string projectFilePath(string dir)
{
    return buildPath(dir, "installer.kdl");
}

InstallerProject defaultProject(string dir, string plugin = "portable-zip")
{
    InstallerProject p;
    p.rootDir = absolutePath(dir);
    p.name = baseName(p.rootDir);
    p.id = "local." ~ p.name;
    p.plugin = plugin.length ? plugin : "portable-zip";
    p.pathMode = "shim";
    p.shimScope = "user";
    p.files = ["*"];
    return p;
}

private string escapeKdlStr(string s) pure @safe
{
    return s.replace(`\`, `\\`).replace(`"`, `\"`).replace("\n", `\n`).replace("\r", `\r`).replace("\t", `\t`);
}

string toKdl(const ref InstallerProject p)
{
    string[] lines;
    lines ~= `installer {`;
    lines ~= `    name "` ~ escapeKdlStr(p.name) ~ `"`;
    lines ~= `    version "` ~ escapeKdlStr(p.version_) ~ `"`;
    lines ~= `    id "` ~ escapeKdlStr(p.id) ~ `"`;
    lines ~= `    publisher "` ~ escapeKdlStr(p.publisher) ~ `"`;
    lines ~= `    description "` ~ escapeKdlStr(p.description) ~ `"`;
    lines ~= `    plugin "` ~ escapeKdlStr(p.plugin) ~ `"`;
    if (p.exe.length)
        lines ~= `    exe "` ~ escapeKdlStr(p.exe) ~ `"`;
    lines ~= `    add-to-path ` ~ (p.addToPath ? "true" : "false");
    if (normalizeAppKind(p.appKind).length)
        lines ~= `    app-kind ` ~ normalizeAppKind(p.appKind);
    if (p.startMenuShortcut.length && p.startMenuShortcut != "auto")
        lines ~= `    start-menu-shortcut ` ~ p.startMenuShortcut;
    lines ~= `    path-mode "` ~ escapeKdlStr(p.pathMode.length ? p.pathMode : "shim") ~ `"`;
    if (p.shimScope.length && p.shimScope != "user")
        lines ~= `    shim-scope "` ~ escapeKdlStr(p.shimScope) ~ `"`;
    if (p.shims.length)
    {
        lines ~= `    shims {`;
        foreach (s; p.shims)
        {
            if (s.target.length)
                lines ~= `        shim "` ~ escapeKdlStr(s.command) ~ `" target="` ~ escapeKdlStr(s.target) ~ `"`;
            else
                lines ~= `        shim "` ~ escapeKdlStr(s.command) ~ `"`;
        }
        lines ~= `    }`;
    }
    void appendHooks(string sectionName, const(HookCommand)[] hooks)
    {
        if (!hooks.length)
            return;
        lines ~= `    ` ~ sectionName ~ ` {`;
        foreach (h; hooks)
        {
            string ln = `        run "` ~ escapeKdlStr(h.exe) ~ `"`;
            if (h.args.length)
                ln ~= ` args="` ~ escapeKdlStr(h.args) ~ `"`;
            if (h.skipIfSilent)
                ln ~= ` skip-if-silent=true`;
            if (h.noWait)
                ln ~= ` no-wait=true`;
            lines ~= ln;
        }
        lines ~= `    }`;
    }
    appendHooks("post-install", p.postInstall);
    appendHooks("pre-uninstall", p.preUninstall);
    if (p.updates.configured)
    {
        lines ~= `    updates {`;
        auto ch = p.updates.channel.length ? p.updates.channel : "stable";
        lines ~= `        channel "` ~ escapeKdlStr(ch) ~ `"`;
        if (p.updates.repo.length)
            lines ~= `        repo "` ~ escapeKdlStr(p.updates.repo) ~ `"`;
        foreach (f; p.updates.feeds)
            if (f.length)
                lines ~= `        feed "` ~ escapeKdlStr(f) ~ `"`;
        foreach (m; p.updates.mirrors)
            if (m.length)
                lines ~= `        mirror "` ~ escapeKdlStr(m) ~ `"`;
        if (p.updates.wingetId.length)
            lines ~= `        winget-id "` ~ escapeKdlStr(p.updates.wingetId) ~ `"`;
        if (p.updates.homebrewCask.length)
            lines ~= `        homebrew-cask "` ~ escapeKdlStr(p.updates.homebrewCask) ~ `"`;
        if (p.updates.msStoreUrl.length)
            lines ~= `        ms-store-url "` ~ escapeKdlStr(p.updates.msStoreUrl) ~ `"`;
        if (p.updates.policy.length)
            lines ~= `        policy "` ~ escapeKdlStr(p.updates.policy) ~ `"`;
        lines ~= `    }`;
    }
    if (p.extras.length)
    {
        lines ~= `    extras {`;
        foreach (k; p.extras.keys.sort)
            lines ~= `        ` ~ k ~ ` "` ~ escapeKdlStr(p.extras[k]) ~ `"`;
        lines ~= `    }`;
    }
    lines ~= `    files {`;
    foreach (f; p.files)
        lines ~= `        file "` ~ escapeKdlStr(f) ~ `"`;
    lines ~= `    }`;
    if (p.components.length)
    {
        lines ~= `    components {`;
        foreach (c; p.components)
        {
            lines ~= `        component "` ~ escapeKdlStr(c.id) ~ `" {`;
            if (c.title.length)
                lines ~= `            title "` ~ escapeKdlStr(c.title) ~ `"`;
            if (c.description.length)
                lines ~= `            description "` ~ escapeKdlStr(c.description) ~ `"`;
            lines ~= `            default ` ~ (c.defaultSelected ? "true" : "false");
            if (c.silentFlag.length)
                lines ~= `            silent-flag "` ~ escapeKdlStr(c.silentFlag) ~ `"`;
            if (c.filesOptional)
                lines ~= `            files-optional true`;
            if (c.files.length)
            {
                lines ~= `            files {`;
                foreach (f; c.files)
                    lines ~= `                file "` ~ escapeKdlStr(f) ~ `"`;
                lines ~= `            }`;
            }
            if (c.postInstall.length)
            {
                lines ~= `            post-install {`;
                foreach (h; c.postInstall)
                {
                    string ln = `                run "` ~ escapeKdlStr(h.exe) ~ `"`;
                    if (h.args.length)
                        ln ~= ` args="` ~ escapeKdlStr(h.args) ~ `"`;
                    if (h.skipIfSilent)
                        ln ~= ` skip-if-silent=true`;
                    if (h.noWait)
                        ln ~= ` no-wait=true`;
                    lines ~= ln;
                }
                lines ~= `            }`;
            }
            lines ~= `        }`;
        }
        lines ~= `    }`;
    }
    lines ~= `}`;
    lines ~= ``;
    return lines.join("\n");
}

private bool isSectionHeader(string line, string sectionName) pure @safe
{
    return line == sectionName ~ " {" ||
        (line.startsWith(sectionName) && line.endsWith("{") && line[sectionName.length] == ' ');
}

private string stripInlineComment(string s) pure @safe
{
    bool inQuotes = false;
    bool esc = false;
    for (size_t i = 0; i < s.length; i++)
    {
        char c = s[i];
        if (esc)
        {
            esc = false;
        }
        else if (inQuotes)
        {
            if (c == '\\') esc = true;
            else if (c == '"') inQuotes = false;
        }
        else
        {
            if (c == '"') inQuotes = true;
            else if (c == '/' && i + 1 < s.length && s[i + 1] == '/')
                return s[0 .. i].strip;
        }
    }
    return s;
}

InstallerProject parseKdl(string text, string rootDir)
{
    if (text.length >= 3 && text[0] == '\xEF' && text[1] == '\xBB' && text[2] == '\xBF')
        text = text[3 .. $];
    InstallerProject p = defaultProject(rootDir);
    p.files = [];
    string section;
    string compSubSection;
    bool inComponent;
    OptionalComponent curComp;
    foreach (raw; text.splitLines)
    {
        auto line = stripInlineComment(raw.strip);
        if (!line.length || line.startsWith("//") || line.startsWith("#"))
            continue;
        if (section == "components")
        {
            if (inComponent)
            {
                if (compSubSection.length)
                {
                    if (line == "}" || line == "};")
                    {
                        compSubSection = "";
                        continue;
                    }
                    if (compSubSection == "files")
                    {
                        auto v = extractQuoted(line);
                        if (v.length)
                            curComp.files ~= v;
                    }
                    else if (compSubSection == "post-install" && line.startsWith("run "))
                    {
                        HookCommand h;
                        h.exe = extractQuoted(line["run ".length .. $]);
                        h.args = extractNamedAttr(line, "args");
                        auto sis = extractNamedAttr(line, "skip-if-silent").toLower;
                        h.skipIfSilent = (sis == "true" || sis == "1" || sis == "yes");
                        auto nw = extractNamedAttr(line, "no-wait").toLower;
                        h.noWait = (nw == "true" || nw == "1" || nw == "yes");
                        if (h.exe.length)
                            curComp.postInstall ~= h;
                    }
                    continue;
                }
                if (isSectionHeader(line, "files"))
                {
                    compSubSection = "files";
                    continue;
                }
                if (isSectionHeader(line, "post-install"))
                {
                    compSubSection = "post-install";
                    continue;
                }
                if (line == "}" || line == "};")
                {
                    p.components ~= curComp;
                    curComp = OptionalComponent.init;
                    inComponent = false;
                    continue;
                }
                if (line.startsWith("title "))
                    curComp.title = extractQuoted(line["title ".length .. $]);
                else if (line.startsWith("description "))
                    curComp.description = extractQuoted(line["description ".length .. $]);
                else if (line.startsWith("default "))
                {
                    auto dval = extractQuoted(line["default ".length .. $]).toLower;
                    curComp.defaultSelected = (dval == "true" || dval == "1" || dval == "yes");
                }
                else if (line.startsWith("silent-flag "))
                    curComp.silentFlag = extractQuoted(line["silent-flag ".length .. $]);
                else if (line.startsWith("files-optional "))
                {
                    auto fval = extractQuoted(line["files-optional ".length .. $]).toLower;
                    curComp.filesOptional = (fval == "true" || fval == "1" || fval == "yes");
                }
                continue;
            }
            if (line.startsWith("component ") && line.indexOf('{') >= 0)
            {
                curComp = OptionalComponent.init;
                curComp.id = extractQuoted(line["component ".length .. $]);
                inComponent = true;
                compSubSection = "";
                continue;
            }
            if (line == "}" || line == "};")
            {
                section = "";
                continue;
            }
            continue;
        }
        if (isSectionHeader(line, "components"))
        {
            section = "components";
            continue;
        }
        if (isSectionHeader(line, "extras"))
        {
            section = "extras";
            continue;
        }
        if (isSectionHeader(line, "files"))
        {
            section = "files";
            continue;
        }
        if (isSectionHeader(line, "shims"))
        {
            section = "shims";
            continue;
        }
        if (isSectionHeader(line, "post-install"))
        {
            section = "post-install";
            continue;
        }
        if (isSectionHeader(line, "pre-uninstall"))
        {
            section = "pre-uninstall";
            continue;
        }
        if (isSectionHeader(line, "updates"))
        {
            section = "updates";
            continue;
        }
        if (line == "}" || line == "};")
        {
            if (section.length)
                section = "";
            continue;
        }
        if (section == "updates")
        {
            if (line.startsWith("channel "))
                p.updates.channel = extractQuoted(line["channel ".length .. $]);
            else if (line.startsWith("repo "))
                p.updates.repo = extractQuoted(line["repo ".length .. $]);
            else if (line.startsWith("feed "))
            {
                auto v = extractQuoted(line["feed ".length .. $]);
                if (v.length) p.updates.feeds ~= v;
            }
            else if (line.startsWith("mirror "))
            {
                auto v = extractQuoted(line["mirror ".length .. $]);
                if (v.length) p.updates.mirrors ~= v;
            }
            else if (line.startsWith("winget-id "))
                p.updates.wingetId = extractQuoted(line["winget-id ".length .. $]);
            else if (line.startsWith("homebrew-cask "))
                p.updates.homebrewCask = extractQuoted(line["homebrew-cask ".length .. $]);
            else if (line.startsWith("ms-store-url "))
                p.updates.msStoreUrl = extractQuoted(line["ms-store-url ".length .. $]);
            else if (line.startsWith("policy "))
                p.updates.policy = extractQuoted(line["policy ".length .. $]);
            continue;
        }
        if (section == "extras")
        {
            ptrdiff_t sp = -1;
            foreach (idx, char c; line)
            {
                if (c == ' ' || c == '\t')
                {
                    sp = cast(ptrdiff_t) idx;
                    break;
                }
            }
            if (sp > 0)
            {
                auto key = line[0 .. sp].strip;
                auto val = extractQuoted(line[sp + 1 .. $]);
                if (key.length)
                    p.extras[key] = val;
            }
            continue;
        }
        if (section == "files")
        {
            auto v = extractQuoted(line);
            if (v.length)
                p.files ~= v;
            continue;
        }
        if (section == "shims")
        {
            auto cmd = extractQuoted(line);
            auto target = extractNamedAttr(line, "target");
            if (cmd.length)
                p.shims ~= CliShimSpec(cmd, target);
            continue;
        }
        if (section == "post-install" || section == "pre-uninstall")
        {
            if (line.startsWith("run "))
            {
                HookCommand h;
                h.exe = extractQuoted(line["run ".length .. $]);
                h.args = extractNamedAttr(line, "args");
                auto sis = extractNamedAttr(line, "skip-if-silent").toLower;
                h.skipIfSilent = (sis == "true" || sis == "1" || sis == "yes");
                auto nw = extractNamedAttr(line, "no-wait").toLower;
                h.noWait = (nw == "true" || nw == "1" || nw == "yes");
                if (h.exe.length)
                {
                    if (section == "post-install")
                        p.postInstall ~= h;
                    else
                        p.preUninstall ~= h;
                }
            }
            continue;
        }
        if (line.startsWith("name "))
            p.name = extractQuoted(line["name ".length .. $]);
        else if (line.startsWith("version "))
            p.version_ = extractQuoted(line["version ".length .. $]);
        else if (line.startsWith("id "))
            p.id = extractQuoted(line["id ".length .. $]);
        else if (line.startsWith("publisher "))
            p.publisher = extractQuoted(line["publisher ".length .. $]);
        else if (line.startsWith("description "))
            p.description = extractQuoted(line["description ".length .. $]);
        else if (line.startsWith("plugin "))
            p.plugin = extractQuoted(line["plugin ".length .. $]);
        else if (line.startsWith("exe "))
            p.exe = extractQuoted(line["exe ".length .. $]);
        else if (line.startsWith("add-to-path "))
            p.addToPath = extractQuoted(line["add-to-path ".length .. $]).toLower == "true";
        else if (line.startsWith("path-mode "))
            p.pathMode = extractQuoted(line["path-mode ".length .. $]).toLower;
        else if (line.startsWith("shim-scope "))
            p.shimScope = extractQuoted(line["shim-scope ".length .. $]).toLower;
        else if (line.startsWith("app-kind "))
            p.appKind = normalizeAppKind(extractQuoted(line["app-kind ".length .. $]));
        else if (line.startsWith("start-menu-shortcut "))
            p.startMenuShortcut = normalizeStartMenuShortcut(extractQuoted(line["start-menu-shortcut ".length .. $]));
    }
    p.rootDir = absolutePath(rootDir);
    if (!p.files.length)
        p.files = ["*"];
    if (!p.pathMode.length)
        p.pathMode = "shim";
    if (!p.shimScope.length)
        p.shimScope = "user";
    return p;
}

/// Extract and unescape the first KDL quoted string (or bare token) from `segment`.
string extractQuoted(string segment) pure @safe
{
    auto s = segment.strip;
    auto i = s.indexOf('"');
    if (i < 0)
    {
        auto parts = s.split(" ");
        return parts.length ? parts[$ - 1].strip : "";
    }
    char[] outBuf;
    bool esc = false;
    for (size_t idx = cast(size_t)(i + 1); idx < s.length; idx++)
    {
        char c = s[idx];
        if (esc)
        {
            if (c == 'n') outBuf ~= '\n';
            else if (c == 'r') outBuf ~= '\r';
            else if (c == 't') outBuf ~= '\t';
            else outBuf ~= c;
            esc = false;
        }
        else if (c == '\\')
            esc = true;
        else if (c == '"')
            break;
        else
            outBuf ~= c;
    }
    return outBuf.idup;
}

private string extractNamedAttr(string line, string attrName) pure @safe
{
    auto needle = attrName ~ "=";
    size_t pos = 0;
    while (pos < line.length)
    {
        auto rel = line[pos .. $].indexOf(needle);
        if (rel < 0)
            return "";
        auto idx = pos + cast(size_t) rel;
        if (idx == 0 || line[idx - 1] == ' ' || line[idx - 1] == '\t')
        {
            auto valSeg = line[idx + needle.length .. $].strip;
            if (valSeg.length && valSeg[0] == '"')
                return extractQuoted(valSeg);
            // Bare attribute token (e.g. skip-if-silent=true no-wait=true): stop at whitespace.
            size_t end = 0;
            while (end < valSeg.length && valSeg[end] != ' ' && valSeg[end] != '\t')
                end++;
            return valSeg[0 .. end];
        }
        pos = idx + 1;
    }
    return "";
}

InstallerProject loadProject(string dirOrFile)
{
    import std.file : isDir, isFile;
    string dir = dirOrFile;
    string file = projectFilePath(dir);
    if (exists(dirOrFile) && isFile(dirOrFile))
    {
        file = dirOrFile;
        dir = dirName(dirOrFile);
    }
    if (!exists(file))
        throw new Exception("No installer.kdl at " ~ file);
    return parseKdl(readText(file), dir);
}

void saveProject(const ref InstallerProject p)
{
    auto dir = p.rootDir;
    if (!exists(dir))
        mkdirRecurse(dir);
    write(projectFilePath(dir), toKdl(p));
}

/// Emit standalone runtime `update-config.kdl` loaded by `app-essentials` next to the installed executable.
string toUpdateConfigKdl(const ref InstallerProject p, string versionOverride = "")
{
    auto ver = versionOverride.length ? versionOverride : p.version_;
    auto ch = p.updates.channel.length ? p.updates.channel : "stable";
    string[] lines;
    lines ~= `update-config {`;
    lines ~= `    app-id "` ~ escapeKdlStr(p.id) ~ `"`;
    lines ~= `    app-name "` ~ escapeKdlStr(p.name) ~ `"`;
    lines ~= `    version "` ~ escapeKdlStr(ver) ~ `"`;
    lines ~= `    channel "` ~ escapeKdlStr(ch) ~ `"`;
    if (p.updates.repo.length)
        lines ~= `    repo "` ~ escapeKdlStr(p.updates.repo) ~ `"`;
    foreach (f; p.updates.feeds)
        if (f.length)
            lines ~= `    feed "` ~ escapeKdlStr(f) ~ `"`;
    foreach (m; p.updates.mirrors)
        if (m.length)
            lines ~= `    mirror "` ~ escapeKdlStr(m) ~ `"`;
    if (p.updates.wingetId.length)
        lines ~= `    winget-id "` ~ escapeKdlStr(p.updates.wingetId) ~ `"`;
    if (p.updates.homebrewCask.length)
        lines ~= `    homebrew-cask "` ~ escapeKdlStr(p.updates.homebrewCask) ~ `"`;
    if (p.updates.msStoreUrl.length)
        lines ~= `    ms-store-url "` ~ escapeKdlStr(p.updates.msStoreUrl) ~ `"`;
    if (p.updates.policy.length)
        lines ~= `    policy "` ~ escapeKdlStr(p.updates.policy) ~ `"`;
    lines ~= `}`;
    lines ~= ``;
    return lines.join("\n");
}

/// Write runtime `update-config.kdl` to `outPath` (creating parent dirs). Returns `outPath`.
string writeUpdateConfigFile(const ref InstallerProject p, string outPath, string versionOverride = "")
{
    auto parent = dirName(outPath);
    if (parent.length && !exists(parent))
        mkdirRecurse(parent);
    write(outPath, toUpdateConfigKdl(p, versionOverride));
    return outPath;
}

/// True if `files` already includes an entry ending with `targetName`.
bool filesIncludeName(const(string)[] files, string targetName) pure @safe
{
    auto lower = targetName.toLower;
    foreach (f; files)
        if (baseName(f).toLower == lower)
            return true;
    return false;
}

string createNewProject(string dir, string plugin, string intent = "package", string runner = "github-actions")
{
    auto p = defaultProject(dir, plugin);
    saveProject(p);
    auto contractPath = buildPath(dir, "contract.kdl");
    if (!exists(contractPath))
    {
        import easyinstaller.contract : contractFileText;
        write(contractPath, contractFileText(p.id, p.version_, 1));
    }
    auto readme = buildPath(dir, "INSTALLER.adoc");
    if (!exists(readme))
    {
        if (intent == "ci-pipeline")
        {
            write(readme, "= Installer project (CI pipeline)\n\n"
                ~ "This scaffold is meant for CI. Edit `installer.kdl` and `ci-runner.sdl`, then:\n\n"
                ~ "[source,bash]\n----\nibex emit-ci .\n----\n\n"
                ~ "Local package build is optional:\n\n"
                ~ "[source,bash]\n----\nibex build .\n----\n");
        }
        else
        {
            write(readme, "= Installer project\n\n"
                ~ "Edit `installer.kdl`, then run:\n\n"
                ~ "[source,bash]\n----\nibex build .\n----\n");
        }
    }
    if (intent == "ci-pipeline")
    {
        import easyinstaller.ci_profile : defaultCiProfile, saveCiProfile;
        import easyinstaller.ci_emit : emitCi;
        auto ci = defaultCiProfile(dir, runner, plugin);
        saveCiProfile(ci);
        emitCi(dir, ci);
    }
    return projectFilePath(dir);
}

unittest
{
    auto kdl = `installer {
  name "Demo"
  plugin "inno"
  exe "bin\\demo.exe"
  add-to-path true
  extras {
    compression "zip"
    solid false
  }
  shims {
    shim "demo" target="bin\\demo.exe"
  }
  files {
    file "bin\\demo.exe"
  }
}`;
    auto p = parseKdl(kdl, ".");
    assert(p.name == "Demo");
    assert(p.plugin == "inno");
    assert(p.exe == `bin\demo.exe`);
    assert(p.addToPath);
    assert(p.pathMode == "shim");
    assert(!useLegacyRawPath(p));
    assert(p.shims.length == 1 && p.shims[0].command == "demo" && p.shims[0].target == `bin\demo.exe`);
    assert(p.extras["compression"] == "zip");
    assert(p.extras["solid"] == "false");
    assert(!extraFlag(p, "solid", true));
    assert(p.files == [`bin\demo.exe`]);
    auto round = parseKdl(toKdl(p), ".");
    assert(round.exe == `bin\demo.exe`);
    assert(round.files == [`bin\demo.exe`]);
    assert(round.shims.length == 1 && round.shims[0].target == `bin\demo.exe`);
    assert(round.extras["compression"] == "zip");

    // Default SH-15 shim derivation from add-to-path + exe
    InstallerProject autoShim;
    autoShim.name = "Rundock";
    autoShim.exe = "engine/rundock.exe";
    autoShim.addToPath = true;
    auto eff = effectiveShims(autoShim);
    assert(eff.length == 1 && eff[0].command == "rundock" && eff[0].target == "engine/rundock.exe");

    // Explicit legacy escape hatch disables SH-15 shim and enables raw PATH
    autoShim.pathMode = "legacy-path";
    assert(effectiveShims(autoShim).length == 0);
    assert(useLegacyRawPath(autoShim));
}

unittest
{
    auto base = "installer {\n  name `\"`Demo`\"`\n  exe `\"`demo.exe`\"`\n";
    assert(parseKdl(base ~ "}\n", ".").startMenuShortcut == "auto");
    assert(parseKdl(base ~ "  start-menu-shortcut false\n}\n", ".").startMenuShortcut == "false");
    assert(parseKdl(base ~ "  start-menu-shortcut true\n}\n", ".").startMenuShortcut == "true");
    assert(parseKdl(base ~ "  start-menu-shortcut auto\n}\n", ".").startMenuShortcut == "auto");
    InstallerProject w;
    w.name = "Demo";
    w.startMenuShortcut = "false";
    assert(parseKdl(toKdl(w), ".").startMenuShortcut == "false");

    // app-kind: gui, cli, or not declared
    assert(parseKdl(base ~ "}\n", ".").appKind == "");
    assert(parseKdl(base ~ "  app-kind gui\n}\n", ".").appKind == "gui");
    assert(parseKdl(base ~ "  app-kind \"cli\"\n}\n", ".").appKind == "cli");
    assert(parseKdl(base ~ "  app-kind bogus\n}\n", ".").appKind == "");
    w.appKind = "gui";
    assert(parseKdl(toKdl(w), ".").appKind == "gui");

    // auto follows app-kind; the exe is never inspected for the decision
    InstallerProject s;
    s.exe = "demo.exe";
    assert(!wantsStartMenuShortcut(s));
    assert(startMenuShortcutWarnings(s).length == 1);
    s.appKind = "gui";
    assert(wantsStartMenuShortcut(s));
    assert(startMenuShortcutWarnings(s).length == 0);
    s.appKind = "cli";
    assert(!wantsStartMenuShortcut(s));
    s.startMenuShortcut = "true";
    assert(wantsStartMenuShortcut(s));
    s.appKind = "gui";
    s.startMenuShortcut = "false";
    assert(!wantsStartMenuShortcut(s));
    s.exe = "";
    s.startMenuShortcut = "true";
    assert(!wantsStartMenuShortcut(s));

    // BOM, inline comments, description mentioning "extras {", tab-separated extras
    auto tricky = "\xEF\xBB\xBFinstaller {\n"
        ~ "  name \"Tricky\"\n"
        ~ "  description \"Supports extras { block } cleanly\"\n"
        ~ "  app-kind gui // desktop app\n"
        ~ "  extras {\n"
        ~ "    compressor\t\"lzma\"\n"
        ~ "  }\n"
        ~ "  shims {\n"
        ~ "    shim \"tricky\" my-target=\"ignored\" target=\"bin/tricky.exe\"\n"
        ~ "  }\n"
        ~ "}\n";
    auto tp = parseKdl(tricky, ".");
    assert(tp.name == "Tricky");
    assert(tp.description == "Supports extras { block } cleanly");
    assert(tp.appKind == "gui");
    assert(tp.extras["compressor"] == "lzma");
    assert(tp.shims.length == 1 && tp.shims[0].target == "bin/tricky.exe");
}

unittest
{
    auto kdl = `installer {
  name "DevCentr Vibrato"
  version "0.3.2"
  id "org.devcentr.Vibrato"
  app-kind "gui"
  exe "Vibrato.exe"
  updates {
    channel "stable"
    repo "dev-centr/vibrato"
    feed "https://github.com/dev-centr/vibrato/releases/latest/download/latest.json"
    mirror "https://devcentr.org/updates/vibrato/latest.json"
    winget-id "DevCentr.Vibrato"
    homebrew-cask "vibrato"
    ms-store-url "ms-windows-store://pdp/?ProductId=TEST"
    policy "auto"
  }
  files {
    file "Vibrato.exe"
  }
}`;
    auto p = parseKdl(kdl, ".");
    assert(p.updates.configured);
    assert(p.updates.channel == "stable");
    assert(p.updates.repo == "dev-centr/vibrato");
    assert(p.updates.feeds == ["https://github.com/dev-centr/vibrato/releases/latest/download/latest.json"]);
    assert(p.updates.mirrors == ["https://devcentr.org/updates/vibrato/latest.json"]);
    assert(p.updates.wingetId == "DevCentr.Vibrato");
    assert(p.updates.homebrewCask == "vibrato");
    assert(p.updates.msStoreUrl == "ms-windows-store://pdp/?ProductId=TEST");
    assert(p.updates.policy == "auto");

    auto round = parseKdl(toKdl(p), ".");
    assert(round.updates.configured);
    assert(round.updates.repo == p.updates.repo);
    assert(round.updates.feeds == p.updates.feeds);
    assert(round.updates.mirrors == p.updates.mirrors);
    assert(round.updates.wingetId == p.updates.wingetId);

    auto uc = toUpdateConfigKdl(p, "0.3.3");
    assert(uc.canFind("update-config {"));
    assert(uc.canFind(`app-id "org.devcentr.Vibrato"`));
    assert(uc.canFind(`version "0.3.3"`));
    assert(uc.canFind(`repo "dev-centr/vibrato"`));
    assert(uc.canFind(`feed "https://github.com/dev-centr/vibrato/releases/latest/download/latest.json"`));
    assert(uc.canFind(`mirror "https://devcentr.org/updates/vibrato/latest.json"`));
    assert(uc.canFind(`winget-id "DevCentr.Vibrato"`));
    assert(filesIncludeName(["dist/payload/update-config.kdl"], "update-config.kdl"));
    assert(!filesIncludeName(["dist/payload/Vibrato.exe"], "update-config.kdl"));
}

unittest
{
    auto kdl = `installer {
  name "Pathman GUI"
  version "0.4.0"
  id "DevCentr.PathmanGui"
  exe "pathman-gui.exe"
  post-install {
    run "pathman.exe" args="extend sync --scope=user --stub=\"{instdir}\\osh-shim.exe\""
    run "pathman-gui.exe" skip-if-silent=true no-wait=true
  }
  pre-uninstall {
    run "pathman.exe" args="where-patch uninstall"
  }
  files {
    file "pathman-gui.exe"
  }
}`;
    auto p = parseKdl(kdl, ".");
    assert(p.postInstall.length == 2);
    assert(p.postInstall[0].exe == "pathman.exe");
    assert(p.postInstall[0].args == `extend sync --scope=user --stub="{instdir}\osh-shim.exe"`);
    assert(!p.postInstall[0].skipIfSilent && !p.postInstall[0].noWait);
    assert(p.postInstall[1].exe == "pathman-gui.exe");
    assert(p.postInstall[1].skipIfSilent && p.postInstall[1].noWait);
    assert(p.preUninstall.length == 1);
    assert(p.preUninstall[0].exe == "pathman.exe");
    assert(p.preUninstall[0].args == "where-patch uninstall");

    auto round = parseKdl(toKdl(p), ".");
    assert(round.postInstall.length == 2);
    assert(round.postInstall[0].args == p.postInstall[0].args);
    assert(round.postInstall[1].skipIfSilent && round.postInstall[1].noWait);
    assert(round.preUninstall.length == 1);
    assert(round.preUninstall[0].args == "where-patch uninstall");
}

unittest
{
    auto kdl = `installer {
  name "agent-bus"
  version "0.5.1"
  id "DevCentr.AgentBus"
  exe "agent-bus.exe"
  files {
    file "agent-bus.exe"
  }
  components {
    component "grok-bot-cli" {
      title "Grok Bot CLI fallback"
      description "Optional offline CLI bundle."
      default false
      silent-flag "/WITH_GROK_BOT_CLI"
      files-optional true
      files {
        file "vendor/grok-bot-cli.tgz"
      }
      post-install {
        run "agent-bus.exe" args="deps install grok-bot-cli --offline-bundle \"{instdir}\\vendor\\grok-bot-cli.tgz\""
      }
    }
  }
}`;
    auto p = parseKdl(kdl, ".");
    assert(p.components.length == 1);
    assert(p.components[0].id == "grok-bot-cli");
    assert(p.components[0].title == "Grok Bot CLI fallback");
    assert(!p.components[0].defaultSelected);
    assert(p.components[0].silentFlag == "/WITH_GROK_BOT_CLI");
    assert(p.components[0].filesOptional);
    assert(p.components[0].files == ["vendor/grok-bot-cli.tgz"]);
    assert(p.components[0].postInstall.length == 1);
    assert(defaultComponentSilentFlag("grok-bot-cli") == "/WITH_GROK_BOT_CLI");

    auto round = parseKdl(toKdl(p), ".");
    assert(round.components.length == 1);
    assert(round.components[0].id == p.components[0].id);
    assert(round.components[0].silentFlag == p.components[0].silentFlag);
    assert(round.components[0].filesOptional);
    assert(round.components[0].files == p.components[0].files);
    assert(round.components[0].postInstall.length == 1);
}
