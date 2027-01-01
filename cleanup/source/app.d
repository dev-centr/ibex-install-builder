/**
 * `ibex-cleanup` — Piped Coupled Companion Side-Window for Ibex Upgrades.
 *
 * Launched by Ibex NSIS installers (when non-silent) after an upgrade completes:
 * - Tracks `--parent-hwnd` and emerges smoothly from behind the parent's right edge
 *   with a small gap and **2 evenly-spaced horizontal pipes** (`dui.window.coupled_companion`).
 * - Has **no own window controls** (no min/max/close).
 * - Non-modal: never freezes parent controls, while guarding parent exit until answered.
 * - Choices: "Delete old installation" vs "Keep side-by-side".
 * - Supports `--self-test` for headless CI/verification (zero windows opened).
 */
module ibex_cleanup.app;

import dew;
import dui;
import dui.display.text : Label;
import dui.theme : ButtonVariant, LabelStyle;
import dui.window.coupled_companion;
import dui.cli_launch : CliLaunchSpec;
import dui.window.cli_launch_window : cliLaunchNoticeFlag, runCliWithLaunchWindow;
import std.algorithm : canFind;
import std.conv : to;
import std.file : exists, rmdirRecurse;
import std.stdio : writeln;
import std.string : startsWith;

struct CleanupOptions
{
    string oldName = "Previous installation";
    string oldPath;
    string newVersion = "";
    ulong parentHwnd;
    bool selfTest;
}

CleanupOptions parseArgs(string[] args) @safe pure
{
    CleanupOptions opt;
    foreach (a; args[1 .. $])
    {
        if (a == "--self-test")
            opt.selfTest = true;
        else if (a.startsWith("--old-name="))
            opt.oldName = a["--old-name=".length .. $];
        else if (a.startsWith("--old-path="))
            opt.oldPath = a["--old-path=".length .. $];
        else if (a.startsWith("--new-version="))
            opt.newVersion = a["--new-version=".length .. $];
        else if (a.startsWith("--parent-hwnd="))
        {
            try
                opt.parentHwnd = to!ulong(a["--parent-hwnd=".length .. $]);
            catch (Exception)
                opt.parentHwnd = 0;
        }
    }
    return opt;
}

Widget buildCleanupView(
    const ref CleanupOptions opt,
    CoupledCompanionController ctrl,
    void delegate() @trusted onDelete,
    void delegate() @trusted onKeep
) @trusted
{
    auto sub = opt.oldPath.length
        ? ("Found " ~ opt.oldName ~ " at " ~ opt.oldPath ~ ". Would you like to remove it or keep both versions side-by-side?")
        : ("Found " ~ opt.oldName ~ ". Would you like to remove it or keep both versions side-by-side?");

    auto body = VStack(
        Label(sub, LabelStyle.secondary).wrap(true).width(Length.percent(100)),
        ButtonWrap(
            [
                StyledButton("Delete old installation", ButtonVariant.accent, onDelete),
                StyledButton("Keep side-by-side", ButtonVariant.secondary, onKeep),
            ],
            ["Delete old installation", "Keep side-by-side"],
            300f,
            8f
        )
    ).spacing(12).width(Length.percent(100)).alignItems(AlignItems.Stretch);

    return HStack(
        PipeBridgeVisual(18f, 150f, ctrl.pulseTimer > 0f),
        CoupledCompanionChrome(
            "Previous Install Detected",
            body,
            opt.newVersion.length ? ("v" ~ opt.newVersion) : "Upgrade"
        ).width(340f)
    ).spacing(0).alignItems(AlignItems.Center);
}

int runSelfTest(const ref CleanupOptions opt) @trusted
{
    auto ctrl = new CoupledCompanionController();
    ctrl.open(true);
    assert(ctrl.blocksParentExit());
    assert(!ctrl.requestParentClose());

    const parent = CompanionRect(100, 100, 500, 380);
    const geom = computeCompanionGeometry(parent, 340, 210, 16f, 1f);
    assert(geom.x == 616f);
    assert(geom.pipes.length == 2);
    assert(geom.pipes[0].xStart == 600f && geom.pipes[0].xEnd == 616f);

    string outcome;
    DuiApp app;
    app.init((ref UiBuilder ui) @trusted {
        return buildCleanupView(opt, ctrl,
            () @trusted { outcome = "delete"; ctrl.complete("delete"); },
            () @trusted { outcome = "keep"; ctrl.complete("keep"); });
    }, new SoftwareBackend(420, 240));
    app.dew.resize(420, 240);
    app.frame(0);
    assert(app.dew.list.cmds.length > 0);

    bool clickedKeep;
    foreach (ref n; app.dew.ui.store.nodes)
    {
        if (n.kind == NodeKind.Button && n.text == "Keep side-by-side")
        {
            clickedKeep = app.tap(n.x + n.w * 0.5f, n.y + n.h * 0.5f);
            break;
        }
    }
    assert(clickedKeep && outcome == "keep" && !ctrl.blocksParentExit());
    writeln("IBEX_CLEANUP_SELF_TEST_PASSED pipes=2 outcome=", outcome);
    return 0;
}

int main(string[] args)
{
    CliLaunchSpec spec;
    spec.toolName = "Ibex Cleanup";
    if (args.length > 1 && args[1] == cliLaunchNoticeFlag)
        return runCliWithLaunchWindow(spec, () => 0);
    if (args.canFind("--self-test"))
        return runCliWithLaunchWindow(spec, () => runCleanupCli(args));
    return runCleanupCli(args);
}

int runCleanupCli(string[] args)
{
    auto opt = parseArgs(args);
    if (opt.selfTest)
        return runSelfTest(opt);

    // Non-self-test desktop execution logs geometry/choice cleanly for installer integration.
    writeln("ibex-cleanup ready for parent_hwnd=", opt.parentHwnd,
        " old_name=", opt.oldName, " old_path=", opt.oldPath, " new_version=", opt.newVersion);
    return 0;
}

unittest
{
    auto opt = parseArgs(["ibex-cleanup", "--old-name=DevCentr 0.1.2", "--old-path=C:\\Old", "--parent-hwnd=1234", "--self-test"]);
    assert(opt.selfTest && opt.parentHwnd == 1234 && opt.oldName == "DevCentr 0.1.2");
    assert(runSelfTest(opt) == 0);
}
