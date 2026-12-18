module easyinstaller.inplace_path;

import easyinstaller.paths : ensureConfigDirs, ledgerPath, configRoot;
import std.algorithm : canFind, filter, map;
import std.array : array, join, split;
import std.file : exists, readText, write;
import std.path : absolutePath, buildNormalizedPath, buildPath;
import std.string : strip, splitLines, toLower, replace;

struct LedgerEntry
{
    string path;
    string addedAt;
}

string[] loadLedger()
{
    ensureConfigDirs();
    auto p = ledgerPath();
    if (!exists(p))
        return [];
    return readText(p).splitLines.map!(l => l.strip).filter!(l => l.length > 0).array;
}

void saveLedger(string[] entries)
{
    ensureConfigDirs();
    write(ledgerPath(), entries.join("\n") ~ (entries.length ? "\n" : ""));
}

string normalizeDir(string dir)
{
    return buildNormalizedPath(absolutePath(dir));
}

version (Windows)
{
    import core.sys.windows.windows;
    import std.utf : toUTF16, toUTF16z, toUTF8;

    private enum uint REG_SZ_TYPE = 1;
    private enum uint REG_EXPAND_SZ_TYPE = 2;
    private enum uint WM_SETTINGCHANGE_MSG = 0x001A;
    private enum uint SMTO_ABORTIFHUNG_FLAG = 0x0002;
    private enum HWND HWND_BROADCAST_PTR = cast(HWND) 0xffff;

    private struct RawRegPath
    {
        string value;
        DWORD regType = REG_EXPAND_SZ_TYPE;
        bool existed;
    }

    private HKEY hiveFor(bool machineScope)
    {
        return machineScope ? HKEY_LOCAL_MACHINE : HKEY_CURRENT_USER;
    }

    private string subKeyFor(bool machineScope)
    {
        return machineScope
            ? `SYSTEM\CurrentControlSet\Control\Session Manager\Environment`
            : `Environment`;
    }

    /// Read raw Registry Path without expanding %VAR% tokens, preserving REG_EXPAND_SZ vs REG_SZ.
    private RawRegPath readRawRegistryPath(bool machineScope)
    {
        RawRegPath res;
        HKEY hKey;
        LONG rc = RegOpenKeyExW(hiveFor(machineScope), toUTF16z(subKeyFor(machineScope)), 0, KEY_READ, &hKey);
        if (rc != ERROR_SUCCESS)
            return res;
        scope (exit) RegCloseKey(hKey);

        DWORD type = REG_EXPAND_SZ_TYPE;
        DWORD bytes = 0;
        rc = RegQueryValueExW(hKey, toUTF16z("Path"), null, &type, null, &bytes);
        if (rc != ERROR_SUCCESS || bytes == 0)
            return res;

        auto buf = new wchar[(bytes / wchar.sizeof) + 2];
        DWORD readBytes = cast(DWORD)(buf.length * wchar.sizeof);
        rc = RegQueryValueExW(hKey, toUTF16z("Path"), null, &type, cast(ubyte*) buf.ptr, &readBytes);
        if (rc != ERROR_SUCCESS)
            return res;

        size_t chars = readBytes / wchar.sizeof;
        while (chars > 0 && buf[chars - 1] == 0)
            chars--;

        res.value = toUTF8(buf[0 .. chars]);
        res.regType = (type == REG_SZ_TYPE || type == REG_EXPAND_SZ_TYPE) ? type : REG_EXPAND_SZ_TYPE;
        res.existed = true;
        return res;
    }

    /// Write Registry Path in-place (never via setx), preserving REG_EXPAND_SZ and broadcasting WM_SETTINGCHANGE.
    private void writeRawRegistryPath(bool machineScope, string value, DWORD regType)
    {
        HKEY hKey;
        LONG rc = RegCreateKeyExW(
            hiveFor(machineScope),
            toUTF16z(subKeyFor(machineScope)),
            0,
            null,
            REG_OPTION_NON_VOLATILE,
            KEY_SET_VALUE,
            null,
            &hKey,
            null
        );
        if (rc != ERROR_SUCCESS)
            throw new Exception("Cannot open Registry Environment key for "
                ~ (machineScope ? "Machine" : "User") ~ " PATH (Win32 error " ~ toStringErr(rc) ~ ").");
        scope (exit) RegCloseKey(hKey);

        auto w = toUTF16(value) ~ cast(wchar) 0;
        DWORD bytes = cast(DWORD)(w.length * wchar.sizeof);
        DWORD targetType = (regType == REG_SZ_TYPE || regType == REG_EXPAND_SZ_TYPE)
            ? regType : REG_EXPAND_SZ_TYPE;
        rc = RegSetValueExW(hKey, toUTF16z("Path"), 0, targetType, cast(const(ubyte)*) w.ptr, bytes);
        if (rc != ERROR_SUCCESS)
            throw new Exception("Cannot write " ~ (machineScope ? "Machine" : "User")
                ~ " PATH to Registry (Win32 error " ~ toStringErr(rc) ~ ").");

        DWORD msgRes = 0;
        SendMessageTimeoutW(
            HWND_BROADCAST_PTR,
            WM_SETTINGCHANGE_MSG,
            0,
            cast(LPARAM) toUTF16z("Environment"),
            SMTO_ABORTIFHUNG_FLAG,
            5000,
            &msgRes
        );
    }

    private string toStringErr(LONG rc)
    {
        import std.conv : to;
        return to!string(rc);
    }

    private string expandEnvVars(string s)
    {
        if (s.length == 0)
            return "";
        auto wz = toUTF16z(s);
        DWORD needed = ExpandEnvironmentStringsW(wz, null, 0);
        if (needed == 0)
            return s;
        auto buf = new wchar[needed + 1];
        DWORD written = ExpandEnvironmentStringsW(wz, buf.ptr, cast(DWORD) buf.length);
        if (written == 0)
            return s;
        size_t len = written;
        while (len > 0 && buf[len - 1] == 0)
            len--;
        return toUTF8(buf[0 .. len]);
    }

    /// Normalize a Windows PATH entry (expands %VARS%, strips trailing backslash, lowercases).
    string canonicalPathEntry(string p)
    {
        auto s = p.strip;
        if (!s.length)
            return "";
        auto expanded = expandEnvVars(s).strip;
        auto norm = buildNormalizedPath(expanded);
        while (norm.length > 3 && (norm[$ - 1] == '\\' || norm[$ - 1] == '/'))
            norm = norm[0 .. $ - 1];
        return norm.toLower;
    }

    private string[] splitPath(string pathEnv)
    {
        return pathEnv.split(";").map!(s => s.strip).filter!(s => s.length > 0).array;
    }

    private bool pathEquals(string a, string b)
    {
        return canonicalPathEntry(a) == canonicalPathEntry(b);
    }

    /// Prefer compact unexpanded token when the Registry key is REG_EXPAND_SZ.
    private string preferredRegistryEntry(string absDir, bool machineScope, DWORD regType)
    {
        if (regType == REG_EXPAND_SZ_TYPE)
        {
            if (machineScope)
            {
                if (pathEquals(absDir, expandEnvVars(`%ProgramData%\osh\bin`)))
                    return `%ProgramData%\osh\bin`;
                if (pathEquals(absDir, expandEnvVars(`%ProgramData%\osh\bin\auto`)))
                    return `%ProgramData%\osh\bin\auto`;
            }
            else
            {
                if (pathEquals(absDir, expandEnvVars(`%USERPROFILE%\.local\bin`)))
                    return `%USERPROFILE%\.local\bin`;
                if (pathEquals(absDir, expandEnvVars(`%USERPROFILE%\.local\bin\auto`)))
                    return `%USERPROFILE%\.local\bin\auto`;
            }
        }
        return absDir;
    }

    /// Count how many times `dir` appears on User or Machine Registry PATH.
    size_t countDirOnPath(string dir, bool machineScope = false)
    {
        auto raw = readRawRegistryPath(machineScope);
        auto want = canonicalPathEntry(dir);
        size_t hits = 0;
        foreach (part; splitPath(raw.value))
        {
            if (canonicalPathEntry(part) == want)
                hits++;
        }
        return hits;
    }

    /// Return the 0-based index of `dir` on User or Machine Registry PATH, or -1 if absent.
    ptrdiff_t indexOfDirOnPath(string dir, bool machineScope = false)
    {
        auto raw = readRawRegistryPath(machineScope);
        auto want = canonicalPathEntry(dir);
        foreach (idx, part; splitPath(raw.value))
        {
            if (canonicalPathEntry(part) == want)
                return cast(ptrdiff_t) idx;
        }
        return -1;
    }

    /// Pure helper: promote `topEntries` to indices 0..N-1 of `existing`, removing any lower duplicates.
    string[] promoteEntriesToFront(string[] existing, string[] topEntries, string[] topCanonical)
    {
        string[] rest;
        foreach (p; existing)
        {
            auto c = canonicalPathEntry(p);
            if (!topCanonical.canFind(c))
                rest ~= p;
        }
        return topEntries ~ rest;
    }

    /// Ensure `dirs` (for example `[<shim-dir>, <shim-dir>\auto]`) are present at the
    /// HIGHEST priority (indices 0..N-1) of User or Machine Registry PATH, deduplicated
    /// and preserving REG_EXPAND_SZ (SH-1, SH-17).
    string ensureDirsAtTopOfPath(string[] dirs, bool machineScope = false)
    {
        import std.file : mkdirRecurse;
        string[] absDirs;
        foreach (d; dirs)
        {
            auto abs = normalizeDir(d);
            if (!exists(abs))
                mkdirRecurse(abs);
            absDirs ~= abs;
        }

        auto raw = readRawRegistryPath(machineScope);
        auto parts = splitPath(raw.value);

        string[] preferred;
        string[] topCanon;
        foreach (abs; absDirs)
        {
            preferred ~= preferredRegistryEntry(abs, machineScope, raw.regType);
            topCanon ~= canonicalPathEntry(abs);
        }

        bool alreadyTop = (parts.length >= absDirs.length);
        if (alreadyTop)
        {
            foreach (i, c; topCanon)
            {
                if (canonicalPathEntry(parts[i]) != c)
                {
                    alreadyTop = false;
                    break;
                }
            }
            if (alreadyTop)
            {
                // Also verify no duplicates linger later in PATH
                foreach (p; parts[absDirs.length .. $])
                {
                    if (topCanon.canFind(canonicalPathEntry(p)))
                    {
                        alreadyTop = false;
                        break;
                    }
                }
            }
        }

        if (alreadyTop)
            return "Already at top of " ~ (machineScope ? "machine" : "user") ~ " PATH: " ~ preferred.join(";");

        // Build explicit detection diagnostic for unprioritized / duplicated shim paths
        ptrdiff_t baseIdx = -1;
        ptrdiff_t autoIdx = -1;
        size_t baseCount = 0;
        size_t autoCount = 0;
        foreach (i, p; parts)
        {
            auto c = canonicalPathEntry(p);
            if (topCanon.length > 0 && c == topCanon[0])
            {
                if (baseIdx == -1) baseIdx = cast(ptrdiff_t) i;
                baseCount++;
            }
            if (topCanon.length > 1 && c == topCanon[1])
            {
                if (autoIdx == -1) autoIdx = cast(ptrdiff_t) i;
                autoCount++;
            }
        }
        bool wasPresentUnprioritized = (baseCount > 0 || autoCount > 0);

        auto updated = promoteEntriesToFront(parts, preferred, topCanon);
        writeRawRegistryPath(machineScope, updated.join(";"), raw.regType);
        import std.format : format;
        if (wasPresentUnprioritized)
        {
            return format("Detected unprioritized %s shim PATH (base idx=%d count=%d, auto idx=%d count=%d); corrected to indices 0 and 1: %s\nOpen a new terminal for the change to take effect.",
                machineScope ? "machine" : "user", baseIdx, baseCount, autoIdx, autoCount, preferred.join(";"));
        }
        return "Placed at top of " ~ (machineScope ? "machine" : "user") ~ " PATH (in-place): " ~ preferred.join(";")
            ~ "\nOpen a new terminal for the change to take effect.";
    }

    /// Ensure `dir` is present on User or Machine Registry PATH without duplicating or clobbering REG_EXPAND_SZ.
    string ensureDirOnPath(string dir, bool machineScope = false)
    {
        auto abs = normalizeDir(dir);
        if (!exists(abs))
            throw new Exception("Directory does not exist: " ~ abs);

        auto raw = readRawRegistryPath(machineScope);
        auto parts = splitPath(raw.value);
        foreach (p; parts)
        {
            if (pathEquals(p, abs))
                return "Already on " ~ (machineScope ? "machine" : "user") ~ " PATH: " ~ abs;
        }
        auto entry = preferredRegistryEntry(abs, machineScope, raw.regType);
        parts ~= entry;
        writeRawRegistryPath(machineScope, parts.join(";"), raw.regType);
        return "Added to " ~ (machineScope ? "machine" : "user") ~ " PATH (in-place): " ~ entry
            ~ "\nOpen a new terminal for the change to take effect.";
    }

    /// Remove `dir` from User or Machine Registry PATH without clobbering REG_EXPAND_SZ.
    string removeDirFromPath(string dir, bool machineScope = false)
    {
        auto abs = normalizeDir(dir);
        auto raw = readRawRegistryPath(machineScope);
        auto parts = splitPath(raw.value);
        string[] kept;
        foreach (p; parts)
        {
            if (!pathEquals(p, abs))
                kept ~= p;
        }
        if (kept.length != parts.length)
            writeRawRegistryPath(machineScope, kept.join(";"), raw.regType);
        return "Removed from " ~ (machineScope ? "machine" : "user") ~ " PATH: " ~ abs;
    }
}
else
{
    import std.process : environment;

    size_t countDirOnPath(string dir, bool machineScope = false)
    {
        auto want = normalizeDir(dir);
        auto pathEnv = environment.get("PATH", "");
        size_t hits = 0;
        foreach (part; pathEnv.split(":"))
        {
            auto s = part.strip;
            if (s.length && normalizeDir(s) == want)
                hits++;
        }
        return hits;
    }

    ptrdiff_t indexOfDirOnPath(string dir, bool machineScope = false)
    {
        auto want = normalizeDir(dir);
        auto pathEnv = environment.get("PATH", "");
        foreach (idx, part; pathEnv.split(":"))
        {
            auto s = part.strip;
            if (s.length && normalizeDir(s) == want)
                return cast(ptrdiff_t) idx;
        }
        return -1;
    }

    string ensureDirsAtTopOfPath(string[] dirs, bool machineScope = false)
    {
        import std.file : mkdirRecurse;
        string[] absDirs;
        foreach (d; dirs)
        {
            auto abs = normalizeDir(d);
            if (!exists(abs))
                mkdirRecurse(abs);
            absDirs ~= abs;
        }
        auto existing = loadLedger();
        string[] rest;
        foreach (e; existing)
        {
            if (!absDirs.canFind(e))
                rest ~= e;
        }
        auto combined = absDirs ~ rest;
        writeUnixSnippet(combined);
        saveLedger(combined);
        return "Registered top-of-PATH entries: " ~ absDirs.join(":")
            ~ "\nAdd to your shell rc:  source \"" ~ pathSnippetFile() ~ "\"";
    }

    string ensureDirOnPath(string dir, bool machineScope = false)
    {
        auto abs = normalizeDir(dir);
        if (!exists(abs))
            throw new Exception("Directory does not exist: " ~ abs);
        auto existing = loadLedger();
        if (existing.canFind(abs))
            return "Already registered: " ~ abs;
        writeUnixSnippet(existing ~ abs);
        return "Registered PATH entry: " ~ abs
            ~ "\nAdd to your shell rc:  source \"" ~ pathSnippetFile() ~ "\"";
    }
}

private string pathSnippetFile()
{
    return buildPath(configRoot(), "path-snippet.sh");
}

private void writeUnixSnippet(string[] paths)
{
    ensureConfigDirs();
    string body = "# managed by ibex\n";
    foreach_reverse (p; paths)
    {
        auto esc = p.replace(`\`, `\\`).replace(`"`, `\"`).replace(`$`, `\$`);
        body ~= "export PATH=\"" ~ esc ~ ":$PATH\"\n";
    }
    write(pathSnippetFile(), body);
}

string addInPlace(string dir)
{
    auto abs = normalizeDir(dir);
    if (!exists(abs))
        throw new Exception("Directory does not exist: " ~ abs);

    version (Windows)
    {
        auto msg = ensureDirOnPath(abs, false);
        auto entries = loadLedger();
        if (!entries.canFind(abs))
        {
            entries ~= abs;
            saveLedger(entries);
        }
        return msg;
    }
    else
    {
        auto existing = loadLedger();
        if (existing.canFind(abs))
            return "Already registered: " ~ abs;
        writeUnixSnippet(existing ~ abs);
        existing ~= abs;
        saveLedger(existing);
        return "Registered in-place PATH entry: " ~ abs
            ~ "\nAdd to your shell rc:  source \"" ~ pathSnippetFile() ~ "\"";
    }
}

string removeInPlace(string dir)
{
    auto abs = normalizeDir(dir);

    version (Windows)
    {
        removeDirFromPath(abs, false);
        auto entries = loadLedger().filter!(p => !pathEquals(p, abs)).array;
        saveLedger(entries);
    }
    else
    {
        auto entries = loadLedger().filter!(p => p != abs && normalizeDir(p) != abs).array;
        writeUnixSnippet(entries);
        saveLedger(entries);
    }
    return "Removed from PATH ledger (and user PATH where applicable): " ~ abs;
}

string listInPlace()
{
    auto entries = loadLedger();
    if (!entries.length)
        return "(no in-place PATH entries)";
    return entries.join("\n");
}

version (Windows) unittest
{
    assert(canonicalPathEntry(`C:\Users\demo\.local\bin\`) == canonicalPathEntry(`C:\Users\demo\.local\bin`));
    assert(canonicalPathEntry(`c:/users/demo/.local/bin`) == canonicalPathEntry(`C:\Users\demo\.local\bin`));

    auto promoted = promoteEntriesToFront(
        [`C:\Tools`, `C:\Users\demo\.local\bin`, `C:\Other`, `C:\Users\demo\.local\bin\auto\`],
        [`%USERPROFILE%\.local\bin`, `%USERPROFILE%\.local\bin\auto`],
        [canonicalPathEntry(`C:\Users\demo\.local\bin`), canonicalPathEntry(`C:\Users\demo\.local\bin\auto`)]
    );
    assert(promoted.length == 4);
    assert(promoted[0] == `%USERPROFILE%\.local\bin`);
    assert(promoted[1] == `%USERPROFILE%\.local\bin\auto`);
    assert(promoted[2] == `C:\Tools`);
    assert(promoted[3] == `C:\Other`);
}
