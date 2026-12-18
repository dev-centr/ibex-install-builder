module easyinstaller.plugins.msi_msix;

import easyinstaller.plugin;
import easyinstaller.project : CliShimSpec, InstallerProject, effectiveShims, extra;
import easyinstaller.shim_registry : stageOshShimAssets;
import std.array : appender, replace, split;
import std.digest.sha : sha256Of;
import std.file : exists, mkdirRecurse, write;
import std.format : format, formattedWrite;
import std.json : JSONValue;
import std.path : baseName, buildNormalizedPath, buildPath, dirName;
import std.process : environment, executeShell;
import std.string : strip, toLower;

string findMsiGenerator()
{
    auto env = environment.get("MSI_GENERATOR", "");
    if (env.length && exists(env))
        return env;
    auto w = which("msi-generator");
    if (w.length)
        return w;
    version (Windows)
    {
        auto exeDir = thisExeDir();
        string[] candidates = [
            buildNormalizedPath(buildPath(exeDir, "..", "msi-generator", "msi-generator.exe")),
            buildNormalizedPath(buildPath(exeDir, "..", "..", "msi-generator", "msi-generator.exe")),
        ];
        foreach (c; candidates)
            if (exists(c))
                return c;
    }
    return "";
}

private string thisExeDir()
{
    import std.file : thisExePath;
    return dirName(thisExePath());
}

/// Derive a stable RFC 4122-formatted UUID string from `seed` (avoids colliding dummy GUIDs across apps).
string deterministicGuid(string seed) pure @safe
{
    auto digest = sha256Of(cast(const(ubyte)[]) seed);
    ubyte[16] b = digest[0 .. 16];
    b[6] = cast(ubyte)((b[6] & 0x0F) | 0x50); // version 5
    b[8] = cast(ubyte)((b[8] & 0x3F) | 0x80); // RFC 4122 variant
    return format("%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
        b[0], b[1], b[2], b[3],
        b[4], b[5],
        b[6], b[7],
        b[8], b[9],
        b[10], b[11], b[12], b[13], b[14], b[15]);
}

/// Normalize semver strings like `v1.2.3-beta.1` into strictly numeric 4-part `A.B.C.D`.
string normalizeFourPartVersion(string v) pure @safe
{
    auto s = v.strip();
    if (s.length && (s[0] == 'v' || s[0] == 'V'))
        s = s[1 .. $];
    // Strip pre-release or build metadata (-alpha, +build)
    foreach (i, char c; s)
    {
        if (c == '-' || c == '+')
        {
            s = s[0 .. i];
            break;
        }
    }
    auto parts = s.split(".");
    string[4] nums = ["0", "0", "0", "0"];
    foreach (idx; 0 .. 4)
    {
        if (idx >= parts.length)
            break;
        string digits;
        foreach (char c; parts[idx])
        {
            if (c >= '0' && c <= '9')
                digits ~= c;
            else
                break;
        }
        nums[idx] = digits.length ? digits : "0";
    }
    return nums[0] ~ "." ~ nums[1] ~ "." ~ nums[2] ~ "." ~ nums[3];
}

abstract class MsiGeneratorBackedPlugin : InstallerPlugin
{
    abstract string packageType(); // msi | msix

    string[] targets() { return ["windows"]; }
    bool canBuild() { return findMsiGenerator().length > 0; }
    string detectTool() { return findMsiGenerator(); }
    string guiName() { return "msi-generator (CLI engine)"; }
    string guiInstallUrl() { return "https://github.com/dev-centr/msi-generator/releases"; }
    string guiDetectHint() { return "Put msi-generator on PATH or set MSI_GENERATOR"; }
    string detectGui() { return ""; }
    string installPlaybook() { return "install-msi-generator.cmk"; }
    ExtraField[] extrasSchema()
    {
        return [
            ExtraField("productCode", "string", "(auto UUID)", "MSI ProductCode GUID (default: deterministic from id+version)"),
            ExtraField("upgradeCode", "string", "(auto UUID)", "MSI UpgradeCode GUID (default: deterministic from id)"),
        ];
    }
    string designerSource(const ref InstallerProject project, string outDir)
    {
        return buildPath(outDir, project.name ~ "-" ~ packageType() ~ "-spec.json");
    }

    string emitSources(const ref InstallerProject project, string outDir)
    {
        if (!exists(outDir))
            mkdirRecurse(outDir);

        auto specPath = buildPath(outDir, project.name ~ "-" ~ packageType() ~ "-spec.json");
        auto exe = project.exe.length ? project.exe : "";
        auto productCode = extra(project, "productCode", deterministicGuid("product:" ~ project.id ~ "@" ~ project.version_));
        auto upgradeCode = extra(project, "upgradeCode", deterministicGuid("upgrade:" ~ project.id));
        auto compGuid = deterministicGuid("component:MainComponent:" ~ project.id);
        auto shims = effectiveShims(project);
        auto scopeArg = (project.shimScope.toLower == "machine") ? "Machine" : "User";

        // Build ProductSpec JSON matching msi-generator's msidb.spec.ProductSpec exactly.
        JSONValue root = JSONValue.emptyObject;
        root["name"] = JSONValue(project.name);
        root["manufacturer"] = JSONValue(project.publisher);
        root["productVersion"] = JSONValue(normalizeFourPartVersion(project.version_));
        root["productCode"] = JSONValue(productCode);
        root["upgradeCode"] = JSONValue(upgradeCode);

        JSONValue rootFolder = JSONValue.emptyObject;
        rootFolder["id"] = JSONValue("INSTALLDIR");
        rootFolder["name"] = JSONValue(project.name);
        rootFolder["parentId"] = JSONValue("");
        rootFolder["subfolders"] = JSONValue.emptyArray;
        root["rootFolder"] = rootFolder;

        JSONValue filesArr = JSONValue.emptyArray;
        if (exe.length)
        {
            JSONValue f = JSONValue.emptyObject;
            f["id"] = JSONValue("MainExe");
            f["sourcePath"] = JSONValue(exe.replace(`\`, `/`));
            f["targetName"] = JSONValue(baseName(exe));
            filesArr.array ~= f;
        }

        string[] notes = ["Wrote " ~ specPath];
        if (shims.length > 0)
        {
            auto staged = stageOshShimAssets(outDir, shims[0].command, project.id);
            JSONValue regFile = JSONValue.emptyObject;
            regFile["id"] = JSONValue("OshShimScript");
            regFile["sourcePath"] = JSONValue(staged.scriptPath.replace(`\`, `/`));
            regFile["targetName"] = JSONValue("register-osh-shim.ps1");
            filesArr.array ~= regFile;

            if (staged.stubPath.length > 0)
            {
                JSONValue stubFile = JSONValue.emptyObject;
                stubFile["id"] = JSONValue("OshShimStub");
                stubFile["sourcePath"] = JSONValue(staged.stubPath.replace(`\`, `/`));
                stubFile["targetName"] = JSONValue("osh-shim.exe");
                filesArr.array ~= stubFile;
            }

            // Also emit a ready-to-include WiX deferred CustomAction fragment for SH-15 conformance.
            auto wxsPath = buildPath(outDir, project.name ~ "-osh-shim.wxs");
            write(wxsPath, buildWixShimFragment(project, shims, scopeArg));
            notes ~= "Wrote " ~ wxsPath;
        }

        JSONValue comp = JSONValue.emptyObject;
        comp["id"] = JSONValue("MainComponent");
        comp["guid"] = JSONValue(compGuid);
        comp["directoryId"] = JSONValue("INSTALLDIR");
        comp["files"] = filesArr;
        comp["registryEntries"] = JSONValue.emptyArray;

        JSONValue comps = JSONValue.emptyArray;
        comps.array ~= comp;
        root["components"] = comps;

        JSONValue feat = JSONValue.emptyObject;
        feat["id"] = JSONValue("Complete");
        feat["title"] = JSONValue("Complete");
        feat["description"] = JSONValue(project.description.length ? project.description : project.name);
        feat["level"] = JSONValue(1);
        JSONValue compIds = JSONValue.emptyArray;
        compIds.array ~= JSONValue("MainComponent");
        feat["componentIds"] = compIds;

        JSONValue feats = JSONValue.emptyArray;
        feats.array ~= feat;
        root["features"] = feats;

        write(specPath, root.toPrettyString() ~ "\n");
        import std.array : join;
        return notes.join("\n");
    }

    string build(const ref InstallerProject project, string outDir)
    {
        auto msg = emitSources(project, outDir);
        auto tool = findMsiGenerator();
        if (!tool.length)
            throw new Exception(msg ~ "\nmsi-generator not found — " ~ guiDetectHint());
        auto ext = packageType() == "msi" ? ".msi" : ".msix";
        auto outFile = buildPath(outDir, project.name ~ "-" ~ project.version_ ~ ext);
        auto specPath = buildPath(outDir, project.name ~ "-" ~ packageType() ~ "-spec.json");

        string cmd;
        if (packageType() == "msix" && project.exe.length)
        {
            cmd = `"` ~ tool ~ `" --type=msix`
                ~ ` --name="` ~ project.name ~ `"`
                ~ ` --id="` ~ project.id ~ `"`
                ~ ` --version="` ~ normalizeFourPartVersion(project.version_) ~ `"`
                ~ ` --publisher="` ~ project.publisher ~ `"`
                ~ ` --exe="` ~ project.exe ~ `"`
                ~ ` --output="` ~ outFile ~ `"`;
        }
        else
        {
            cmd = `"` ~ tool ~ `" --type=` ~ packageType()
                ~ ` --spec="` ~ specPath ~ `" --output="` ~ outFile ~ `"`;
        }

        auto r = executeShell(cmd);
        if (r.status != 0)
            throw new Exception(msg ~ "\nmsi-generator failed (exit " ~ toStr(r.status) ~ "):\n" ~ r.output);
        return msg ~ "\n" ~ r.output ~ "\nOutput: " ~ outFile;
    }

    private string buildWixShimFragment(const ref InstallerProject project, const(CliShimSpec)[] shims, string scopeArg)
    {
        auto sb = appender!string();
        sb.formattedWrite("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n");
        sb.formattedWrite("<!-- FreeCLI CLI Shims (SH-n) deferred CustomAction fragment for %s -->\n", project.name);
        sb.formattedWrite("<Wix xmlns=\"http://schemas.microsoft.com/wix/2006/wi\">\n");
        sb.formattedWrite("  <Fragment>\n");
        foreach (s; shims)
        {
            auto targetWin = s.target.replace("/", `\`);
            auto imp = (scopeArg == "Machine") ? "no" : "yes";
            sb.formattedWrite(
                "    <CustomAction Id=\"RegisterOshShim_%s\" Directory=\"INSTALLDIR\" Execute=\"deferred\" Impersonate=\"%s\" Return=\"ignore\" ExeCommand=\"powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File &quot;[INSTALLDIR]register-osh-shim.ps1&quot; -Action Register -Command &quot;%s&quot; -TargetExe &quot;[INSTALLDIR]%s&quot; -StubExe &quot;[INSTALLDIR]osh-shim.exe&quot; -Owner &quot;ibex&quot; -Package &quot;%s&quot; -PackageVersion &quot;%s&quot; -Scope %s\" />\n",
                s.command, imp, s.command, targetWin, project.id, project.version_, scopeArg
            );
            sb.formattedWrite(
                "    <CustomAction Id=\"UnregisterOshShim_%s\" Directory=\"INSTALLDIR\" Execute=\"deferred\" Impersonate=\"%s\" Return=\"ignore\" ExeCommand=\"powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File &quot;[INSTALLDIR]register-osh-shim.ps1&quot; -Action Unregister -Command &quot;%s&quot; -Owner &quot;ibex&quot; -Scope %s\" />\n",
                s.command, imp, s.command, scopeArg
            );
        }
        sb.formattedWrite("    <InstallExecuteSequence>\n");
        foreach (s; shims)
        {
            sb.formattedWrite("      <Custom Action=\"RegisterOshShim_%s\" After=\"InstallFiles\">NOT REMOVE</Custom>\n", s.command);
            sb.formattedWrite("      <Custom Action=\"UnregisterOshShim_%s\" Before=\"RemoveFiles\">REMOVE=\"ALL\"</Custom>\n", s.command);
        }
        sb.formattedWrite("    </InstallExecuteSequence>\n");
        sb.formattedWrite("  </Fragment>\n");
        sb.formattedWrite("</Wix>\n");
        return sb.data;
    }
}

private string toStr(int n)
{
    import std.conv : to;
    return to!string(n);
}

final class MsiPlugin : MsiGeneratorBackedPlugin
{
    string id() { return "msi"; }
    string displayName() { return "MSI (msi-generator)"; }
    override string packageType() { return "msi"; }
}

final class MsixPlugin : MsiGeneratorBackedPlugin
{
    string id() { return "msix"; }
    string displayName() { return "MSIX (msi-generator)"; }
    override string packageType() { return "msix"; }
}

shared static this()
{
    registerBuiltin(new MsiPlugin());
    registerBuiltin(new MsixPlugin());
}

unittest
{
    import std.json : parseJSON;
    import std.file : readText, rmdirRecurse, tempDir;
    import std.algorithm : canFind;

    assert(normalizeFourPartVersion("v1.2.3-beta.1") == "1.2.3.0");
    assert(normalizeFourPartVersion("2.0") == "2.0.0.0");
    assert(deterministicGuid("a") != deterministicGuid("b"));
    assert(deterministicGuid("a") == deterministicGuid("a"));

    auto tmp = buildPath(tempDir(), "ibex-msi-test");
    if (exists(tmp)) rmdirRecurse(tmp);
    mkdirRecurse(tmp);
    scope (exit) if (exists(tmp)) rmdirRecurse(tmp);

    InstallerProject p;
    p.rootDir = tmp;
    p.name = "DemoMsi";
    p.id = "org.devcentr.demomsi";
    p.version_ = "0.3.1-rc1";
    p.publisher = "DevCentr";
    p.exe = "demo.exe";
    p.addToPath = true;

    auto plug = new MsiPlugin();
    auto outDir = buildPath(tmp, "dist");
    plug.emitSources(p, outDir);
    auto spec = parseJSON(readText(buildPath(outDir, "DemoMsi-msi-spec.json")));
    assert(spec["productVersion"].str == "0.3.1.0");
    assert(spec["rootFolder"]["id"].str == "INSTALLDIR");
    assert(spec["components"][0]["files"][0]["targetName"].str == "demo.exe");
    assert(spec["features"][0]["componentIds"][0].str == "MainComponent");
    auto wxs = readText(buildPath(outDir, "DemoMsi-osh-shim.wxs"));
    assert(wxs.canFind(`Execute="deferred"`));
}
