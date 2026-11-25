module easyinstaller.shim_registry;

import easyinstaller.inplace_path : addInPlace;
import std.algorithm : canFind, sort, startsWith, endsWith;
import std.array : appender, join;
import std.digest.sha : sha256Of, toHexString;
import std.exception : enforce;
import std.file : copy, dirEntries, exists, isFile, mkdirRecurse, read, readText, remove, SpanMode, write;
import std.format : format, formattedWrite;
import std.path : absolutePath, baseName, buildNormalizedPath, buildPath, dirName, setExtension, stripExtension;
import std.process : environment;
import std.string : lineSplitter, replace, strip, toLower;

/// Declarative KDL v1 shim record per OpenShellOrg CLI Shims (SH-6).
struct ShimRecord
{
    string command;
    string target;
    string owner = "ibex";
    string pkg;
    string pkgVersion = "0.0.0";
    string workingDir = "inherit";
    string args;
    string sha256;
    string manifestPath;
    string shimPath;
}

/// Compliance finding from `ibex shim verify`.
struct ShimCheckResult
{
    string ruleId;
    bool passed;
    string subject;
    string detail;
}

/// Canonical user shim directory per OpenShellOrg SH-1 / SH-2 (`~/.local/bin`).
string canonicalUserShimDir(string overrideDir = "")
{
    if (overrideDir.length > 0)
        return buildNormalizedPath(absolutePath(overrideDir));

    version (Windows)
    {
        string home = environment.get("USERPROFILE", "");
        enforce(home.length > 0, "USERPROFILE environment variable is not set.");
        return buildNormalizedPath(buildPath(home, ".local", "bin"));
    }
    else
    {
        string xdgBin = environment.get("XDG_BIN_HOME", "");
        if (xdgBin.length > 0)
            return buildNormalizedPath(xdgBin);
        string home = environment.get("HOME", "");
        enforce(home.length > 0, "HOME environment variable is not set.");
        return buildNormalizedPath(buildPath(home, ".local", "bin"));
    }
}

/// Path to the companion `.shim.kdl` manifest for a command inside `shimDir`.
string manifestPathFor(string shimDir, string commandName)
{
    version (Windows)
        return buildPath(shimDir, commandName ~ ".shim.kdl");
    else
        return buildPath(shimDir, ".osh-shims", commandName ~ ".shim.kdl");
}

/// Path to the exposed shim entry (`<command>.exe` on Windows, `<command>` on Unix).
string shimBinaryPathFor(string shimDir, string commandName)
{
    version (Windows)
        return buildPath(shimDir, commandName ~ ".exe");
    else
        return buildPath(shimDir, commandName);
}

/// Locate the immutable `osh-shim.exe` dispatcher binary shipped alongside `ibex.exe`.
string findDispatcherStub(string explicitStub = "")
{
    if (explicitStub.length > 0 && exists(explicitStub))
        return buildNormalizedPath(absolutePath(explicitStub));

    import std.file : thisExePath;

    version (Windows)
        string stubName = "osh-shim.exe";
    else
        string stubName = "osh-shim";

    string selfDir = dirName(thisExePath());
    string[] candidates = [
        buildPath(selfDir, stubName),
        buildPath(selfDir, "bin", stubName),
        buildPath(selfDir, "assets", stubName),
    ];
    foreach (c; candidates)
    {
        if (exists(c))
            return c;
    }
    return "";
}

/// Validate command name conforms to SH-7 (no path separators, no version/arch mangling).
bool isCanonicalCommandName(string cmd) pure @safe
{
    if (cmd.length == 0)
        return false;
    foreach (char c; cmd)
    {
        if (c == '/' || c == '\\' || c == ':' || c == ' ')
            return false;
    }
    string lower = cmd.toLower();
    // Reject obvious versioned/arch-mangled binaries (e.g. synapseq-v4.43.1-windows-amd64)
    if (lower.canFind("-windows-") || lower.canFind("-amd64") || lower.canFind("-x86_64") || lower.canFind("-arm64"))
        return false;
    return true;
}

/// Serialize a ShimRecord to canonical KDL v1 (SH-6).
string formatShimKdl(const ref ShimRecord rec) pure @safe
{
    auto b = appender!string();
    b.formattedWrite("shim version=1 {\n");
    b.formattedWrite("    command \"%s\"\n", escapeKdl(rec.command));
    b.formattedWrite("    target \"%s\"\n", escapeKdl(rec.target));
    b.formattedWrite("    owner \"%s\"\n", escapeKdl(rec.owner));
    if (rec.pkg.length > 0)
        b.formattedWrite("    package \"%s\"\n", escapeKdl(rec.pkg));
    if (rec.pkgVersion.length > 0)
        b.formattedWrite("    package-version \"%s\"\n", escapeKdl(rec.pkgVersion));
    b.formattedWrite("    working-dir \"%s\"\n", escapeKdl(rec.workingDir.length > 0 ? rec.workingDir : "inherit"));
    if (rec.args.length > 0)
        b.formattedWrite("    args \"%s\"\n", escapeKdl(rec.args));
    if (rec.sha256.length > 0)
        b.formattedWrite("    sha256 \"%s\"\n", escapeKdl(rec.sha256));
    b.formattedWrite("}\n");
    return b.data;
}

/// Parse a `.shim.kdl` file back into a ShimRecord.
ShimRecord parseShimKdlFile(string manifestFile, string shimDir = "")
{
    ShimRecord rec;
    rec.manifestPath = manifestFile;
    string text = readText(manifestFile);
    foreach (rawLine; text.lineSplitter)
    {
        string line = rawLine.strip();
        if (line.length == 0 || line.startsWith("//") || line.startsWith("#"))
            continue;
        if (line.startsWith("command "))
            rec.command = unescapeKdl(line["command ".length .. $]);
        else if (line.startsWith("target "))
            rec.target = unescapeKdl(line["target ".length .. $]);
        else if (line.startsWith("owner "))
            rec.owner = unescapeKdl(line["owner ".length .. $]);
        else if (line.startsWith("package "))
            rec.pkg = unescapeKdl(line["package ".length .. $]);
        else if (line.startsWith("package-version "))
            rec.pkgVersion = unescapeKdl(line["package-version ".length .. $]);
        else if (line.startsWith("working-dir "))
            rec.workingDir = unescapeKdl(line["working-dir ".length .. $]);
        else if (line.startsWith("args "))
            rec.args = unescapeKdl(line["args ".length .. $]);
        else if (line.startsWith("sha256 "))
            rec.sha256 = unescapeKdl(line["sha256 ".length .. $]);
    }
    if (rec.command.length > 0 && shimDir.length > 0)
        rec.shimPath = shimBinaryPathFor(shimDir, rec.command);
    return rec;
}

/// Register a CLI binary into the canonical shim directory (SH-1..SH-11).
string registerShim(
    string commandName,
    string targetExe,
    string owner = "ibex",
    string pkg = "",
    string pkgVersion = "0.0.0",
    string shimDirOverride = "",
    string stubOverride = "",
    bool force = false,
    bool ensureOnPath = true
)
{
    string cmd = stripExtension(commandName.strip());
    enforce(isCanonicalCommandName(cmd),
        "Invalid or version-mangled command name (SH-7): '" ~ commandName ~ "'. Use a clean canonical command name.");

    string absTarget = buildNormalizedPath(absolutePath(targetExe));
    enforce(exists(absTarget) && isFile(absTarget), "Target executable does not exist: " ~ absTarget);

    string shimDir = canonicalUserShimDir(shimDirOverride);
    mkdirRecurse(shimDir);

    string manifestPath = manifestPathFor(shimDir, cmd);
    mkdirRecurse(dirName(manifestPath));
    string shimBin = shimBinaryPathFor(shimDir, cmd);

    // SH-11 Ownership conflict guard: never silently clobber another owner/package
    if (exists(manifestPath))
    {
        auto existing = parseShimKdlFile(manifestPath, shimDir);
        bool sameOwner = (existing.owner == owner && (existing.pkg == pkg || pkg.length == 0));
        if (!sameOwner && !force)
        {
            throw new Exception(format(
                "Shim conflict (SH-11): '%s' is already owned by owner='%s' package='%s' (target: %s). Re-run with --force to override.",
                cmd, existing.owner, existing.pkg, existing.target
            ));
        }
    }
    else if (exists(shimBin) && !force)
    {
        throw new Exception(format(
            "Shim conflict (SH-11): untracked binary already exists at '%s'. Re-run with --force to replace.",
            shimBin
        ));
    }

    // Compute target SHA-256 integrity pin
    auto targetBytes = cast(const(ubyte)[]) read(absTarget);
    string targetHash = sha256Of(targetBytes).toHexString().toLower().idup;

    ShimRecord rec;
    rec.command = cmd;
    rec.target = absTarget;
    rec.owner = owner;
    rec.pkg = pkg.length > 0 ? pkg : cmd;
    rec.pkgVersion = pkgVersion;
    rec.workingDir = "inherit";
    rec.sha256 = targetHash;
    rec.manifestPath = manifestPath;
    rec.shimPath = shimBin;

    version (Windows)
    {
        string stubPath = findDispatcherStub(stubOverride);
        enforce(stubPath.length > 0,
            "Immutable Windows dispatcher stub 'osh-shim.exe' not found (SH-3). Build with `dub build -c osh-shim` or pass --stub=<path>.");
        deployWindowsStub(stubPath, shimBin);
    }
    else
    {
        import std.file : symlink;
        if (exists(shimBin))
            remove(shimBin);
        symlink(absTarget, shimBin);
    }

    write(manifestPath, formatShimKdl(rec));

    // SH-1: Ensure only the single canonical shim directory is on User PATH (never the private app dir!)
    if (ensureOnPath && shimDirOverride.length == 0)
    {
        addInPlace(shimDir);
    }

    return format("Registered SH-n shim '%s' -> %s\n  shim    : %s\n  manifest: %s", cmd, absTarget, shimBin, manifestPath);
}

/// Remove a registered shim after verifying ownership (SH-12).
string unregisterShim(string commandName, string owner = "ibex", string shimDirOverride = "", bool force = false)
{
    string cmd = stripExtension(commandName.strip());
    string shimDir = canonicalUserShimDir(shimDirOverride);
    string manifestPath = manifestPathFor(shimDir, cmd);
    string shimBin = shimBinaryPathFor(shimDir, cmd);

    if (!exists(manifestPath) && !exists(shimBin))
        return "Shim not found: " ~ cmd;

    if (exists(manifestPath))
    {
        auto existing = parseShimKdlFile(manifestPath, shimDir);
        if (existing.owner != owner && !force)
        {
            throw new Exception(format(
                "Refusing to remove shim '%s' (SH-12): owned by '%s', not '%s'. Pass --force to override.",
                cmd, existing.owner, owner
            ));
        }
        remove(manifestPath);
    }
    if (exists(shimBin))
        remove(shimBin);

    return "Removed shim '" ~ cmd ~ "' from " ~ shimDir;
}

/// List all registered shims in the canonical shim directory.
ShimRecord[] listShims(string shimDirOverride = "")
{
    string shimDir = canonicalUserShimDir(shimDirOverride);
    ShimRecord[] outRecs;

    version (Windows)
        string searchDir = shimDir;
    else
        string searchDir = buildPath(shimDir, ".osh-shims");

    if (!exists(searchDir))
        return outRecs;

    foreach (entry; dirEntries(searchDir, "*.shim.kdl", SpanMode.shallow))
    {
        if (!entry.isFile)
            continue;
        outRecs ~= parseShimKdlFile(entry.name, shimDir);
    }
    outRecs.sort!((a, b) => a.command < b.command);
    return outRecs;
}

/// Automated compliance verifier for OpenShellOrg CLI Shims (SH-1..SH-12, T-1..T-10).
ShimCheckResult[] verifyShims(string shimDirOverride = "", bool strict = false)
{
    ShimCheckResult[] results;
    string shimDir = canonicalUserShimDir(shimDirOverride);
    if (!exists(shimDir))
    {
        results ~= ShimCheckResult("SH-1", false, shimDir, "Canonical shim directory does not exist yet.");
        return results;
    }

    auto recs = listShims(shimDirOverride);
    results ~= ShimCheckResult("SH-1", true, shimDir, format("Canonical shim directory present with %d registered manifest(s).", recs.length));

    string firstStubHash = "";
    foreach (rec; recs)
    {
        bool canonOk = isCanonicalCommandName(rec.command);
        results ~= ShimCheckResult("SH-7", canonOk, rec.command,
            canonOk ? "Canonical command name." : "Command name contains version/arch suffix or invalid characters.");

        bool targetOk = rec.target.length > 0 && exists(rec.target);
        results ~= ShimCheckResult("SH-6", targetOk, rec.command,
            targetOk ? "Target exists: " ~ rec.target : "Broken target in manifest: " ~ rec.target);

        bool ownerOk = rec.owner.length > 0;
        results ~= ShimCheckResult("SH-11", ownerOk, rec.command,
            ownerOk ? "Owner declared: " ~ rec.owner : "Missing required owner field in .shim.kdl.");

        bool binOk = exists(rec.shimPath);
        results ~= ShimCheckResult("SH-3", binOk, rec.command,
            binOk ? "Shim entry present: " ~ rec.shimPath : "Missing shim executable/link: " ~ rec.shimPath);

        version (Windows)
        {
            if (binOk)
            {
                auto bytes = cast(const(ubyte)[]) read(rec.shimPath);
                string h = sha256Of(bytes).toHexString().toLower().idup;
                if (firstStubHash.length == 0)
                    firstStubHash = h;
                else if (strict)
                {
                    bool sameHash = (h == firstStubHash);
                    results ~= ShimCheckResult("SH-3/T-10", sameHash, rec.command,
                        sameHash ? "Matches shared immutable dispatcher stub SHA-256."
                                 : "Differs from shared dispatcher stub hash (avoid per-app unsigned PE generation).");
                }
            }
        }
    }

    // SH-5: Check for forbidden .cmd/.bat wrappers in Strict mode on Windows
    version (Windows)
    {
        foreach (entry; dirEntries(shimDir, SpanMode.shallow))
        {
            if (!entry.isFile) continue;
            string low = entry.name.toLower();
            if (low.endsWith(".cmd") || low.endsWith(".bat"))
            {
                results ~= ShimCheckResult("SH-5", !strict, baseName(entry.name),
                    strict ? "Batch wrapper forbidden at Strict conformance level."
                           : "Batch wrapper detected (Migrating level only).");
            }
        }
    }

    return results;
}

/// Emit drop-in installer-builder scaffolding templates for SH-n adoption (SH-15).
string emitShimTemplate(string fmt, string commandName = "mytool", string pkgName = "Org.MyTool")
{
    string f = fmt.strip().toLower();
    if (f == "inno")
    {
        return format(q"TMPL
; OpenShellOrg CLI Shims (SH-n) - Inno Setup drop-in snippet
; Registers '%s' in %%USERPROFILE%%\.local\bin instead of appending {app} to PATH.
[Files]
Source: "osh-shim.exe"; DestDir: "{%%USERPROFILE}\.local\bin"; DestName: "%s.exe"; Flags: ignoreversion

[Code]
procedure RegisterOshShim();
var
  ShimDir, Manifest: String;
begin
  ShimDir := ExpandConstant('{%%USERPROFILE}\.local\bin');
  ForceDirectories(ShimDir);
  Manifest :=
    'shim version=1 {' + #13#10 +
    '    command "%s"' + #13#10 +
    '    target "' + ExpandConstant('{app}\%s.exe') + '"' + #13#10 +
    '    owner "inno"' + #13#10 +
    '    package "%s"' + #13#10 +
    '    working-dir "inherit"' + #13#10 +
    '}' + #13#10;
  SaveStringToFile(ShimDir + '\%s.shim.kdl', Manifest, False);
end;
TMPL", commandName, commandName, commandName, commandName, pkgName, commandName);
    }
    if (f == "nsis")
    {
        return format(q"TMPL
; OpenShellOrg CLI Shims (SH-n) - NSIS drop-in macro
; Registers '%s' via %%USERPROFILE%%\.local\bin without mutating PATH per app.
!macro RegisterOshShim CMD TARGET_EXE PKG_ID
  CreateDirectory "$PROFILE\.local\bin"
  File "/oname=$PROFILE\.local\bin\${CMD}.exe" "osh-shim.exe"
  FileOpen $0 "$PROFILE\.local\bin\${CMD}.shim.kdl" w
  FileWrite $0 'shim version=1 {$\r$\n'
  FileWrite $0 '    command "${CMD}"$\r$\n'
  FileWrite $0 '    target "${TARGET_EXE}"$\r$\n'
  FileWrite $0 '    owner "nsis"$\r$\n'
  FileWrite $0 '    package "${PKG_ID}"$\r$\n'
  FileWrite $0 '    working-dir "inherit"$\r$\n'
  FileWrite $0 '}$\r$\n'
  FileClose $0
!macroend
; Usage: !insertmacro RegisterOshShim "%s" "$INSTDIR\%s.exe" "%s"
TMPL", commandName, commandName, commandName, pkgName);
    }
    if (f == "wix" || f == "msi")
    {
        return format(q"TMPL
<!-- OpenShellOrg CLI Shims (SH-n) - WiX / MSI component fragment -->
<!-- Registers '%s' via %%USERPROFILE%%\.local\bin (or %%ProgramData%%\osh\bin for per-machine). -->
<Fragment>
  <Component Id="OshShim_%s" Directory="OSH_SHIM_DIR" Guid="*">
    <File Id="OshShimExe_%s" Source="osh-shim.exe" Name="%s.exe" KeyPath="yes" />
    <File Id="OshShimManifest_%s" Source="%s.shim.kdl" Name="%s.shim.kdl" />
  </Component>
</Fragment>
TMPL", commandName, commandName, commandName, commandName, commandName, commandName, commandName);
    }
    if (f == "pwsh" || f == "powershell")
    {
        return format(q"TMPL
# OpenShellOrg CLI Shims (SH-n) - PowerShell self-registration helper
param(
  [string]$Command = "%s",
  [Parameter(Mandatory)][string]$TargetExe,
  [string]$StubExe = ".\osh-shim.exe",
  [string]$Package = "%s"
)
$shimDir = Join-Path $env:USERPROFILE ".local\bin"
New-Item -ItemType Directory -Force -Path $shimDir | Out-Null
$shimExe = Join-Path $shimDir "$Command.exe"
if (Test-Path $shimExe) { Remove-Item -Force $shimExe }
try { New-Item -ItemType HardLink -Path $shimExe -Target (Resolve-Path $StubExe) | Out-Null }
catch { Copy-Item -Force $StubExe $shimExe }
$escTarget = (Resolve-Path $TargetExe).Path.Replace('\', '\\')
@"
shim version=1 {
    command "$Command"
    target "$escTarget"
    owner "powershell"
    package "$Package"
    working-dir "inherit"
}
"@ | Set-Content -Encoding UTF8 -Path (Join-Path $shimDir "$Command.shim.kdl")
TMPL", commandName, pkgName);
    }
    throw new Exception("Unknown template format '" ~ fmt ~ "'. Supported: inno, nsis, wix, pwsh.");
}

version (Windows)
{
    import core.sys.windows.windows : CreateHardLinkW;
    import std.utf : toUTF16z;

    private void deployWindowsStub(string stubPath, string destPath)
    {
        if (exists(destPath))
            remove(destPath);
        // Prefer NTFS/ReFS hardlink to identical signed stub (zero extra disk, identical PE hash);
        // fall back to copy across volumes.
        if (!CreateHardLinkW(toUTF16z(destPath), toUTF16z(stubPath), null))
        {
            copy(stubPath, destPath);
        }
    }
}

private string escapeKdl(string s) pure @safe
{
    return s.replace(`\`, `\\`).replace(`"`, `\"`);
}

private string unescapeKdl(string raw) pure @safe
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
            outBuf ~= c;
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

unittest
{
    assert(isCanonicalCommandName("perfalyzer"));
    assert(isCanonicalCommandName("synapseq"));
    assert(!isCanonicalCommandName("synapseq-v4.43.1-windows-amd64"));
    assert(!isCanonicalCommandName("bad/name"));

    ShimRecord r;
    r.command = "perfalyzer";
    r.target = `Z:\code\perfalyzer\bin\perfalyzer.exe`;
    r.owner = "ibex";
    r.pkg = "Desktop-Tooling.perfalyzer";
    r.pkgVersion = "0.1.0";
    string kdl = formatShimKdl(r);
    assert(kdl.canFind(`command "perfalyzer"`));
    assert(kdl.canFind(`owner "ibex"`));
}
