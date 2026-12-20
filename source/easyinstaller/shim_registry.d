module easyinstaller.shim_registry;

import easyinstaller.inplace_path : countDirOnPath, ensureDirsAtTopOfPath, indexOfDirOnPath;
import std.algorithm : canFind, sort, startsWith, endsWith;
import std.array : appender, join;
import std.digest.sha : SHA256, toHexString;
import std.exception : enforce;
import std.file : copy, dirEntries, exists, isFile, mkdirRecurse, readText, remove, rename, SpanMode, write;
import std.format : format, formattedWrite;
import std.path : absolutePath, baseName, buildNormalizedPath, buildPath, dirName;
import std.process : environment, thisProcessID;
import std.stdio : File;
import std.string : lineSplitter, replace, strip, toLower;

/// Installation scope per FreeCLI SH-1.
enum ShimScope
{
    user,    /// %USERPROFILE%\.local\bin (Windows) / ~/.local/bin (Unix)
    machine, /// %ProgramData%\osh\bin (Windows) / /usr/local/bin (Unix)
}

ShimScope parseShimScope(string s) pure @safe
{
    auto low = s.strip().toLower();
    if (low == "machine" || low == "system" || low == "admin")
        return ShimScope.machine;
    return ShimScope.user;
}

/// Declarative KDL v1 shim record per FreeCLI CLI Shims (SH-6).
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

/// Canonical shim directory per FreeCLI SH-1 / SH-2.
string canonicalShimDir(ShimScope scope_ = ShimScope.user, string overrideDir = "")
{
    if (overrideDir.length > 0)
        return buildNormalizedPath(absolutePath(overrideDir));

    version (Windows)
    {
        if (scope_ == ShimScope.machine)
        {
            string pd = environment.get("ProgramData", `C:\ProgramData`);
            enforce(pd.length > 0, "ProgramData environment variable is not set.");
            return buildNormalizedPath(buildPath(pd, "osh", "bin"));
        }
        string home = environment.get("USERPROFILE", "");
        enforce(home.length > 0, "USERPROFILE environment variable is not set.");
        return buildNormalizedPath(buildPath(home, ".local", "bin"));
    }
    else
    {
        if (scope_ == ShimScope.machine)
            return "/usr/local/bin";
        string xdgBin = environment.get("XDG_BIN_HOME", "");
        if (xdgBin.length > 0)
            return buildNormalizedPath(xdgBin);
        string home = environment.get("HOME", "");
        enforce(home.length > 0, "HOME environment variable is not set.");
        return buildNormalizedPath(buildPath(home, ".local", "bin"));
    }
}

/// Canonical user shim directory per FreeCLI SH-1 / SH-2 (`~/.local/bin`).
string canonicalUserShimDir(string overrideDir = "")
{
    return canonicalShimDir(ShimScope.user, overrideDir);
}

/// Canonical auto-imported shim subfolder (`<shim-dir>\auto` / `<shim-dir>/auto`, SH-1 / SH-17).
string canonicalAutoShimDir(ShimScope scope_ = ShimScope.user, string overrideDir = "")
{
    return buildNormalizedPath(buildPath(canonicalShimDir(scope_, overrideDir), "auto"));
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

/// Strip only Windows executable extensions (`.exe`, `.cmd`, `.bat`), preserving dots like `python3.12`.
string normalizeCommandName(string raw) pure @safe
{
    auto s = raw.strip();
    auto low = s.toLower();
    if (low.endsWith(".exe") || low.endsWith(".cmd") || low.endsWith(".bat"))
        return s[0 .. $ - 4];
    return s;
}

/// Locate the immutable `osh-shim.exe` dispatcher binary shipped alongside `ibex.exe` or via `OSH_SHIM_STUB`.
string findDispatcherStub(string explicitStub = "")
{
    if (explicitStub.length > 0 && exists(explicitStub))
        return buildNormalizedPath(absolutePath(explicitStub));

    string envStub = environment.get("OSH_SHIM_STUB", "");
    if (envStub.length > 0 && exists(envStub))
        return buildNormalizedPath(absolutePath(envStub));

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
        buildPath(selfDir, "..", stubName),
    ];
    foreach (c; candidates)
    {
        if (exists(c))
            return buildNormalizedPath(c);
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
        if (c == '/' || c == '\\' || c == ':' || c == ' ' || c == '\t' || c == '"')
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

private string stripBom(string s) pure @safe
{
    if (s.length >= 3 && s[0] == '\xEF' && s[1] == '\xBB' && s[2] == '\xBF')
        return s[3 .. $];
    return s;
}

private string sha256File(string path)
{
    SHA256 hasher;
    hasher.start();
    auto f = File(path, "rb");
    foreach (ubyte[] chunk; f.byChunk(65536))
        hasher.put(chunk);
    return hasher.finish().toHexString().toLower().idup;
}

private bool sameTargetPath(string a, string b)
{
    if (!a.length || !b.length)
        return false;
    auto na = buildNormalizedPath(absolutePath(a));
    auto nb = buildNormalizedPath(absolutePath(b));
    version (Windows)
        return na.toLower() == nb.toLower();
    else
        return na == nb;
}

/// Parse a `.shim.kdl` file back into a ShimRecord.
ShimRecord parseShimKdlFile(string manifestFile, string shimDir = "")
{
    ShimRecord rec;
    rec.manifestPath = manifestFile;
    string text = stripBom(readText(manifestFile));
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

private void writeAtomic(string path, string content)
{
    import std.conv : to;
    string tmp = path ~ "." ~ to!string(thisProcessID) ~ ".tmp";
    write(tmp, content);
    rename(tmp, path);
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
    bool ensureOnPath = true,
    ShimScope scope_ = ShimScope.user
)
{
    string cmd = normalizeCommandName(commandName);
    enforce(isCanonicalCommandName(cmd),
        "Invalid or version-mangled command name (SH-7): '" ~ commandName ~ "'. Use a clean canonical command name.");

    string absTarget = buildNormalizedPath(absolutePath(targetExe));
    enforce(exists(absTarget) && isFile(absTarget), "Target executable does not exist: " ~ absTarget);

    string shimDir = canonicalShimDir(scope_, shimDirOverride);
    mkdirRecurse(shimDir);

    string manifestPath = manifestPathFor(shimDir, cmd);
    mkdirRecurse(dirName(manifestPath));
    string shimBin = shimBinaryPathFor(shimDir, cmd);

    // SH-11 Ownership conflict guard: never silently clobber another owner/package
    if (exists(manifestPath))
    {
        auto existing = parseShimKdlFile(manifestPath, shimDir);
        bool sameOwner = sameTargetPath(existing.target, absTarget) || (existing.owner == owner && (existing.pkg == pkg || pkg.length == 0));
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
    string targetHash = sha256File(absTarget);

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
        string tmpLink = shimBin ~ ".tmp";
        if (exists(tmpLink))
            remove(tmpLink);
        symlink(absTarget, tmpLink);
        rename(tmpLink, shimBin);
    }

    writeAtomic(manifestPath, formatShimKdl(rec));

    // SH-1 / SH-17: Ensure BOTH the canonical shim directory and its `auto` subfolder
    // are placed at the highest priority (positions 0 and 1) on PATH — never the private app dir!
    if (ensureOnPath && shimDirOverride.length == 0)
    {
        string autoDir = canonicalAutoShimDir(scope_);
        mkdirRecurse(autoDir);
        ensureDirsAtTopOfPath([shimDir, autoDir], scope_ == ShimScope.machine);
    }

    return format("Registered SH-n shim '%s' -> %s\n  shim    : %s\n  manifest: %s", cmd, absTarget, shimBin, manifestPath);
}

/// Remove a registered shim after verifying ownership (SH-12).
string unregisterShim(
    string commandName,
    string owner = "ibex",
    string shimDirOverride = "",
    bool force = false,
    ShimScope scope_ = ShimScope.user
)
{
    string cmd = normalizeCommandName(commandName);
    enforce(isCanonicalCommandName(cmd),
        "Invalid or unsafe command name (SH-7): '" ~ commandName ~ "'.");
    string shimDir = canonicalShimDir(scope_, shimDirOverride);
    string manifestPath = manifestPathFor(shimDir, cmd);
    string shimBin = shimBinaryPathFor(shimDir, cmd);

    if (!exists(manifestPath) && !exists(shimBin))
        return "Shim not found: " ~ cmd;

    if (exists(manifestPath))
    {
        auto existing = parseShimKdlFile(manifestPath, shimDir);
        if (existing.owner.length > 0 && existing.owner != owner && !force)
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
ShimRecord[] listShims(string shimDirOverride = "", ShimScope scope_ = ShimScope.user)
{
    string shimDir = canonicalShimDir(scope_, shimDirOverride);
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

/// Automated compliance verifier for FreeCLI CLI Shims (SH-1..SH-12, T-1..T-10).
ShimCheckResult[] verifyShims(string shimDirOverride = "", bool strict = false, ShimScope scope_ = ShimScope.user)
{
    ShimCheckResult[] results;
    string shimDir = canonicalShimDir(scope_, shimDirOverride);
    if (!exists(shimDir))
    {
        results ~= ShimCheckResult("SH-1", false, shimDir, "Canonical shim directory does not exist yet.");
        return results;
    }

    auto recs = listShims(shimDirOverride, scope_);
    results ~= ShimCheckResult("SH-1", true, shimDir, format("Canonical shim directory present with %d registered manifest(s).", recs.length));

    if (shimDirOverride.length == 0)
    {
        bool isMachine = (scope_ == ShimScope.machine);
        auto hits = countDirOnPath(shimDir, isMachine);
        auto baseIdx = indexOfDirOnPath(shimDir, isMachine);
        bool pathOk = (hits == 1 && baseIdx == 0);
        results ~= ShimCheckResult("SH-1/PATH", pathOk, shimDir,
            pathOk ? "Canonical shim directory present once at highest priority (index 0) on PATH."
            : hits == 0 ? "Canonical shim directory is missing from PATH."
            : hits > 1 ? format("Canonical shim directory appears %d times on PATH (should appear once at index 0).", hits)
            : format("Canonical shim directory is at index %d on PATH (should be at index 0 so it never gets truncated).", baseIdx));

        string autoDir = canonicalAutoShimDir(scope_);
        auto autoHits = countDirOnPath(autoDir, isMachine);
        auto autoIdx = indexOfDirOnPath(autoDir, isMachine);
        bool autoPathOk = (autoHits == 1 && autoIdx == 1);
        results ~= ShimCheckResult("SH-1/AUTO-PATH", autoPathOk, autoDir,
            autoPathOk ? "Auto-imported shim subfolder present once at index 1 on PATH (immediately after base shim dir)."
            : autoHits == 0 ? "Auto-imported shim subfolder is missing from PATH (should be at index 1)."
            : autoHits > 1 ? format("Auto-imported shim subfolder appears %d times on PATH (should appear once at index 1).", autoHits)
            : format("Auto-imported shim subfolder is at index %d on PATH (should be at index 1 right after base shim dir).", autoIdx));
    }

    string firstStubHash = "";
    foreach (rec; recs)
    {
        bool canonOk = isCanonicalCommandName(rec.command);
        results ~= ShimCheckResult("SH-7", canonOk, rec.command,
            canonOk ? "Canonical command name." : "Command name contains version/arch suffix or invalid characters.");

        bool targetOk = rec.target.length > 0 && exists(rec.target);
        results ~= ShimCheckResult("SH-6", targetOk, rec.command,
            targetOk ? "Target exists: " ~ rec.target : "Broken target in manifest: " ~ rec.target);

        if (targetOk && rec.sha256.length > 0)
        {
            string actual = sha256File(rec.target);
            bool hashOk = (actual == rec.sha256.toLower());
            results ~= ShimCheckResult("SH-6/SHA256", hashOk, rec.command,
                hashOk ? "Target SHA-256 matches manifest pin."
                       : format("Target SHA-256 mismatch (manifest=%s, actual=%s).", rec.sha256, actual));
        }

        bool ownerOk = rec.owner.length > 0;
        results ~= ShimCheckResult("SH-11", ownerOk, rec.command,
            ownerOk ? "Owner declared: " ~ rec.owner : "Missing required owner field in .shim.kdl.");

        bool binOk = exists(rec.shimPath);
        results ~= ShimCheckResult("SH-3", binOk, rec.command,
            binOk ? "Shim entry present: " ~ rec.shimPath : "Missing shim executable/link: " ~ rec.shimPath);

        version (Windows)
        {
            if (strict && binOk)
            {
                string h = sha256File(rec.shimPath);
                if (firstStubHash.length == 0)
                    firstStubHash = h;
                else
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

/// Stage `register-osh-shim.ps1` and (when available) `osh-shim.exe` into `outDir` for installer plugins.
struct StagedShimAssets
{
    string scriptPath;
    string stubPath;
}

StagedShimAssets stageOshShimAssets(string outDir, string defaultCommand = "", string defaultPackage = "")
{
    if (!exists(outDir))
        mkdirRecurse(outDir);
    StagedShimAssets res;
    res.scriptPath = buildPath(outDir, "register-osh-shim.ps1");
    write(res.scriptPath, emitRegisterOshShimPs1(defaultCommand, defaultPackage));

    auto stub = findDispatcherStub();
    if (stub.length > 0 && exists(stub))
    {
        auto dest = buildPath(outDir, "osh-shim.exe");
        if (buildNormalizedPath(absolutePath(stub)).toLower() != buildNormalizedPath(absolutePath(dest)).toLower())
            copy(stub, dest);
        res.stubPath = dest;
    }
    return res;
}

private string escapePwshSingleQuoted(string s) pure @safe
{
    return s.replace("'", "''");
}

private string sanitizeIdentifier(string s) pure @safe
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

private string escapeXmlAttr(string s) pure @safe
{
    return s.replace("&", "&amp;")
            .replace("<", "&lt;")
            .replace(">", "&gt;")
            .replace(`"`, "&quot;")
            .replace("'", "&apos;");
}

/// Emit the canonical self-contained SH-1..SH-12 Windows PowerShell shim registrar (UTF-8 no BOM, no setx, preserves REG_EXPAND_SZ).
string emitRegisterOshShimPs1(string defaultCommand = "mytool", string defaultPackage = "Org.MyTool", string defaultOwner = "ibex")
{
    string cmd = escapePwshSingleQuoted(defaultCommand.length ? defaultCommand : "mytool");
    string pkg = escapePwshSingleQuoted(defaultPackage.length ? defaultPackage : ("Org." ~ (defaultCommand.length ? defaultCommand : "mytool")));
    string own = escapePwshSingleQuoted(defaultOwner.length ? defaultOwner : "ibex");
    return format(q"PS1
<#
.SYNOPSIS
  Register or unregister a CLI command through the FreeCLI canonical shim directory (SH-1..SH-12).

.DESCRIPTION
  - User scope:    %%USERPROFILE%%\.local\bin and %%USERPROFILE%%\.local\bin\auto
  - Machine scope: %%ProgramData%%\osh\bin and %%ProgramData%%\osh\bin\auto
  Deploys the immutable osh-shim.exe dispatcher as <command>.exe (hardlink, or copy
  across volumes) and writes a UTF-8 (no BOM) <command>.shim.kdl manifest.
  Never appends the application's private install directory to PATH; places both the
  canonical shim directory and its auto subfolder at the HIGHEST priority (positions 0 and 1)
  in Registry PATH (preserving REG_EXPAND_SZ, never setx) so shims never get truncated.

  Spec: FreeCLI/docs standard-cli-shims.adoc (SH-1..SH-17)
#>
[CmdletBinding()]
param(
  [ValidateSet('Register', 'Unregister', 'RepairPath')]
  [string]$Action = 'Register',

  [ValidateSet('User', 'Machine')]
  [string]$Scope = 'User',

  [string]$Command = '%s',
  [string]$TargetExe,
  [string]$StubExe,
  [string]$Owner = '%s',
  [string]$Package = '%s',
  [string]$PackageVersion,
  [string]$ShimDir,
  [switch]$Force,
  [switch]$SkipPath
)

$ErrorActionPreference = 'Stop'
if ($Action -ne 'RepairPath') {
  $Command = $Command.Trim()
  if ($Command -match '(?i)\.(exe|cmd|bat)$') { $Command = $Command.Substring(0, $Command.Length - 4) }
  if ([string]::IsNullOrWhiteSpace($Command) -or $Command -match '[/\\:"\s]' -or $Command -match '(?i)-windows-|-amd64|-x86_64|-arm64') {
    throw "Invalid or version-mangled command name (SH-7): '$Command'."
  }
}

function Get-CanonicalShimDir {
  param([string]$Scope, [string]$Override)
  if ($Override) { return [IO.Path]::GetFullPath($Override) }
  if ($Scope -eq 'Machine') {
    return [IO.Path]::GetFullPath((Join-Path $env:ProgramData 'osh\bin'))
  }
  if (-not $env:USERPROFILE) { throw 'USERPROFILE is not set.' }
  return [IO.Path]::GetFullPath((Join-Path $env:USERPROFILE '.local\bin'))
}

function Escape-Kdl([string]$s) {
  if ($null -eq $s) { return '' }
  return $s.Replace('\', '\\').Replace('"', '\"').Replace("`r", '\r').Replace("`n", '\n').Replace("`t", '\t')
}

function Unescape-Kdl([string]$raw) {
  $s = $raw.Trim()
  if ($s.Length -lt 2 -or $s[0] -ne [char]'"') { return $s }
  $out = New-Object System.Text.StringBuilder
  $esc = $false
  for ($i = 1; $i -lt $s.Length; $i++) {
    $c = $s[$i]
    if ($esc) {
      if ($c -eq [char]'n') { [void]$out.Append("`n") }
      elseif ($c -eq [char]'r') { [void]$out.Append("`r") }
      elseif ($c -eq [char]'t') { [void]$out.Append("`t") }
      else { [void]$out.Append($c) }
      $esc = $false
    }
    elseif ($c -eq [char]'\') { $esc = $true }
    elseif ($c -eq [char]'"') { break }
    else { [void]$out.Append($c) }
  }
  return $out.ToString()
}

function Read-ShimManifest([string]$path) {
  $rec = @{ command = ''; target = ''; owner = ''; package = ''; packageVersion = ''; workingDir = ''; sha256 = '' }
  if (-not (Test-Path $path)) { return $rec }
  foreach ($raw in [IO.File]::ReadAllLines($path)) {
    $line = $raw.Trim()
    if ($line.Length -eq 0 -or $line.StartsWith('//') -or $line.StartsWith('#')) { continue }
    if ($line.StartsWith('command ')) { $rec.command = Unescape-Kdl $line.Substring(8) }
    elseif ($line.StartsWith('target ')) { $rec.target = Unescape-Kdl $line.Substring(7) }
    elseif ($line.StartsWith('owner ')) { $rec.owner = Unescape-Kdl $line.Substring(6) }
    elseif ($line.StartsWith('package ')) { $rec.package = Unescape-Kdl $line.Substring(8) }
    elseif ($line.StartsWith('package-version ')) { $rec.packageVersion = Unescape-Kdl $line.Substring(16) }
    elseif ($line.StartsWith('working-dir ')) { $rec.workingDir = Unescape-Kdl $line.Substring(12) }
    elseif ($line.StartsWith('sha256 ')) { $rec.sha256 = Unescape-Kdl $line.Substring(7) }
  }
  return $rec
}

function Write-Utf8NoBomAtomic([string]$path, [string]$text) {
  $dir = Split-Path -Parent $path
  if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  $tmp = "$path.$PID.tmp"
  [IO.File]::WriteAllText($tmp, $text, [Text.UTF8Encoding]::new($false))
  Move-Item -Force $tmp $path
}

function Normalize-PathEntry([string]$p) {
  if ([string]::IsNullOrWhiteSpace($p)) { return '' }
  $expanded = [Environment]::ExpandEnvironmentVariables($p.Trim())
  return $expanded.TrimEnd('\').ToLowerInvariant()
}

function Test-PathContainsDir([string]$pathValue, [string]$dir) {
  $want = Normalize-PathEntry $dir
  foreach ($part in $pathValue -split ';') {
    if ((Normalize-PathEntry $part) -eq $want) { return $true }
  }
  return $false
}

function Get-PreferredPathEntries([string]$baseDir, [string]$autoDir, [string]$scope, [Microsoft.Win32.RegistryValueKind]$kind) {
  if ($kind -eq [Microsoft.Win32.RegistryValueKind]::ExpandString) {
    if ($scope -eq 'Machine') { return @('%%ProgramData%%\osh\bin', '%%ProgramData%%\osh\bin\auto') }
    return @('%%USERPROFILE%%\.local\bin', '%%USERPROFILE%%\.local\bin\auto')
  }
  return @($baseDir, $autoDir)
}

function Broadcast-EnvironmentChange {
  if (-not ('Win32.OshShimEnv' -as [type])) {
    Add-Type -Namespace Win32 -Name OshShimEnv -MemberDefinition @'
      [System.Runtime.InteropServices.DllImport("user32.dll", SetLastError=true, CharSet=System.Runtime.InteropServices.CharSet.Unicode)]
      public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint flags, uint timeout, out UIntPtr result);
'@
  }
  $result = [UIntPtr]::Zero
  [void][Win32.OshShimEnv]::SendMessageTimeout([IntPtr]0xffff, 0x1A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$result)
}

function Repair-UnprioritizedShimPath {
  param(
    [string]$BaseDir,
    [string]$AutoDir,
    [string]$Scope,
    [switch]$OnlyIfPresent,
    [switch]$BestEffort
  )
  $isMachine = ($Scope -eq 'Machine')
  $hive = if ($isMachine) { [Microsoft.Win32.Registry]::LocalMachine } else { [Microsoft.Win32.Registry]::CurrentUser }
  $subKey = if ($isMachine) { 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment' } else { 'Environment' }

  $readKey = $hive.OpenSubKey($subKey, $false)
  if (-not $readKey) {
    if ($BestEffort) { return }
    throw "Cannot open registry key for $Scope PATH."
  }
  $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString
  $current = ''
  try {
    try {
      $kind = $readKey.GetValueKind('Path')
      $current = [string]$readKey.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    } catch {
      $current = ''
    }
  } finally {
    $readKey.Close()
  }

  $wantBase = Normalize-PathEntry $BaseDir
  $wantAuto = Normalize-PathEntry $AutoDir
  $parts = @($current -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })

  $baseIdx = -1; $autoIdx = -1; $baseCount = 0; $autoCount = 0
  for ($i = 0; $i -lt $parts.Count; $i++) {
    $n = Normalize-PathEntry $parts[$i]
    if ($n -eq $wantBase) { if ($baseIdx -eq -1) { $baseIdx = $i }; $baseCount++ }
    if ($n -eq $wantAuto) { if ($autoIdx -eq -1) { $autoIdx = $i }; $autoCount++ }
  }

  if ($OnlyIfPresent -and $baseCount -eq 0 -and $autoCount -eq 0) {
    return
  }

  $alreadyTop = ($baseIdx -eq 0) -and ($autoIdx -eq 1) -and ($baseCount -eq 1) -and ($autoCount -eq 1)
  if ($alreadyTop) {
    if (-not $OnlyIfPresent) {
      Write-Host "Already at top of $Scope PATH: $BaseDir ; $AutoDir"
    }
    return
  }

  $wasPresentUnprioritized = ($baseCount -gt 0) -or ($autoCount -gt 0)
  $entries = Get-PreferredPathEntries $BaseDir $AutoDir $Scope $kind
  $rest = @($parts | Where-Object {
    $n = Normalize-PathEntry $_
    ($n -ne $wantBase) -and ($n -ne $wantAuto)
  })
  $ordered = @($entries[0], $entries[1]) + $rest
  $newValue = $ordered -join ';'

  try {
    $writeKey = $hive.OpenSubKey($subKey, $true)
    if (-not $writeKey) { throw "Cannot open $Scope PATH registry key for write." }
    try {
      $writeKey.SetValue('Path', $newValue, $kind)
    } finally {
      $writeKey.Close()
    }
    Broadcast-EnvironmentChange
    if ($wasPresentUnprioritized) {
      Write-Host "Detected unprioritized $Scope shim PATH (base idx=$baseIdx count=$baseCount, auto idx=$autoIdx count=$autoCount); corrected to top of $Scope PATH (indices 0 and 1): $($entries[0]);$($entries[1])"
    } else {
      Write-Host "Placed at top of $Scope PATH (in-place, no setx): $($entries[0]);$($entries[1])"
    }
  } catch {
    if ($BestEffort) {
      Write-Warning "Detected unprioritized $Scope shim PATH (base idx=$baseIdx, auto idx=$autoIdx) but could not update without elevation. Run elevated: pathman shim ensure-path --scope=$($Scope.ToLowerInvariant())"
      return
    }
    throw
  }
}

function Ensure-ShimDirsOnPath {
  param([string]$BaseDir, [string]$AutoDir, [string]$Scope)
  New-Item -ItemType Directory -Force -Path $BaseDir | Out-Null
  New-Item -ItemType Directory -Force -Path $AutoDir | Out-Null
  Repair-UnprioritizedShimPath -BaseDir $BaseDir -AutoDir $AutoDir -Scope $Scope

  # Also detect and repair unprioritized canonical shim paths in the sibling scope if already present
  if ($Scope -eq 'User' -and $env:ProgramData) {
    $machBase = [IO.Path]::GetFullPath((Join-Path $env:ProgramData 'osh\bin'))
    Repair-UnprioritizedShimPath -BaseDir $machBase -AutoDir (Join-Path $machBase 'auto') -Scope 'Machine' -OnlyIfPresent -BestEffort
  } elseif ($Scope -eq 'Machine' -and $env:USERPROFILE -and ($env:USERPROFILE -notmatch '(?i)\\systemprofile$')) {
    $userBase = [IO.Path]::GetFullPath((Join-Path $env:USERPROFILE '.local\bin'))
    Repair-UnprioritizedShimPath -BaseDir $userBase -AutoDir (Join-Path $userBase 'auto') -Scope 'User' -OnlyIfPresent -BestEffort
  }
}

function Deploy-Dispatcher([string]$Stub, [string]$Dest) {
  if (Test-Path $Dest) {
    try {
      $hStub = (Get-FileHash -Algorithm SHA256 -Path $Stub).Hash
      $hDest = (Get-FileHash -Algorithm SHA256 -Path $Dest).Hash
      if ($hStub -and ($hStub -eq $hDest)) { return }
    } catch {}
  }
  $tmp = "$Dest.$PID.tmp"
  if (Test-Path $tmp) { Remove-Item -Force $tmp -ErrorAction SilentlyContinue }
  try {
    New-Item -ItemType HardLink -Path $tmp -Target $Stub | Out-Null
  } catch {
    Copy-Item -Force $Stub $tmp
  }
  Move-Item -Force $tmp $Dest
}

function Test-SameTargetPath([string]$a, [string]$b) {
  if ([string]::IsNullOrWhiteSpace($a) -or [string]::IsNullOrWhiteSpace($b)) { return $false }
  try {
    return ([IO.Path]::GetFullPath($a)).TrimEnd('\') -ieq ([IO.Path]::GetFullPath($b)).TrimEnd('\')
  } catch {
    return $a.Trim() -ieq $b.Trim()
  }
}

$dir = Get-CanonicalShimDir -Scope $Scope -Override $ShimDir
$manifestPath = Join-Path $dir ($Command + '.shim.kdl')
$shimBin = Join-Path $dir ($Command + '.exe')

if ($Action -eq 'RepairPath') {
  Ensure-ShimDirsOnPath -BaseDir $dir -AutoDir (Join-Path $dir 'auto') -Scope $Scope
  exit 0
}

if ($Action -eq 'Unregister') {
  if (-not (Test-Path $manifestPath) -and -not (Test-Path $shimBin)) {
    Write-Host "Shim not found: $Command"
    exit 0
  }
  if (Test-Path $manifestPath) {
    $existing = Read-ShimManifest $manifestPath
    if ($existing.owner -and $existing.owner -ne $Owner -and -not $Force) {
      throw "Refusing to remove shim '$Command' (SH-12): owned by '$($existing.owner)', not '$Owner'. Pass -Force to override."
    }
    $pkgExplicit = $PSBoundParameters.ContainsKey('Package') -and -not [string]::IsNullOrWhiteSpace($Package)
    if ($pkgExplicit -and -not [string]::IsNullOrWhiteSpace($existing.package) -and ($existing.package -ne $Package) -and -not $Force) {
      $rootPrefix = ([IO.Path]::GetFullPath($PSScriptRoot)).TrimEnd('\') + '\'
      $sameInstallDir = $false
      if (-not [string]::IsNullOrWhiteSpace($existing.target)) {
        try {
          $sameInstallDir = ([IO.Path]::GetFullPath($existing.target)).StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)
        } catch {}
      }
      if (-not $sameInstallDir) {
        throw "Refusing to remove shim '$Command' (SH-12): registered to package '$($existing.package)', not '$Package'. Pass -Force to override."
      }
    }
    Remove-Item -Force $manifestPath
  }
  if (Test-Path $shimBin) { Remove-Item -Force $shimBin }
  Write-Host "Removed shim '$Command' from $dir"
  exit 0
}

if ([string]::IsNullOrWhiteSpace($TargetExe)) { throw 'TargetExe is required for -Action Register.' }
if (-not (Test-Path $TargetExe) -or -not (Test-Path $TargetExe -PathType Leaf)) {
  throw "Target executable does not exist: $TargetExe"
}
$absTarget = (Resolve-Path $TargetExe).Path

if ([string]::IsNullOrWhiteSpace($StubExe)) {
  $defaultStub = Join-Path $PSScriptRoot 'osh-shim.exe'
  if (Test-Path $defaultStub) { $StubExe = $defaultStub }
}
if ([string]::IsNullOrWhiteSpace($StubExe) -or -not (Test-Path $StubExe)) {
  throw "Immutable Windows dispatcher stub osh-shim.exe not found (SH-3): '$StubExe'."
}
$absStub = (Resolve-Path $StubExe).Path

if ([string]::IsNullOrWhiteSpace($PackageVersion)) {
  try {
    $PackageVersion = [Diagnostics.FileVersionInfo]::GetVersionInfo($absTarget).ProductVersion
  } catch { $PackageVersion = '' }
  if ([string]::IsNullOrWhiteSpace($PackageVersion)) { $PackageVersion = '0.0.0' }
}

if (Test-Path $manifestPath) {
  $existing = Read-ShimManifest $manifestPath
  $sameTarget = Test-SameTargetPath $existing.target $absTarget
  $sameOwner = $sameTarget -or (($existing.owner -eq $Owner) -and (($existing.package -eq $Package) -or [string]::IsNullOrWhiteSpace($Package)))
  if (-not $sameOwner -and -not $Force) {
    Write-Error "Shim conflict (SH-11): '$Command' is already owned by owner='$($existing.owner)' package='$($existing.package)' (target: $($existing.target)). Re-run with -Force to override."
    exit 2
  }
} elseif ((Test-Path $shimBin) -and -not $Force) {
  Write-Error "Shim conflict (SH-11): untracked binary already exists at '$shimBin'. Re-run with -Force to override."
  exit 2
}

New-Item -ItemType Directory -Force -Path $dir | Out-Null
$hash = (Get-FileHash -Algorithm SHA256 -Path $absTarget).Hash.ToLowerInvariant()

Deploy-Dispatcher -Stub $absStub -Dest $shimBin

$kdl = @"
shim version=1 {
    command "$(Escape-Kdl $Command)"
    target "$(Escape-Kdl $absTarget)"
    owner "$(Escape-Kdl $Owner)"
    package "$(Escape-Kdl $Package)"
    package-version "$(Escape-Kdl $PackageVersion)"
    working-dir "inherit"
    sha256 "$(Escape-Kdl $hash)"
}
"@
Write-Utf8NoBomAtomic $manifestPath ($kdl.Replace("`r`n", "`n"))

if (-not $SkipPath -and -not $ShimDir) {
  Ensure-ShimDirsOnPath -BaseDir $dir -AutoDir (Join-Path $dir 'auto') -Scope $Scope
}

Write-Host "Registered SH-n shim '$Command' -> $absTarget"
PS1", cmd, own, pkg);
}

/// Emit drop-in installer-builder scaffolding templates for SH-n adoption (SH-15).
string emitShimTemplate(string fmt, string commandName = "mytool", string pkgName = "Org.MyTool")
{
    string f = fmt.strip().toLower();
    string safeId = sanitizeIdentifier(commandName);
    if (f == "inno")
    {
        return format(q"TMPL
; FreeCLI CLI Shims (SH-n) - Inno Setup drop-in snippet
; Registers '%s' in %%USERPROFILE%%\.local\bin instead of appending {app} to PATH.
; Ship osh-shim.exe and register-osh-shim.ps1 (generated via `ibex shim emit-template pwsh`) alongside your app.
[Files]
Source: "osh-shim.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "register-osh-shim.ps1"; DestDir: "{app}"; Flags: ignoreversion

[Run]
Filename: "{sys}\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File ""{app}\register-osh-shim.ps1"" -Action Register -Command ""%s"" -TargetExe ""{app}\%s.exe"" -StubExe ""{app}\osh-shim.exe"" -Owner ""inno"" -Package ""%s"" -Scope User"; Flags: runhidden waituntilterminated

[UninstallRun]
Filename: "{sys}\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File ""{app}\register-osh-shim.ps1"" -Action Unregister -Command ""%s"" -Owner ""inno"" -Package ""%s"" -Scope User"; Flags: runhidden waituntilterminated; RunOnceId: "UnregisterOshShim_%s"
TMPL", commandName, commandName, commandName, pkgName, commandName, pkgName, safeId);
    }
    if (f == "nsis")
    {
        return format(q"TMPL
; FreeCLI CLI Shims (SH-n) - NSIS drop-in macros
; Registers '%s' via %%USERPROFILE%%\.local\bin without mutating PATH per app.
; Ship osh-shim.exe and register-osh-shim.ps1 (generated via `ibex shim emit-template pwsh`) in $INSTDIR.
!macro RegisterOshShim CMD TARGET_EXE PKG_ID SCOPE
  nsExec::Exec /TIMEOUT=30000 `"$SYSDIR\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "$INSTDIR\register-osh-shim.ps1" -Action Register -Command "${CMD}" -TargetExe "${TARGET_EXE}" -StubExe "$INSTDIR\osh-shim.exe" -Owner "nsis" -Package "${PKG_ID}" -Scope ${SCOPE}`
  Pop $0
!macroend

!macro UnregisterOshShim CMD SCOPE
  nsExec::Exec /TIMEOUT=30000 `"$SYSDIR\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "$INSTDIR\register-osh-shim.ps1" -Action Unregister -Command "${CMD}" -Owner "nsis" -Scope ${SCOPE}`
  Pop $0
!macroend

; Install usage:   !insertmacro RegisterOshShim "%s" "$INSTDIR\%s.exe" "%s" "User"
; Uninstall usage: !insertmacro UnregisterOshShim "%s" "User"
TMPL", commandName, commandName, commandName, pkgName, commandName);
    }
    if (f == "wix" || f == "msi")
    {
        auto cmdXml = escapeXmlAttr(commandName);
        auto pkgXml = escapeXmlAttr(pkgName);
        return format(q"TMPL
<?xml version="1.0" encoding="utf-8"?>
<!-- FreeCLI CLI Shims (SH-n) - WiX / MSI deferred CustomAction fragment -->
<!-- Registers '%s' via %%ProgramData%%\osh\bin (Machine scope) without appending INSTALLDIR to PATH. -->
<Wix xmlns="http://schemas.microsoft.com/wix/2006/wi">
  <Fragment>
    <CustomAction Id="RegisterOshShim_%s"
                  Directory="INSTALLDIR"
                  Execute="deferred"
                  Impersonate="no"
                  Return="ignore"
                  ExeCommand="&quot;[SystemFolder]WindowsPowerShell\v1.0\powershell.exe&quot; -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File &quot;[INSTALLDIR]register-osh-shim.ps1&quot; -Action Register -Command &quot;%s&quot; -TargetExe &quot;[INSTALLDIR]%s.exe&quot; -StubExe &quot;[INSTALLDIR]osh-shim.exe&quot; -Owner &quot;msi&quot; -Package &quot;%s&quot; -Scope Machine" />
    <CustomAction Id="UnregisterOshShim_%s"
                  Directory="INSTALLDIR"
                  Execute="deferred"
                  Impersonate="no"
                  Return="ignore"
                  ExeCommand="&quot;[SystemFolder]WindowsPowerShell\v1.0\powershell.exe&quot; -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File &quot;[INSTALLDIR]register-osh-shim.ps1&quot; -Action Unregister -Command &quot;%s&quot; -Owner &quot;msi&quot; -Package &quot;%s&quot; -Scope Machine" />
    <InstallExecuteSequence>
      <Custom Action="RegisterOshShim_%s" After="InstallFiles">NOT REMOVE</Custom>
      <Custom Action="UnregisterOshShim_%s" Before="RemoveFiles">REMOVE="ALL"</Custom>
    </InstallExecuteSequence>
  </Fragment>
</Wix>
TMPL", cmdXml, safeId, cmdXml, cmdXml, pkgXml, safeId, cmdXml, pkgXml, safeId, safeId);
    }
    if (f == "pwsh" || f == "powershell")
    {
        return emitRegisterOshShimPs1(commandName, pkgName, "powershell");
    }
    throw new Exception("Unknown template format '" ~ fmt ~ "'. Supported: inno, nsis, wix, pwsh.");
}

version (Windows)
{
    import core.sys.windows.windows : CreateHardLinkW, MoveFileExW, MOVEFILE_REPLACE_EXISTING;
    import std.utf : toUTF16z;

    private void deployWindowsStub(string stubPath, string destPath)
    {
        if (exists(destPath))
        {
            if (sha256File(destPath) == sha256File(stubPath))
                return;
        }
        import std.conv : to;
        string tmp = destPath ~ "." ~ to!string(thisProcessID) ~ ".tmp";
        if (exists(tmp))
            remove(tmp);
        scope (failure)
        {
            if (exists(tmp))
                remove(tmp);
        }
        // Prefer NTFS/ReFS hardlink to identical signed stub (zero extra disk, identical PE hash);
        // fall back to copy across volumes.
        if (!CreateHardLinkW(toUTF16z(tmp), toUTF16z(stubPath), null))
        {
            copy(stubPath, tmp);
        }
        if (!MoveFileExW(toUTF16z(tmp), toUTF16z(destPath), MOVEFILE_REPLACE_EXISTING))
        {
            if (exists(destPath))
                remove(destPath);
            rename(tmp, destPath);
        }
    }
}

private string escapeKdl(string s) pure @safe
{
    return s.replace(`\`, `\\`).replace(`"`, `\"`).replace("\n", `\n`).replace("\r", `\r`).replace("\t", `\t`);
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

unittest
{
    assert(isCanonicalCommandName("perfalyzer"));
    assert(isCanonicalCommandName("synapseq"));
    assert(normalizeCommandName("rundock.exe") == "rundock");
    assert(normalizeCommandName("python3.12") == "python3.12");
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
    assert(kdl.canFind(`target "Z:\\code\\perfalyzer\\bin\\perfalyzer.exe"`));
    assert(kdl.canFind(`owner "ibex"`));

    // Verify templates use safe KDL escaping / register-osh-shim.ps1 and deferred WiX actions
    auto innoT = emitShimTemplate("inno", "demo", "DevCentr.Demo");
    assert(innoT.canFind("register-osh-shim.ps1"));
    assert(innoT.canFind("[UninstallRun]"));
    auto nsisT = emitShimTemplate("nsis", "demo", "DevCentr.Demo");
    assert(nsisT.canFind("UnregisterOshShim"));
    assert(nsisT.canFind("/TIMEOUT="));
    assert(nsisT.canFind("Pop $0"));
    auto wixT = emitShimTemplate("wix", "chat-atlas", "DevCentr.ChatAtlas");
    assert(wixT.canFind(`Execute="deferred"`));
    assert(wixT.canFind(`Id="RegisterOshShim_chat_atlas"`));
    assert(wixT.canFind(`[SystemFolder]WindowsPowerShell`));
    auto pwshT = emitShimTemplate("pwsh", "o'tool", "DevCentr.O'Demo");
    assert(pwshT.canFind("Write-Utf8NoBomAtomic"));
    assert(pwshT.canFind("Ensure-ShimDirsOnPath"));
    assert(pwshT.canFind("Repair-UnprioritizedShimPath"));
    assert(pwshT.canFind("RepairPath"));
    assert(pwshT.canFind(`%USERPROFILE%\.local\bin\auto`));
    assert(pwshT.canFind("Test-SameTargetPath"));
    assert(pwshT.canFind("$sameOwner = $sameTarget -or"));
    assert(pwshT.canFind("[string]$Command = 'o''tool'"));
    assert(pwshT.canFind("[string]$Package = 'DevCentr.O''Demo'"));
    assert(pwshT.canFind("Get-FileHash -Algorithm SHA256 -Path $Dest"));
    assert(!pwshT.canFind("Set-Content -Encoding UTF8"));

    import std.exception : assertThrown;
    assertThrown!Exception(unregisterShim(`..\evil`, "ibex"));
}
