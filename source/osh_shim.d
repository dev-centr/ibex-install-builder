/// FreeCLI CLI Shims (SH-3, SH-8, SH-9, SH-10) reference immutable static PE dispatcher.
///
/// Deploy this exact signed binary (hardlinked or copied) as `<shim-dir>/<command>.exe`
/// alongside `<shim-dir>/<command>.shim.kdl`.
/// It launches the real target directly via CreateProcessW so sibling DLLs resolve natively,
/// preserves caller CWD / stdin / stdout / stderr / TTY / raw arguments, binds a Win32 Job Object
/// (via CREATE_SUSPENDED + AssignProcessToJobObject + ResumeThread) for clean Ctrl+C / termination
/// propagation, and exits with the child's exact exit code.
module osh_shim;

import std.file : exists, readText;
import std.path : dirName, setExtension;
import std.stdio : stderr;
import std.string : strip, startsWith, lineSplitter;

version (Windows)
{
    import core.sys.windows.windows;
    import std.utf : toUTF16z, toUTF8;

    private extern (Windows) BOOL ctrlHandler(DWORD ctrlType) nothrow @nogc
    {
        // Let the child console process handle CTRL_C_EVENT / CTRL_BREAK_EVENT directly;
        // do not terminate the shim prematurely or print a batch prompt.
        if (ctrlType == CTRL_C_EVENT || ctrlType == CTRL_BREAK_EVENT)
            return TRUE;
        return FALSE;
    }

    private string getSelfPath()
    {
        wchar[32768] buf;
        DWORD len = GetModuleFileNameW(null, buf.ptr, cast(DWORD) buf.length);
        if (len == 0)
            return "";
        return toUTF8(buf[0 .. len]);
    }

    private string extractRawTailArgs()
    {
        const(wchar)* raw = GetCommandLineW();
        if (raw is null)
            return "";
        size_t n = 0;
        while (raw[n] != 0)
            n++;
        string cmdLine = toUTF8(raw[0 .. n]);

        // Skip argv[0] (either quoted "..." or unquoted up to whitespace)
        size_t i = 0;
        while (i < cmdLine.length && (cmdLine[i] == ' ' || cmdLine[i] == '\t'))
            i++;
        if (i < cmdLine.length && cmdLine[i] == '"')
        {
            i++;
            while (i < cmdLine.length && cmdLine[i] != '"')
                i++;
            if (i < cmdLine.length && cmdLine[i] == '"')
                i++;
        }
        else
        {
            while (i < cmdLine.length && cmdLine[i] != ' ' && cmdLine[i] != '\t')
                i++;
        }
        while (i < cmdLine.length && (cmdLine[i] == ' ' || cmdLine[i] == '\t'))
            i++;
        return i < cmdLine.length ? cmdLine[i .. $] : "";
    }
}

struct ShimTargetSpec
{
    string target;
    string prefixArgs;
    string workingDir = "inherit";
}

/// Minimal zero-dependency parser for the canonical KDL v1 `.shim.kdl` manifest.
ShimTargetSpec parseShimKdl(string text) pure @safe
{
    if (text.length >= 3 && text[0] == '\xEF' && text[1] == '\xBB' && text[2] == '\xBF')
        text = text[3 .. $];
    ShimTargetSpec spec;
    foreach (rawLine; text.lineSplitter)
    {
        string line = rawLine.strip();
        if (line.length == 0 || line.startsWith("//") || line.startsWith("#"))
            continue;
        if (line.startsWith("target "))
        {
            spec.target = extractQuotedValue(line["target ".length .. $]);
        }
        else if (line.startsWith("args "))
        {
            spec.prefixArgs = extractArgsValues(line["args ".length .. $]);
        }
        else if (line.startsWith("working-dir "))
        {
            spec.workingDir = extractQuotedValue(line["working-dir ".length .. $]);
        }
    }
    return spec;
}

private string extractQuotedValue(string raw) pure @safe
{
    string s = raw.strip();
    if (s.length < 2 || s[0] != '"')
        return s;
    char[] outBuf;
    bool esc = false;
    for (size_t i = 1; i < s.length; i++)
    {
        char c = s[i];
        if (esc)
        {
            if (c == 'n') outBuf ~= '\n';
            else if (c == 'r') outBuf ~= '\r';
            else if (c == 't') outBuf ~= '\t';
            else outBuf ~= c;
            esc = false;
        }
        else if (c == '\\')
        {
            esc = true;
        }
        else if (c == '"')
        {
            break;
        }
        else
        {
            outBuf ~= c;
        }
    }
    return outBuf.idup;
}

/// Extract one or more KDL string arguments from `args "--a" "--b"` into a Windows command fragment.
private string extractArgsValues(string raw) pure @safe
{
    string s = raw.strip();
    if (s.length == 0)
        return "";
    if (s[0] != '"')
        return s;

    string[] items;
    size_t i = 0;
    while (i < s.length)
    {
        while (i < s.length && (s[i] == ' ' || s[i] == '\t'))
            i++;
        if (i >= s.length)
            break;
        if (s[i] == '"')
        {
            i++;
            char[] buf;
            bool esc = false;
            while (i < s.length)
            {
                char c = s[i++];
                if (esc)
                {
                    if (c == 'n') buf ~= '\n';
                    else if (c == 'r') buf ~= '\r';
                    else if (c == 't') buf ~= '\t';
                    else buf ~= c;
                    esc = false;
                }
                else if (c == '\\')
                    esc = true;
                else if (c == '"')
                    break;
                else
                    buf ~= c;
            }
            items ~= buf.idup;
        }
        else
        {
            size_t start = i;
            while (i < s.length && s[i] != ' ' && s[i] != '\t')
                i++;
            items ~= s[start .. i];
        }
    }
    if (items.length == 1)
        return items[0];
    char[] joined;
    foreach (idx, it; items)
    {
        if (idx > 0)
            joined ~= ' ';
        bool needQuote = (it.length == 0);
        foreach (c; it)
            if (c == ' ' || c == '\t' || c == '"') { needQuote = true; break; }
        if (needQuote)
        {
            joined ~= '"';
            size_t bsCount = 0;
            foreach (c; it)
            {
                if (c == '\\')
                {
                    bsCount++;
                }
                else if (c == '"')
                {
                    foreach (_; 0 .. bsCount * 2 + 1)
                        joined ~= '\\';
                    joined ~= '"';
                    bsCount = 0;
                }
                else
                {
                    foreach (_; 0 .. bsCount)
                        joined ~= '\\';
                    joined ~= c;
                    bsCount = 0;
                }
            }
            foreach (_; 0 .. bsCount * 2)
                joined ~= '\\';
            joined ~= '"';
        }
        else
            joined ~= it;
    }
    return joined.idup;
}

int main(string[] args)
{
    version (Windows)
    {
        string selfExe = getSelfPath();
        if (selfExe.length == 0)
        {
            stderr.writeln("osh-shim: unable to determine shim executable path.");
            return 127;
        }

        string manifestPath = setExtension(selfExe, ".shim.kdl");
        if (!exists(manifestPath))
        {
            stderr.writeln("osh-shim: missing shim manifest: ", manifestPath);
            return 127;
        }

        ShimTargetSpec spec;
        try
        {
            spec = parseShimKdl(readText(manifestPath));
        }
        catch (Exception e)
        {
            stderr.writeln("osh-shim: failed to read shim manifest ", manifestPath, ": ", e.msg);
            return 127;
        }

        if (spec.target.length == 0 || !exists(spec.target))
        {
            stderr.writeln("osh-shim: target executable not found: ", spec.target);
            stderr.writeln("  manifest: ", manifestPath);
            return 127;
        }

        string tail = extractRawTailArgs();
        string fullCmd = `"` ~ spec.target ~ `"`;
        if (spec.prefixArgs.length > 0)
            fullCmd ~= " " ~ spec.prefixArgs;
        if (tail.length > 0)
            fullCmd ~= " " ~ tail;

        auto cmdW = toUTF16z(fullCmd);
        // CreateProcessW requires a mutable LPWSTR buffer
        wchar[] mutCmd;
        size_t wlen = 0;
        while (cmdW[wlen] != 0) wlen++;
        mutCmd = new wchar[wlen + 1];
        mutCmd[0 .. wlen] = cmdW[0 .. wlen];
        mutCmd[wlen] = 0;

        // Resolve working-dir semantics (SH-8: default "inherit")
        const(wchar)* cwdPtr = null;
        if (spec.workingDir.length > 0 && spec.workingDir != "inherit")
        {
            string resolvedCwd = (spec.workingDir == "target") ? dirName(spec.target) : spec.workingDir;
            if (resolvedCwd.length > 0)
                cwdPtr = toUTF16z(resolvedCwd);
        }

        SetConsoleCtrlHandler(&ctrlHandler, TRUE);

        // Bind child to a Job Object so orphaned children never linger if shim is killed (SH-10),
        // while allowing detached background daemons spawned by a CLI (CREATE_BREAKAWAY_FROM_JOB) to outlive it.
        enum DWORD OSH_JOB_LIMIT_BREAKAWAY_OK = 0x00000800;
        enum DWORD OSH_JOB_LIMIT_KILL_ON_CLOSE = 0x00002000;
        HANDLE job = CreateJobObjectW(null, null);
        if (job !is null)
        {
            JOBOBJECT_EXTENDED_LIMIT_INFORMATION jeli;
            jeli.BasicLimitInformation.LimitFlags = OSH_JOB_LIMIT_KILL_ON_CLOSE | OSH_JOB_LIMIT_BREAKAWAY_OK;
            SetInformationJobObject(job, JOBOBJECTINFOCLASS.JobObjectExtendedLimitInformation, &jeli, jeli.sizeof);
        }

        STARTUPINFOW si;
        si.cb = STARTUPINFOW.sizeof;
        PROCESS_INFORMATION pi;

        // Launch CREATE_SUSPENDED so the child is assigned to the Job Object before running any code.
        BOOL ok = CreateProcessW(
            toUTF16z(spec.target),
            mutCmd.ptr,
            null,
            null,
            TRUE, // inherit stdin/stdout/stderr handles (SH-8)
            CREATE_SUSPENDED,
            null, // inherit environment
            cwdPtr, // inherit caller working directory unless manifest overrides (SH-8)
            &si,
            &pi
        );

        if (!ok)
        {
            DWORD err = GetLastError();
            if (job !is null) CloseHandle(job);
            stderr.writeln("osh-shim: CreateProcessW failed (Win32 error ", err, ") for ", spec.target);
            return 126;
        }

        if (job !is null)
            AssignProcessToJobObject(job, pi.hProcess);

        ResumeThread(pi.hThread);
        WaitForSingleObject(pi.hProcess, INFINITE);

        DWORD exitCode = 1;
        GetExitCodeProcess(pi.hProcess, &exitCode);

        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
        if (job !is null) CloseHandle(job);

        return cast(int) exitCode;
    }
    else
    {
        stderr.writeln("osh-shim: on Unix, use atomic symlinks per FreeCLI SH-4.");
        return 2;
    }
}

unittest
{
    // Strip UTF-8 BOM and parse target + working-dir + single args
    string kdlBom = "\xEF\xBB\xBFshim version=1 {\n  target \"C:\\\\bin\\\\app.exe\"\n  working-dir \"target\"\n  args \"--flag\"\n}\n";
    auto s1 = parseShimKdl(kdlBom);
    assert(s1.target == `C:\bin\app.exe`);
    assert(s1.workingDir == "target");
    assert(s1.prefixArgs == "--flag");

    // Multi-item args preserve spaces, quotes, and Windows CRT trailing backslashes before quotes
    string kdlMulti = "shim version=1 {\n  target \"app.exe\"\n  args \"--msg\" \"a b\\\"c\\\\\" \"C:\\\\path with spaces\\\\\"\n}\n";
    auto s2 = parseShimKdl(kdlMulti);
    assert(s2.prefixArgs == `--msg "a b\"c\\" "C:\path with spaces\\"`);
}
