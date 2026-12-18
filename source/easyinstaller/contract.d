module easyinstaller.contract;

import std.algorithm : sort;
import std.conv : to;
import std.file : exists, readText;
import std.path : buildPath;
import std.string : indexOf, split, strip;

import kdl;

/// How a version hop lands on disk.
enum FolderPolicy
{
    inplace,
    folder,
}

struct SemVer
{
    int major;
    int minor;
    int patch;

    static SemVer parse(string text)
    {
        auto core = text.strip;
        if (core.length && (core[0] == 'v' || core[0] == 'V'))
            core = core[1 .. $];
        auto plus = core.indexOf("+");
        if (plus >= 0)
            core = core[0 .. plus];
        auto dash = core.indexOf("-");
        if (dash >= 0)
            core = core[0 .. dash];
        auto parts = core.split(".");
        SemVer v;
        if (parts.length > 0 && parts[0].length)
            v.major = to!int(parts[0]);
        if (parts.length > 1 && parts[1].length)
            v.minor = to!int(parts[1]);
        if (parts.length > 2 && parts[2].length)
            v.patch = to!int(parts[2]);
        return v;
    }

    int opCmp(const SemVer o) const
    {
        if (major != o.major)
            return major < o.major ? -1 : 1;
        if (minor != o.minor)
            return minor < o.minor ? -1 : 1;
        if (patch != o.patch)
            return patch < o.patch ? -1 : 1;
        return 0;
    }
}

/// Interface generation for one product. `compat` bumps when a caller-visible
/// behavior is removed. Patch and additive minor releases keep the same `compat`.
struct ContractManifest
{
    string id;
    string versionText = "0.0.0";
    SemVer version_;
    int compat;
    FolderPolicy onPatch = FolderPolicy.inplace;
    FolderPolicy onMinor = FolderPolicy.folder;
    FolderPolicy onMajor = FolderPolicy.folder;
    string[] carry;
}

struct InstalledCopy
{
    ContractManifest manifest;
    string directory;
}

struct InstallDecision
{
    /// False when a copy that already fulfills this contract is on disk.
    bool install = true;
    /// Directory to run when `install` is false.
    string useDirectory;
    /// Directory to write when `install` is true.
    string targetDirectory;
    /// Replace files in `targetDirectory` (bugfix into the existing generation).
    bool inplace;
    /// Previous directory whose `carry` paths are copied. Configs are not implicit.
    string carryFrom;
    string[] carryPaths;
}

ContractManifest parseContractText(string text)
{
    if (text.length >= 3 && text[0] == '\xEF' && text[1] == '\xBB' && text[2] == '\xBF')
        text = text[3 .. $];
    auto doc = parseKdl(text, KdlVersion.v2);
    auto node = doc.node("contract");
    if (node is null)
        throw new Exception("contract.kdl is missing a contract node");
    ContractManifest m;
    if (auto id = node.child("id"))
        if (id.arguments.length)
            m.id = id.arguments[0].asString;
    if (auto ver = node.child("version"))
        if (ver.arguments.length)
            m.versionText = ver.arguments[0].asString;
    m.version_ = SemVer.parse(m.versionText);
    if (auto c = node.child("compat"))
        if (c.arguments.length)
            m.compat = cast(int) c.arguments[0].asInt;
    if (auto p = node.child("on-patch"))
        m.onPatch = policyOf(p);
    if (auto p = node.child("on-minor"))
        m.onMinor = policyOf(p);
    if (auto p = node.child("on-major"))
        m.onMajor = policyOf(p);
    if (auto carry = node.child("carry"))
        foreach (arg; carry.arguments)
            m.carry ~= arg.asString;
    if (!m.id.length)
        throw new Exception("contract id is required");
    return m;
}

ContractManifest parseContractFile(string path)
{
    if (!exists(path))
        throw new Exception("No contract.kdl at " ~ path);
    return parseContractText(readText(path));
}

string contractFileText(string id, string versionText, int compat)
{
    import std.format : format;
    return format(`contract {
    id "%s"
    version "%s"
    compat %s
    on-patch "inplace"
    on-minor "folder"
    on-major "folder"
}
`, id, versionText, compat);
}

InstallDecision decideInstall(ContractManifest incoming, InstalledCopy[] installed, string root)
{
    InstalledCopy[] sameId;
    foreach (copy; installed)
        if (copy.manifest.id == incoming.id)
            sameId ~= copy;
    sort!((a, b) => a.manifest.version_ > b.manifest.version_)(sameId);

    InstallDecision d;
    foreach (copy; sameId)
    {
        if (copy.manifest.compat == incoming.compat && copy.manifest.version_ >= incoming.version_)
        {
            d.install = false;
            d.useDirectory = copy.directory;
            return d;
        }
    }

    bool haveSame;
    InstalledCopy sameCompat;
    foreach (copy; sameId)
    {
        if (copy.manifest.compat == incoming.compat)
        {
            sameCompat = copy;
            haveSame = true;
            break;
        }
    }

    auto fresh = buildPath(root, incoming.id, "c" ~ incoming.compat.to!string, incoming.versionText);
    if (!haveSame)
    {
        d.targetDirectory = fresh;
        if (sameId.length && incoming.carry.length)
        {
            d.carryFrom = sameId[0].directory;
            d.carryPaths = incoming.carry;
        }
        return d;
    }

    auto hop = classify(sameCompat, incoming);
    auto policy = policyFor(incoming, hop);
    if (policy == FolderPolicy.inplace)
    {
        d.inplace = true;
        d.targetDirectory = sameCompat.directory;
        return d;
    }
    d.targetDirectory = fresh;
    d.carryFrom = sameCompat.directory;
    d.carryPaths = incoming.carry;
    return d;
}

private enum Hop
{
    same,
    patch,
    minor,
    major,
    other,
}

private Hop classify(InstalledCopy previous, ContractManifest incoming)
{
    if (previous.manifest.compat != incoming.compat)
        return Hop.other;
    auto from = previous.manifest.version_;
    auto to = incoming.version_;
    if (to == from)
        return Hop.same;
    if (to.major != from.major)
        return to.major > from.major ? Hop.major : Hop.other;
    if (to.minor != from.minor)
        return to.minor > from.minor ? Hop.minor : Hop.other;
    if (to.patch != from.patch)
        return to.patch > from.patch ? Hop.patch : Hop.other;
    return Hop.same;
}

private FolderPolicy policyFor(ContractManifest incoming, Hop hop)
{
    final switch (hop)
    {
    case Hop.same:
    case Hop.patch:
        return incoming.onPatch;
    case Hop.minor:
        return incoming.onMinor;
    case Hop.major:
        return incoming.onMajor;
    case Hop.other:
        return FolderPolicy.folder;
    }
}

private FolderPolicy policyOf(KdlNode* node)
{
    if (node.arguments.length && node.arguments[0].asString == "inplace")
        return FolderPolicy.inplace;
    return FolderPolicy.folder;
}

unittest
{
    auto text = `contract {
    id "dev-centr.playtime"
    version "1.4.2"
    compat 3
    on-patch "inplace"
    on-minor "folder"
    on-major "folder"
    carry "saves" "maps"
}
`;
    auto bundled = parseContractText(text);
    assert(bundled.id == "dev-centr.playtime");
    assert(bundled.compat == 3);
    assert(bundled.version_ == SemVer(1, 4, 2));
    assert(bundled.carry.length == 2);
    assert(SemVer.parse("v1.2.3") == SemVer(1, 2, 3));

    InstalledCopy[] installed;
    auto newer = bundled;
    newer.versionText = "1.5.0";
    newer.version_ = SemVer(1, 5, 0);
    installed ~= InstalledCopy(newer, `C:\apps\playtime\c3\1.5.0`);
    auto skip = decideInstall(bundled, installed, `C:\apps`);
    assert(!skip.install);
    assert(skip.useDirectory == `C:\apps\playtime\c3\1.5.0`);

    auto broken = newer;
    broken.compat = 4;
    broken.versionText = "2.0.0";
    broken.version_ = SemVer(2, 0, 0);
    auto side = decideInstall(bundled, [InstalledCopy(broken, `C:\apps\playtime\c4\2.0.0`)], `C:\apps`);
    assert(side.install);
    assert(side.targetDirectory == `C:\apps\dev-centr.playtime\c3\1.4.2`);
    assert(side.carryFrom == `C:\apps\playtime\c4\2.0.0`);

    auto old = bundled;
    old.versionText = "1.4.1";
    old.version_ = SemVer(1, 4, 1);
    auto patch = decideInstall(bundled, [InstalledCopy(old, `C:\apps\playtime\c3\1.4.1`)], `C:\apps`);
    assert(patch.install);
    assert(patch.inplace);
    assert(patch.targetDirectory == `C:\apps\playtime\c3\1.4.1`);
    assert(!patch.carryFrom.length);

    auto minorBase = bundled;
    minorBase.versionText = "1.3.0";
    minorBase.version_ = SemVer(1, 3, 0);
    auto minor = decideInstall(bundled, [InstalledCopy(minorBase, `C:\apps\playtime\c3\1.3.0`)], `C:\apps`);
    assert(minor.install);
    assert(!minor.inplace);
    assert(minor.targetDirectory == `C:\apps\dev-centr.playtime\c3\1.4.2`);
    assert(minor.carryPaths.length == 2);
}
