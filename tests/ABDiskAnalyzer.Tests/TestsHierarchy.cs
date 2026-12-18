using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Reflection;
using System.Text.Json;
using System.Threading;
using ABDiskAnalyzer.Controls;
using ABDiskAnalyzer.Infrastructure;
using ABDiskAnalyzer.Models;
using ABDiskAnalyzer.Services.Deletion;
using ABDiskAnalyzer.Services.Settings;
using ABDiskAnalyzer.ViewModels;

namespace ABDiskAnalyzer.Tests;

/// <summary>
/// Directory Explorer hierarchy tests for v1.2.1 (spec §16 areas A–V):
/// hierarchy-preserving sorting, continuation flags, collapse/expand row sets,
/// filtering with ancestor context, in-place tree update after folder removal,
/// root creation timestamps, connection-line setting persistence, update-frequency
/// labels, About-window update-action initialization, and a large deep synthetic
/// structure. The hierarchy logic under test (DirectoryExplorerViewModel) is
/// WPF-independent, so all of these run headless.
/// </summary>
public static partial class Tests
{
    public static void RunHierarchy()
    {
        T47_HierarchyPreservingSorting();
        T48_ContinuationFlags();
        T49_CollapseExpandRowSet();
        T50_FilterAncestorContext();
        T51_FolderRemovalUpdatesTree();
        T52_RootCreationTimestamp();
        T53_ConnectionLineSettingPersistence();
        T54_UpdateFrequencyLabels();
        T55_AboutUpdateActionInit();
        T56_LargeDeepStructure();
        T57_ConnectorChevronRendering();
    }

    // ---------- Shared fixture ----------

    /// <summary>
    /// Builds the synthetic hierarchy used by the sorting/flag tests:
    ///   root\rootfile.txt
    ///   root\alpha\Monthly\sub\a1.txt (5000)      — duplicate name with…
    ///   root\alpha\zeta\z1.txt (200)
    ///   root\Beta\b1.txt (400)
    ///   root\Projects\readme.txt (100)
    ///   root\Projects\Data\d1.txt (900)
    ///   root\Projects\Backups\Monthly\inner\i1.txt (500) + m2.txt (700)
    ///   root\Projects\Backups\Weekly\w1.txt (300)
    /// Two folders named "Monthly" exist under different parents (§16 area E),
    /// and the Projects\Backups\Monthly chain reproduces the global-sort defect
    /// that flattening used to cause (Backups detached from Projects).
    /// </summary>
    private static string BuildHierarchyFixture(string name)
    {
        var root = TestData.Dir(name);
        TestData.MakeFile($@"{name}\rootfile.txt", 50, 1);
        TestData.MakeFile($@"{name}\alpha\Monthly\sub\a1.txt", 5000, 2);
        TestData.MakeFile($@"{name}\alpha\zeta\z1.txt", 200, 3);
        TestData.MakeFile($@"{name}\Beta\b1.txt", 400, 4);
        TestData.MakeFile($@"{name}\Projects\readme.txt", 100, 5);
        TestData.MakeFile($@"{name}\Projects\Data\d1.txt", 900, 6);
        TestData.MakeFile($@"{name}\Projects\Backups\Monthly\inner\i1.txt", 500, 7);
        TestData.MakeFile($@"{name}\Projects\Backups\Monthly\m2.txt", 700, 8);
        TestData.MakeFile($@"{name}\Projects\Backups\Weekly\w1.txt", 300, 9);
        return root;
    }

    private static DirectoryExplorerViewModel ScanExplorer(string rootPath)
    {
        var vm = new DirectoryExplorerViewModel();
        vm.Result = Scan(new ScanOptions { RootPaths = new[] { rootPath } });
        return vm;
    }

    // ---------- Shared invariant checkers ----------

    /// <summary>
    /// Verifies the hierarchy invariants of spec §4 on a flattened row list:
    /// (1) pre-order consistency — every row's Level equals its actual depth in
    /// the parent chain and its parent is the chain node one level above it, so
    /// children are never detached from their parents and identically named
    /// folders under different parents stay distinct (by reference identity);
    /// (2) the continuation-flag invariant (§16 F/G) — for a row at level L,
    /// flags[j-1] is set if and only if a later row exists at level j whose
    /// parent is the row's (j-1)-level ancestor. That is exactly the condition
    /// under which TreeConnectorElement must keep drawing the guide at column j.
    /// </summary>
    private static void AssertHierarchyInvariants(IList<DirectoryRowVM> rows, string what)
    {
        // Pass 1 — pre-order consistency + last-position index per (parent, level).
        var chain = new List<DirectoryNode>();
        var lastInGroup = new Dictionary<(DirectoryNode? Parent, int Level), int>();
        for (int i = 0; i < rows.Count; i++)
        {
            var row = rows[i];
            // The row's level must equal its true depth in the node tree
            // (independently of the maintained chain), and the chain may only
            // shrink when ascending levels — trim BEFORE validating the parent
            // reference, never before an equality check on chain length.
            int depth = 0;
            for (var p = row.Node.Parent; p is not null; p = p.Parent) depth++;
            Harness.AssertEqual(depth, row.Level, $"{what}: row {i} ('{row.Name}') level equals actual depth");
            if (chain.Count > row.Level) chain.RemoveRange(row.Level, chain.Count - row.Level);
            if (row.Level > 0)
                Harness.Assert(ReferenceEquals(row.Node.Parent, chain[row.Level - 1]),
                    $"{what}: row {i} ('{row.Name}') parent is its actual parent node");
            chain.Add(row.Node);
            lastInGroup[(row.Node.Parent, row.Level)] = i;
        }

        // Pass 2 — continuation flags against the visible sibling structure.
        chain.Clear();
        for (int i = 0; i < rows.Count; i++)
        {
            var row = rows[i];
            if (chain.Count > row.Level) chain.RemoveRange(row.Level, chain.Count - row.Level);
            chain.Add(row.Node);
            for (int j = 1; j <= row.Level; j++)
            {
                bool expected = lastInGroup.TryGetValue((chain[j - 1], j), out int idx) && idx > i;
                Harness.AssertEqual(row.AncestorContinuation.IsSet(j - 1), expected,
                    $"{what}: continuation flag at level {j} for row {i} ('{row.Name}')");
            }
        }
    }

    /// <summary>Every sibling group (contiguous run of rows sharing a parent) is sorted.</summary>
    private static void AssertSiblingGroupsSorted(IList<DirectoryRowVM> rows,
        Func<DirectoryRowVM, DirectoryRowVM, int> compare, string what)
    {
        DirectoryNode? lastParent = null;
        var group = new List<DirectoryRowVM>();
        bool first = true;
        foreach (var row in rows)
        {
            if (first || !ReferenceEquals(row.Node.Parent, lastParent))
            {
                CheckGroup(group, compare, what, lastParent);
                group.Clear();
                lastParent = row.Node.Parent;
                first = false;
            }
            group.Add(row);
        }
        CheckGroup(group, compare, what, lastParent);
    }

    private static void CheckGroup(List<DirectoryRowVM> group,
        Func<DirectoryRowVM, DirectoryRowVM, int> compare, string what, DirectoryNode? parent)
    {
        for (int i = 1; i < group.Count; i++)
            Harness.Assert(compare(group[i - 1], group[i]) <= 0,
                $"{what}: sibling group under '{parent?.Name ?? "(root)"}' stays sorted");
    }

    // ---------- T47 ----------
    private static void T47_HierarchyPreservingSorting()
    {
        Harness.Run("T47", "Hierarchy-preserving sorting: children stay under actual parents (§16 A–E, H, J, U)", () =>
        {
            var root = BuildHierarchyFixture("t47");
            var vm = ScanExplorer(root);

            // Default view: root expanded, sorted by LogicalSize descending.
            var rows = vm.Rows.ToList();
            Harness.AssertEqual(4, rows.Count, "default rows: root + 3 root children");
            Harness.AssertEqual(0, rows[0].Level, "root stays at the top");
            AssertHierarchyInvariants(rows, "T47 default");
            AssertSiblingGroupsSorted(rows, (a, b) => b.LogicalSize.CompareTo(a.LogicalSize), "T47 size desc");

            // Root children by size descending: alpha (5200) > Projects (2500) > Beta (400).
            Harness.AssertEqual("alpha,Projects,Beta",
                string.Join(",", rows.Where(r => r.Level == 1).Select(r => r.Name)),
                "root children sorted by size descending");

            // Sort by Name ascending — the Backups\Monthly-under-Projects global-sort
            // reproduction: a flat global sort would interleave Backups/Data/Monthly/
            // Weekly across parents; hierarchy sorting must not.
            vm.SortBy("Name", ListSortDirection.Ascending);
            rows = vm.Rows.ToList();
            AssertHierarchyInvariants(rows, "T47 name asc");
            AssertSiblingGroupsSorted(rows,
                (a, b) => string.Compare(a.Name, b.Name, StringComparison.OrdinalIgnoreCase), "T47 name asc");
            Harness.AssertEqual("alpha,Beta,Projects",
                string.Join(",", rows.Where(r => r.Level == 1).Select(r => r.Name)),
                "root children sorted by name ascending");

            // Expand the Projects → Backups chain; the two identically named
            // "Monthly" folders must stay independently identifiable (§16 E).
            var projects = rows.First(r => r.Level == 1 && r.Name == "Projects");
            vm.ToggleExpand(projects);
            var backups = vm.Rows.First(r => r.Level == 2 && r.Name == "Backups"
                && ReferenceEquals(r.Node.Parent, projects.Node));
            vm.ToggleExpand(backups);
            var monthlyUnderBackups = vm.Rows.First(r => r.Level == 3 && r.Name == "Monthly"
                && ReferenceEquals(r.Node.Parent, backups.Node));
            vm.ToggleExpand(monthlyUnderBackups);
            var alpha = vm.Rows.First(r => r.Level == 1 && r.Name == "alpha");
            vm.ToggleExpand(alpha);
            var monthlyUnderAlpha = vm.Rows.First(r => r.Level == 2 && r.Name == "Monthly"
                && ReferenceEquals(r.Node.Parent, alpha.Node));
            vm.ToggleExpand(monthlyUnderAlpha);

            rows = vm.Rows.ToList();
            Harness.Assert(!ReferenceEquals(monthlyUnderBackups.Node, monthlyUnderAlpha.Node),
                "duplicate names under different parents are distinct nodes");
            Harness.AssertEqual("inner", vm.Rows.First(r => r.Level == 4).Name,
                "Projects\\Backups\\Monthly exposes its own child");
            Harness.Assert(vm.Rows.Any(r => r.Level == 3 && r.Name == "sub"
                && ReferenceEquals(r.Node.Parent, monthlyUnderAlpha.Node)),
                "alpha\\Monthly exposes its own child");
            AssertHierarchyInvariants(rows, "T47 expanded");

            // Sorting after expansion preserves both expansion state (§16 J) and
            // node identity (§16 U).
            var identityBefore = vm.Rows.ToDictionary(r => r.FullPath, r => r.Node, StringComparer.OrdinalIgnoreCase);
            vm.SortBy("Name", ListSortDirection.Descending);
            rows = vm.Rows.ToList();
            AssertHierarchyInvariants(rows, "T47 name desc");
            AssertSiblingGroupsSorted(rows,
                (a, b) => -string.Compare(a.Name, b.Name, StringComparison.OrdinalIgnoreCase), "T47 name desc");
            Harness.AssertEqual("Projects,Beta,alpha",
                string.Join(",", rows.Where(r => r.Level == 1).Select(r => r.Name)),
                "root children sorted by name descending");
            Harness.Assert(vm.Rows.Any(r => r.Name == "inner"), "inner still visible after sort");
            Harness.Assert(vm.Rows.Any(r => r.Name == "sub"), "sub still visible after sort");
            var identityAfter = vm.Rows.ToDictionary(r => r.FullPath, r => r.Node, StringComparer.OrdinalIgnoreCase);
            Harness.AssertEqual(identityBefore.Count, identityAfter.Count, "same row count after sort");
            foreach (var pair in identityBefore)
                Harness.Assert(ReferenceEquals(pair.Value, identityAfter[pair.Key]),
                    "node identity preserved across sort: " + pair.Key);

            // Collapsing a folder removes exactly its subtree rows, nothing else.
            vm.ToggleExpand(monthlyUnderBackups); // collapse inner's parent
            Harness.Assert(!vm.Rows.Any(r => r.Level == 4), "collapse removes only the subtree");
            AssertHierarchyInvariants(vm.Rows.ToList(), "T47 after collapse");
        });
    }

    // ---------- T48 ----------
    private static void T48_ContinuationFlags()
    {
        Harness.Run("T48", "Continuation flags track the visible sibling structure (§16 F, G)", () =>
        {
            var root = BuildHierarchyFixture("t48");
            var vm = ScanExplorer(root);

            AssertHierarchyInvariants(vm.Rows.ToList(), "T48 default");

            // Spot checks on the root sibling group (name ascending): the first
            // child continues, the last visible child terminates (§16 F).
            vm.SortBy("Name", ListSortDirection.Ascending);
            var rows = vm.Rows.ToList();
            var firstTop = rows.First(r => r.Level == 1);
            var lastTop = rows.Last(r => r.Level == 1);
            Harness.Assert(firstTop.AncestorContinuation.IsSet(0), "first root child continues");
            Harness.Assert(!lastTop.AncestorContinuation.IsSet(0), "last root child terminates");

            // Expanding Backups adds Monthly + Weekly; Weekly is the last child of
            // Backups, so its own-group flag (level-3 column) clears, while the
            // level-2 column keeps continuing because Data (another child of
            // Projects) still follows in the walk.
            var projects = rows.First(r => r.Level == 1 && r.Name == "Projects");
            vm.ToggleExpand(projects);
            var backups = vm.Rows.First(r => r.Level == 2 && r.Name == "Backups");
            vm.ToggleExpand(backups);
            rows = vm.Rows.ToList();
            var weekly = rows.First(r => r.Level == 3 && r.Name == "Weekly");
            Harness.Assert(!weekly.AncestorContinuation.IsSet(2), "last child of a group has no own-group continuation");
            Harness.Assert(weekly.AncestorContinuation.IsSet(1), "ancestor group continues while a later sibling follows");
            AssertHierarchyInvariants(rows, "T48 expanded");

            // Filtering recomputes termination from the visible siblings only.
            vm.Filter = "monthly";
            AssertHierarchyInvariants(vm.Rows.ToList(), "T48 filtered");
            vm.Filter = "";
            AssertHierarchyInvariants(vm.Rows.ToList(), "T48 unfiltered");

            vm.CollapseAll();
            AssertHierarchyInvariants(vm.Rows.ToList(), "T48 collapsed");
            vm.ExpandToDepth(3);
            AssertHierarchyInvariants(vm.Rows.ToList(), "T48 depth 3");
            vm.SortBy("LogicalSize", ListSortDirection.Descending);
            AssertHierarchyInvariants(vm.Rows.ToList(), "T48 size desc");
        });
    }

    // ---------- T49 ----------
    private static void T49_CollapseExpandRowSet()
    {
        Harness.Run("T49", "Collapsed folders hide descendants; expanding restores exactly them (§16 I)", () =>
        {
            var root = BuildHierarchyFixture("t49");
            var vm = ScanExplorer(root);

            vm.CollapseAll();
            var rows = vm.Rows.ToList();
            Harness.AssertEqual(4, rows.Count, "collapsed: root + 3 root children only");
            Harness.Assert(rows.All(r => r.Level <= 1), "no deeper rows while collapsed");
            Harness.Assert(!vm.IsRowExpanded(rows.First(r => r.Level == 1)), "IsRowExpanded reflects state");

            var projects = rows.First(r => r.Name == "Projects");
            vm.ToggleExpand(projects);
            Harness.Assert(vm.IsRowExpanded(projects), "toggle marks expanded");
            rows = vm.Rows.ToList();
            Harness.AssertEqual(6, rows.Count, "expanding Projects reveals Backups + Data");
            Harness.Assert(rows.Any(r => r.Level == 2 && r.Name == "Backups"), "Backups visible");

            vm.ToggleExpand(projects); // collapse again
            Harness.AssertEqual(4, vm.Rows.Count, "collapsing restores the previous row set");
            Harness.Assert(!vm.IsRowExpanded(projects), "toggle marks collapsed");

            vm.ExpandToDepth(2);
            rows = vm.Rows.ToList();
            Harness.AssertEqual(8, rows.Count, "depth 2: root + children + grandchildren");
            Harness.Assert(rows.All(r => r.Level <= 2), "depth cap respected");
            AssertHierarchyInvariants(rows, "T49 depth 2");
        });
    }

    // ---------- T50 ----------
    private static void T50_FilterAncestorContext()
    {
        Harness.Run("T50", "Filtering keeps ancestor context; clearing restores expansion state (§16 K, L)", () =>
        {
            var root = BuildHierarchyFixture("t50");
            var vm = ScanExplorer(root);

            // Pre-filter expansion state: alpha, Backups and alpha\Monthly
            // expanded (alpha must be expanded before its Monthly child exists).
            var alpha = vm.Rows.First(r => r.Level == 1 && r.Name == "alpha");
            vm.ToggleExpand(alpha);
            var projects = vm.Rows.First(r => r.Level == 1 && r.Name == "Projects");
            vm.ToggleExpand(projects);
            var backups = vm.Rows.First(r => r.Level == 2 && r.Name == "Backups");
            vm.ToggleExpand(backups);
            var monthlyAlpha = vm.Rows.First(r => r.Level == 2 && r.Name == "Monthly");
            vm.ToggleExpand(monthlyAlpha);
            var before = vm.Rows.Select(r => r.FullPath).ToList();

            vm.Filter = "monthly";
            var filtered = vm.Rows.ToList();
            Harness.AssertEqual(6, filtered.Count, "matches + their ancestors only");
            var paths = filtered.Select(r => r.FullPath).ToHashSet(StringComparer.OrdinalIgnoreCase);
            Harness.Assert(filtered.Where(r => r.Level > 0).All(r => paths.Contains(r.Node.Parent!.Path)),
                "no orphaned children while filtering");
            Harness.AssertEqual(filtered.Count,
                filtered.Select(r => r.FullPath).Distinct(StringComparer.OrdinalIgnoreCase).Count(),
                "no duplicate rows while filtering");
            AssertHierarchyInvariants(filtered, "T50 filtered");

            // Clearing the filter restores exactly the pre-filter rows (§16 L) —
            // expansion state was never modified by filtering.
            vm.Filter = "";
            Harness.AssertEqual(before.Count, vm.Rows.Count, "row count restored after clearing filter");
            Harness.Assert(before.SequenceEqual(vm.Rows.Select(r => r.FullPath)),
                "same rows in the same order after clearing filter");
            Harness.Assert(vm.Rows.Any(r => r.Name == "Weekly"), "Backups still expanded after clearing");
            Harness.Assert(vm.Rows.Any(r => r.Level == 3 && r.Name == "sub"), "alpha\\Monthly still expanded after clearing");

            // A filter with no matches yields an empty list, not an error.
            vm.Filter = "zzz-no-such-folder";
            Harness.AssertEqual(0, vm.Rows.Count, "no matches → empty row list");
            vm.Filter = "";
            Harness.AssertEqual(before.Count, vm.Rows.Count, "state stable after empty filter");
        });
    }

    // ---------- T51 ----------
    private static void T51_FolderRemovalUpdatesTree()
    {
        Harness.Run("T51", "Folder removal updates the live tree in place (§16 M)", () =>
        {
            var root = BuildHierarchyFixture("t51");
            var result = Scan(new ScanOptions { RootPaths = new[] { root } });
            var vm = new DirectoryExplorerViewModel();
            vm.Result = result;
            vm.ExpandToDepth(6);
            Harness.AssertEqual(12, vm.Rows.Count, "all 12 nodes visible before removal");

            var backupsPath = Path.Combine(root, "Projects", "Backups");
            var backupsNode = ScanResultUpdater.FindNodeForPath(result.Root, backupsPath);
            Harness.Assert(backupsNode is not null, "Backups node found before removal");
            long subtreeSize = backupsNode!.LogicalSize;
            long rootSizeBefore = result.Root.LogicalSize;

            ScanResultUpdater.ApplyRemovedFiles(result, new[]
            {
                new DeletionItemResult
                {
                    Path = backupsPath,
                    Status = DeletionStatus.Deleted,
                    IsDirectory = true,
                    LogicalSize = subtreeSize,
                    AllocatedSize = subtreeSize,
                }
            });

            vm.Rebuild();
            var rows = vm.Rows.ToList();
            Harness.Assert(!rows.Any(r => r.FullPath.Equals(backupsPath, StringComparison.OrdinalIgnoreCase)
                || r.FullPath.StartsWith(backupsPath + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)),
                "removed folder and its subtree are gone from the rows");
            Harness.Assert(ScanResultUpdater.FindNodeForPath(result.Root, backupsPath) is null,
                "removed folder detached from the scan tree");
            Harness.AssertEqual(8, rows.Count, "subtree rows removed (Backups, Monthly, inner, Weekly)");
            Harness.AssertEqual(rootSizeBefore - subtreeSize, result.Root.LogicalSize,
                "ancestor aggregate decremented by the removed subtree");
            Harness.Assert(rows.Any(r => r.Name == "Projects"), "sibling Projects survives");
            AssertHierarchyInvariants(rows, "T51 after removal");
        });
    }

    // ---------- T52 ----------
    private static void T52_RootCreationTimestamp()
    {
        Harness.Run("T52", "Root creation timestamp is real; unknown dates render as em dash (§16 N, O)", () =>
        {
            var root = TestData.Dir("t52");
            TestData.MakeFile(@"t52\a.txt", 123, 1);
            var result = Scan(new ScanOptions { RootPaths = new[] { root } });

            Harness.Assert(result.Root.CreatedUtc != default, "root CreatedUtc populated from the filesystem");
            Harness.Assert(result.Root.CreatedUtc > new DateTime(2020, 1, 1), "root creation timestamp is plausible");

            var vm = new DirectoryExplorerViewModel();
            vm.Result = result;
            var rootRow = vm.Rows[0];
            Harness.Assert(rootRow.CreatedText != "\u2014", "root row shows its real creation date");
            Harness.AssertEqual(rootRow.CreatedUtc.ToString("yyyy-MM-dd HH:mm"), rootRow.CreatedText,
                "root row date format");

            // Unknown/invalid timestamps must render as the neutral placeholder,
            // never as DateTime.MinValue's "0001-01-01 …" (§11).
            var ghost = new DirectoryNode("ghost", @"G:\ghost", null, true);
            var row = new DirectoryRowVM(ghost, 1, false, true, new bool[1]);
            Harness.AssertEqual("\u2014", row.CreatedText, "default CreatedUtc → em dash");
            Harness.AssertEqual("\u2014", row.LastModifiedText, "default LastWriteUtc → em dash");
            ghost.CreatedUtc = new DateTime(2026, 1, 2, 3, 4, 5);
            Harness.AssertEqual("2026-01-02 03:04", row.CreatedText, "real date formats consistently");
        });
    }

    // ---------- T53 ----------
    private static void T53_ConnectionLineSettingPersistence()
    {
        Harness.Run("T53", "Connection-line setting persists; legacy settings default to enabled (§16 P, Q)", () =>
        {
            var path = AppServices.Settings.SettingsFilePath;
            byte[]? original = null;
            try { if (File.Exists(path)) original = File.ReadAllBytes(path); } catch { /* best effort */ }
            try
            {
                // Q — settings file written by an older version lacks the property;
                // it must deserialize to the initializer default (enabled).
                File.WriteAllText(path, "{\"Theme\":1,\"MaxConcurrency\":4}");
                var legacy = new SettingsService();
                legacy.Load();
                Harness.Assert(legacy.Current.ShowFolderConnectionLines, "legacy settings file → lines enabled");

                // P — the preference round-trips through the portable settings file.
                legacy.Current.ShowFolderConnectionLines = false;
                legacy.Save();
                var reloaded = new SettingsService();
                reloaded.Load();
                Harness.Assert(!reloaded.Current.ShowFolderConnectionLines, "disabled preference persists");

                legacy.Current.ShowFolderConnectionLines = true;
                legacy.Save();
                reloaded = new SettingsService();
                reloaded.Load();
                Harness.Assert(reloaded.Current.ShowFolderConnectionLines, "re-enabled preference persists");

                // Restore Defaults (§9) re-enables the lines.
                legacy.Current.ShowFolderConnectionLines = false;
                legacy.RestoreDefaults();
                Harness.Assert(legacy.Current.ShowFolderConnectionLines, "Restore Defaults re-enables lines");

                // The setting applies without a restart: rows capture the live value.
                AppServices.Settings.Current.ShowFolderConnectionLines = false;
                var root = TestData.Dir("t53");
                TestData.MakeFile(@"t53\a.txt", 10, 1);
                var vm = ScanExplorer(root);
                Harness.Assert(!vm.ConnectorsVisible, "VM reads the setting live");
                Harness.Assert(vm.Rows.All(r => !r.ConnectorsVisible), "rows captured disabled state");
                AppServices.Settings.Current.ShowFolderConnectionLines = true;
                vm.NotifyConnectorLinesSettingChanged();
                Harness.Assert(vm.Rows.All(r => r.ConnectorsVisible), "rows rebuilt with lines enabled");
            }
            finally
            {
                try
                {
                    if (original is null) File.Delete(path);
                    else File.WriteAllBytes(path, original);
                }
                catch { /* best effort */ }
                AppServices.Settings.Current.ShowFolderConnectionLines = true;
            }
        });
    }

    // ---------- T54 ----------
    private static void T54_UpdateFrequencyLabels()
    {
        Harness.Run("T54", "Update-frequency labels map correctly; enum serialization stays numeric (§16 R)", () =>
        {
            Harness.AssertEqual("Every launch", UpdateFrequencyLabelConverter.LabelFor(UpdateCheckFrequency.EveryLaunch), "EveryLaunch label");
            Harness.AssertEqual("Every 24 hours", UpdateFrequencyLabelConverter.LabelFor(UpdateCheckFrequency.Every24Hours), "Every24Hours label");
            Harness.AssertEqual("Every 7 days", UpdateFrequencyLabelConverter.LabelFor(UpdateCheckFrequency.Every7Days), "Every7Days label");
            Harness.AssertEqual("Every 30 days", UpdateFrequencyLabelConverter.LabelFor(UpdateCheckFrequency.Every30Days), "Every30Days label");

            var converter = new UpdateFrequencyLabelConverter();
            Harness.AssertEqual("Every 24 hours",
                (string)converter.Convert(UpdateCheckFrequency.Every24Hours, typeof(string), null!, CultureInfo.InvariantCulture)!,
                "converter produces the friendly label");
            var threw = false;
            try
            {
                converter.ConvertBack("Every launch", typeof(UpdateCheckFrequency), null!, CultureInfo.InvariantCulture);
            }
            catch (NotSupportedException) { threw = true; }
            Harness.Assert(threw, "ConvertBack is not supported (one-way display converter)");

            // Enum values themselves are unchanged and serialize as numbers, so
            // settings files written by older versions stay readable (§13, D-010).
            // AppSettings.WindowLeft/Top default to NaN, so the same serializer
            // option SettingsService uses is required to write the file at all.
            var options = new JsonSerializerOptions
            {
                NumberHandling = System.Text.Json.Serialization.JsonNumberHandling.AllowNamedFloatingPointLiterals,
            };
            foreach (UpdateCheckFrequency frequency in Enum.GetValues<UpdateCheckFrequency>())
            {
                var json = JsonSerializer.Serialize(new AppSettings { UpdateCheckFrequency = frequency }, options);
                Harness.Assert(json.Contains("\"UpdateCheckFrequency\":" + (int)frequency),
                    "frequency serialized as a number: " + frequency);
                var back = JsonSerializer.Deserialize<AppSettings>(json, options);
                Harness.AssertEqual(frequency, back!.UpdateCheckFrequency, "round-trip preserves value: " + frequency);
            }
            Harness.AssertEqual(4, Enum.GetValues<UpdateCheckFrequency>().Length, "no enum members added or removed");
            Harness.AssertEqual(UpdateCheckFrequency.Every24Hours, new AppSettings().UpdateCheckFrequency,
                "default frequency unchanged");
        });
    }

    // ---------- T55 ----------
    private static void T55_AboutUpdateActionInit()
    {
        Harness.Run("T55", "About window shows Check-for-updates once the action is assigned (§12/§16 S)", () =>
        {
            Exception? error = null;
            var thread = new Thread(() =>
            {
                try
                {
                    // WPF needs an Application instance so the StaticResource style
                    // references in AboutWindow.xaml resolve while headless.
                    var app = new ABDiskAnalyzer.App();
                    app.InitializeComponent();

                    var window = new ABDiskAnalyzer.Views.AboutWindow();
                    var field = typeof(ABDiskAnalyzer.Views.AboutWindow)
                        .GetField("CheckUpdatesButton", BindingFlags.NonPublic | BindingFlags.Instance);
                    Harness.Assert(field is not null, "CheckUpdatesButton field exists");
                    var button = field!.GetValue(window);
                    Harness.Assert(button is not null, "button instantiated");
                    var visibility = button!.GetType().GetProperty("Visibility");
                    Harness.Assert(visibility is not null, "Visibility property reachable");

                    // The v1.2.1 defect: the constructor evaluated visibility before
                    // the object-initializer assignment ran, so the button stayed
                    // collapsed forever. The setter must now drive it.
                    Harness.AssertEqual(System.Windows.Visibility.Collapsed, visibility!.GetValue(button),
                        "button starts collapsed (no action assigned)");
                    window.CheckForUpdatesAction = () => System.Threading.Tasks.Task.CompletedTask;
                    Harness.AssertEqual(System.Windows.Visibility.Visible, visibility.GetValue(button),
                        "button visible once the action is assigned");
                    window.CheckForUpdatesAction = null;
                    Harness.AssertEqual(System.Windows.Visibility.Collapsed, visibility.GetValue(button),
                        "button collapses again when the action is removed");
                }
                catch (Exception ex) { error = ex; }
            });
            thread.SetApartmentState(ApartmentState.STA);
            thread.IsBackground = true;
            thread.Start();
            thread.Join(TimeSpan.FromSeconds(60));
            Harness.Assert(!thread.IsAlive, "STA thread completed");
            if (error is not null) throw error;
        });
    }

    // ---------- T56 ----------
    private static void T56_LargeDeepStructure()
    {
        Harness.Run("T56", "Large deep synthetic structure: invariants hold and rebuilds stay responsive (§16 T)", () =>
        {
            // 1 root + 8 + 8·7 + 8·7·6 + … (fan-outs 8,7,6,5,4 across levels 1–5)
            // = 8801 nodes, depth 5, with identical names under different parents.
            var root = new DirectoryNode("deep", @"R:\deep", null, true);
            var rng = new Random(20261218);
            long total = 0;
            int nodeCount = 1;
            int[] fans = { 0, 8, 7, 6, 5, 4 };

            void Grow(DirectoryNode parent, int level)
            {
                if (level > 5) return;
                for (int i = 0; i < fans[level]; i++)
                {
                    var child = new DirectoryNode($"n{i}", Path.Combine(parent.Path, $"d{i}"), parent, true);
                    child.LogicalSize = rng.Next(1, 100_000);
                    child.AllocatedSize = child.LogicalSize;
                    child.FileCount = 1;
                    child.CreatedUtc = new DateTime(2026, 1, 1).AddDays(rng.Next(300));
                    child.LastWriteUtc = child.CreatedUtc;
                    child.OldestWriteUtc = child.CreatedUtc;
                    parent.TryRegisterChild(child);
                    total += child.LogicalSize;
                    nodeCount++;
                    Grow(child, level + 1);
                }
            }
            Grow(root, 1);
            Harness.AssertEqual(8801, nodeCount, "synthetic node count");

            var result = new ScanResult
            {
                Root = root,
                RootPath = root.Path,
                TotalLogicalSize = total,
                FileCount = nodeCount - 1,
                FolderCount = nodeCount - 1,
            };

            var vm = new DirectoryExplorerViewModel();
            var sw = Stopwatch.StartNew();
            vm.Result = result;
            Harness.AssertEqual(9, vm.Rows.Count, "default view: root + 8 children");
            vm.ExpandToDepth(6);
            var expanded = vm.Rows.ToList();
            sw.Stop();
            Harness.AssertEqual(8801, expanded.Count, "everything visible when fully expanded");
            AssertHierarchyInvariants(expanded, "T56 expanded");
            Harness.Assert(sw.ElapsedMilliseconds < 20_000, $"initial flatten responsive ({sw.ElapsedMilliseconds} ms)");

            sw.Restart();
            vm.SortBy("LogicalSize", ListSortDirection.Descending);
            AssertHierarchyInvariants(vm.Rows.ToList(), "T56 size desc");
            AssertSiblingGroupsSorted(vm.Rows.ToList(), (a, b) => b.LogicalSize.CompareTo(a.LogicalSize), "T56 size groups");
            sw.Stop();
            Harness.Assert(sw.ElapsedMilliseconds < 20_000, $"size sort responsive ({sw.ElapsedMilliseconds} ms)");

            sw.Restart();
            vm.SortBy("Name", ListSortDirection.Ascending);
            AssertHierarchyInvariants(vm.Rows.ToList(), "T56 name asc");
            AssertSiblingGroupsSorted(vm.Rows.ToList(),
                (a, b) => string.Compare(a.Name, b.Name, StringComparison.OrdinalIgnoreCase), "T56 name groups");
            sw.Stop();
            Harness.Assert(sw.ElapsedMilliseconds < 20_000, $"name sort responsive ({sw.ElapsedMilliseconds} ms)");

            vm.Filter = "n3";
            AssertHierarchyInvariants(vm.Rows.ToList(), "T56 filtered");
            vm.Filter = "";
            Harness.AssertEqual(8801, vm.Rows.Count, "filter cleared restores all rows");
        });
    }

    // ---------- T57 ----------
    /// <summary>
    /// Rendering regression test for the v1.2.1 connector/chevron refinement.
    /// The pre-refinement defects were: (1) the chevron geometry was left unfilled
    /// and drawn with no pen, so nothing was visible at all; (2) the ancestor loop
    /// painted the own-group guide column twice (opacity accumulation); (3) the
    /// guide column and the chevron glyph overlapped (1 DIP apart) and the whole
    /// chevron zone was an expansion hit target. This test renders real pixels via
    /// RenderTargetBitmap on an STA thread and asserts the corrected contract:
    /// chevron ink exists (collapsed right-facing / expanded down-facing), absent
    /// for childless rows, every guide stroke composites to exactly the source
    /// alpha once (never doubled), guide columns sit on the parent-chevron lattice
    /// P(k) = k·18 + 10, the guide/glyph bands stay separated, and the expansion
    /// hit target is restricted to the chevron strip.
    /// </summary>
    private static void T57_ConnectorChevronRendering()
    {
        Harness.Run("T57", "TreeConnectorElement: chevrons render with a visible stroke, guides paint once, layout stays separated (§1/§2/§3/§4)", () =>
        {
            // ---- Pure geometry contract (no rendering needed) ----
            Harness.AssertEqual(10.0, TreeConnectorElement.ChevronCenterX(0), "lattice P(0)");
            Harness.AssertEqual(28.0, TreeConnectorElement.ChevronCenterX(1), "lattice P(1)");
            Harness.AssertEqual(46.0, TreeConnectorElement.ChevronCenterX(2), "lattice P(2)");
            Harness.AssertEqual(TreeConnectorElement.IndentPerLevel,
                TreeConnectorElement.ChevronCenterX(3) - TreeConnectorElement.ChevronCenterX(2), "lattice step");
            // Expansion hit target is restricted to the chevron strip: guide columns
            // and the name area must NOT be expansion targets (spec §3).
            Harness.Assert(TreeConnectorElement.IsChevronTargetX(2, 46.0), "chevron centre is a target");
            Harness.Assert(TreeConnectorElement.IsChevronTargetX(2, 38.0), "hit target left edge inclusive");
            Harness.Assert(TreeConnectorElement.IsChevronTargetX(2, 54.0), "hit target right edge inclusive");
            Harness.Assert(!TreeConnectorElement.IsChevronTargetX(2, 37.5), "outside target (left)");
            Harness.Assert(!TreeConnectorElement.IsChevronTargetX(2, 54.5), "outside target (right)");
            Harness.Assert(!TreeConnectorElement.IsChevronTargetX(2, 28.0), "own-group guide column is NOT an expansion target");
            Harness.Assert(!TreeConnectorElement.IsChevronTargetX(2, 10.0), "ancestor guide column is NOT an expansion target");
            Harness.Assert(!TreeConnectorElement.IsChevronTargetX(2, 56.0), "name area is NOT an expansion target");
            Harness.Assert(TreeConnectorElement.IsChevronTargetX(0, 10.0), "root chevron is a target");

            Exception? error = null;
            var thread = new Thread(() =>
            {
                try { T57_RenderChecks(); }
                catch (Exception ex) { error = ex; }
            });
            thread.SetApartmentState(ApartmentState.STA);
            thread.IsBackground = true;
            thread.Start();
            thread.Join(TimeSpan.FromSeconds(60));
            Harness.Assert(!thread.IsAlive, "STA thread completed");
            if (error is not null) throw error;
        });
    }

    /// <summary>Renders TreeConnectorElement rows headlessly and asserts the pixel
    /// contract. Runs on the T57 STA thread.</summary>
    private static void T57_RenderChecks()
    {
        const int W = 200, H = 26;
        // Cy = floor(H/2)+0.5 = 13.5 — the y coordinate every horizontal ink sits on.
        // Device row 13 (y∈[13,14)) carries the elbow; device column X carries any
        // 1-DIP vertical stroke snapped to X+0.5.

        // Deterministic semi-transparent ink (alpha 64): a stroke painted twice
        // composites to ~112, so doubled strokes fail the band assertions below.
        var ink = new System.Windows.Media.SolidColorBrush(
            System.Windows.Media.Color.FromArgb(64, 128, 128, 128));
        ink.Freeze();

        byte[] Render(TreeConnectorElement element)
        {
            element.Resources["Brush.TreeConnector"] = ink;
            element.Resources["Brush.TreeConnectorHover"] = ink;
            element.Resources["Brush.TreeChevron"] = ink;
            element.Resources["Brush.TreeChevronHover"] = ink;
            element.Measure(new System.Windows.Size(W, H));
            element.Arrange(new System.Windows.Rect(0, 0, W, H));
            var rtb = new System.Windows.Media.Imaging.RenderTargetBitmap(W, H, 96, 96,
                System.Windows.Media.PixelFormats.Pbgra32);
            rtb.Render(element);
            var pixels = new byte[W * H * 4];
            rtb.CopyPixels(pixels, W * 4, 0);
            var alpha = new byte[W * H];
            for (int i = 0; i < alpha.Length; i++) alpha[i] = pixels[i * 4 + 3];
            return alpha;
        }

        static byte At(byte[] a, int x, int y) => a[y * W + x];
        static int InkCount(byte[] a, int x0, int x1, int y0, int y1)
        {
            int n = 0;
            for (int y = y0; y < y1; y++)
                for (int x = x0; x < x1; x++)
                    if (At(a, x, y) > 0) n++;
            return n;
        }

        // flags[j-1] == true ⇔ the sibling group at level j still continues.
        var flagsNone = new AncestorFlags(Array.Empty<bool>());
        var flagsOwnContinues = new AncestorFlags(new[] { false, true }); // L2: own group continues
        var flagsAllContinue = new AncestorFlags(new[] { true, true });   // L2: ancestor + own continue
        var flagsL3 = new AncestorFlags(new[] { true, false });           // L3: level-1 group continues, own does not

        // --- Row A: L2, childless, no continuation (L-elbow terminator) ---
        var a = Render(new TreeConnectorElement
        {
            Level = 2, HasChildren = false, IsExpanded = false,
            ContinuationFlags = flagsNone, ConnectorsVisible = true,
        });
        // Own-group guide column P(1)=28: single stroke composites to the source
        // alpha 64 — never ~112, which is what the doubled old loop produced.
        for (int y = 1; y <= 12; y++)
            Harness.Assert(At(a, 28, y) >= 50 && At(a, 28, y) <= 80,
                $"guide column 28 row {y}: single-stroke alpha (got {At(a, 28, y)})");
        // L-elbow: the guide terminates at the centre line; nothing below it.
        for (int y = 15; y < H; y++)
            Harness.AssertEqual((byte)0, At(a, 28, y), "last-sibling guide terminates at centre");
        // Childless rows draw no chevron: the strip above the elbow row is empty.
        Harness.AssertEqual(0, InkCount(a, 38, 54, 0, 12), "childless row draws no chevron");
        // Childless elbow extends all the way to the name (textX = 56).
        Harness.Assert(At(a, 55, 13) > 0, "childless elbow reaches the name column");

        // --- Row B: L2, childless, own group continues (T-junction, full height) ---
        var b = Render(new TreeConnectorElement
        {
            Level = 2, HasChildren = false, IsExpanded = false,
            ContinuationFlags = flagsOwnContinues, ConnectorsVisible = true,
        });
        for (int y = 0; y < H; y++)
        {
            if (y == 13)
            {
                // T-junction row: the vertical guide and the horizontal elbow legitimately
                // overlap here, compositing to ~88 — still far below the ~112 a doubled
                // stroke of the same guide would produce.
                Harness.Assert(At(b, 28, y) > 0 && At(b, 28, y) <= 100,
                    $"T-junction row composites once (got {At(b, 28, y)})");
                continue;
            }
            Harness.Assert(At(b, 28, y) >= 50 && At(b, 28, y) <= 80,
                $"continuing guide runs full height, row {y} (got {At(b, 28, y)})");
        }

        // --- Row C: L2, expandable, collapsed (right-facing chevron) ---
        var c = Render(new TreeConnectorElement
        {
            Level = 2, HasChildren = true, IsExpanded = false,
            ContinuationFlags = flagsAllContinue, ConnectorsVisible = true,
        });
        // The v1.2.1 defect: unfilled geometry + null pen rendered NOTHING.
        Harness.Assert(InkCount(c, 42, 50, 8, 19) > 0, "collapsed chevron has visible stroke ink");
        // Right-facing apex at (P(2)+3, cy) → glyph right edge, middle row.
        Harness.Assert(At(c, 49, 13) > 0, "right-facing apex at glyph right edge, row centre");
        // Separation (§3): guide column (28) and glyph (≥42) never overlap — the
        // band between them is empty except on the elbow row itself.
        Harness.AssertEqual(0, InkCount(c, 30, 42, 0, 13), "gap above elbow empty (no guide/chevron overlap)");
        Harness.AssertEqual(0, InkCount(c, 30, 42, 14, H), "gap below elbow empty");
        // Horizontal elbow drawn on the centre row, spanning guide → glyph.
        Harness.Assert(InkCount(c, 29, 40, 13, 14) > 0, "horizontal elbow drawn at row centre");
        // Ancestor guide column P(0)=10 (= the root chevron's x) runs full height.
        for (int y = 0; y < H; y++)
            Harness.Assert(At(c, 10, y) >= 50 && At(c, 10, y) <= 80,
                $"ancestor guide column 10 row {y} (got {At(c, 10, y)})");

        // --- Row D: same row, expanded (down-facing chevron) — glyph must differ ---
        var d = Render(new TreeConnectorElement
        {
            Level = 2, HasChildren = true, IsExpanded = true,
            ContinuationFlags = flagsAllContinue, ConnectorsVisible = true,
        });
        Harness.Assert(InkCount(d, 42, 50, 8, 19) > 0, "expanded chevron has visible stroke ink");
        // Down-facing apex at (P(2), cy+3) → glyph bottom centre.
        Harness.Assert(At(d, 46, 16) > 0, "down-facing apex at glyph bottom centre");
        bool differs = false;
        for (int i = 0; i < c.Length && !differs; i++)
            if (c[i] != d[i]) differs = true;
        Harness.Assert(differs, "collapsed and expanded glyphs differ");

        // --- Row E: connectors disabled — chevrons remain, guides vanish (§5) ---
        var e = Render(new TreeConnectorElement
        {
            Level = 2, HasChildren = true, IsExpanded = false,
            ContinuationFlags = flagsAllContinue, ConnectorsVisible = false,
        });
        Harness.Assert(InkCount(e, 42, 50, 8, 19) > 0, "chevron still drawn with connectors disabled");
        Harness.AssertEqual(0, InkCount(e, 0, 42, 0, H), "no guide/elbow ink with connectors disabled");

        // --- Row F: L3 — ancestor guide at P(0)=10 only when its flag is set;
        //     the level-2 group's column P(1)=28 is absent when that flag is false. ---
        var f = Render(new TreeConnectorElement
        {
            Level = 3, HasChildren = false, IsExpanded = false,
            ContinuationFlags = flagsL3, ConnectorsVisible = true,
        });
        for (int y = 0; y < H; y++)
            Harness.Assert(At(f, 10, y) >= 50 && At(f, 10, y) <= 80,
                $"L3 ancestor guide column 10 row {y} (got {At(f, 10, y)})");
        for (int y = 0; y < H; y++)
            Harness.AssertEqual((byte)0, At(f, 28, y), "flagged-off ancestor group draws no guide");
        for (int y = 1; y <= 12; y++)
            Harness.Assert(At(f, 46, y) >= 50 && At(f, 46, y) <= 80,
                $"L3 own-group guide column 46 row {y} (got {At(f, 46, y)})");
        for (int y = 15; y < H; y++)
            Harness.AssertEqual((byte)0, At(f, 46, y), "L3 own guide terminates at centre");
    }
}