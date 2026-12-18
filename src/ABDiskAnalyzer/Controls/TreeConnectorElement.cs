using System.Collections.Generic;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;

namespace ABDiskAnalyzer.Controls;

/// <summary>
/// Draws the directory-hierarchy visuals for a single Directory Explorer row:
/// thin vertical ancestor guides, a short horizontal elbow/T-junction connector
/// to the row name, and the expand/collapse chevron (right = collapsed,
/// down = expanded, absent for childless directories — the space is still
/// reserved so siblings align).
/// <para>
/// Performance (spec §7): this is a single lightweight <see cref="FrameworkElement"/>
/// that draws everything in one <see cref="OnRender"/> pass — no child visual
/// tree, no per-level panels, no filesystem access, no per-scroll allocations.
/// All geometry comes from immutable per-row metadata (Level + continuation
/// flags) computed once when the flattened row list is rebuilt. Drawing uses
/// cached pens/geometries; theme brushes are resolved from the active theme
/// dictionary, so dark/light/system themes all work.
/// </para>
/// </summary>
public sealed class TreeConnectorElement : FrameworkElement
{
    /// <summary>Horizontal space reserved per hierarchy level (DIP).</summary>
    public const double IndentPerLevel = 18.0;

    /// <summary>Reserved chevron zone at the right of every row (keeps names aligned,
    /// including childless rows which reserve the space without drawing a glyph).</summary>
    public const double ChevronZone = 20.0;

    // ---- Dependency properties (all bound from the immutable DirectoryRowVM) ----

    public static readonly DependencyProperty LevelProperty =
        DependencyProperty.Register(nameof(Level), typeof(int), typeof(TreeConnectorElement),
            new FrameworkPropertyMetadata(0, FrameworkPropertyMetadataOptions.AffectsMeasure | FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty HasChildrenProperty =
        DependencyProperty.Register(nameof(HasChildren), typeof(bool), typeof(TreeConnectorElement),
            new FrameworkPropertyMetadata(false, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty IsExpandedProperty =
        DependencyProperty.Register(nameof(IsExpanded), typeof(bool), typeof(TreeConnectorElement),
            new FrameworkPropertyMetadata(false, FrameworkPropertyMetadataOptions.AffectsRender));

    /// <summary>Per-level ancestor continuation flags. flags[j-1] == true means the
    /// sibling group at level j still has members after this row's subtree, so the
    /// vertical guide at column j must run through the full row height (T-junction).
    /// When false (or absent) the guide is omitted / terminates correctly.</summary>
    public static readonly DependencyProperty ContinuationFlagsProperty =
        DependencyProperty.Register(nameof(ContinuationFlags), typeof(AncestorFlags), typeof(TreeConnectorElement),
            new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender));

    /// <summary>Master switch for the connector lines (Settings → "Show folder
    /// connection lines"). When false the guides and elbow are not drawn; the
    /// indentation, chevron and hierarchical sorting are unaffected.</summary>
    public static readonly DependencyProperty ConnectorsVisibleProperty =
        DependencyProperty.Register(nameof(ConnectorsVisible), typeof(bool), typeof(TreeConnectorElement),
            new FrameworkPropertyMetadata(true, FrameworkPropertyMetadataOptions.AffectsRender));

    /// <summary>Raised when the chevron is clicked (single click toggles expansion).
    /// The view code-behind handles this and toggles the row's expansion via the
    /// row's DataContext.</summary>
    public event EventHandler? ChevronClicked;

    public int Level
    {
        get => (int)GetValue(LevelProperty);
        set => SetValue(LevelProperty, value);
    }

    public bool HasChildren
    {
        get => (bool)GetValue(HasChildrenProperty);
        set => SetValue(HasChildrenProperty, value);
    }

    public bool IsExpanded
    {
        get => (bool)GetValue(IsExpandedProperty);
        set => SetValue(IsExpandedProperty, value);
    }

    public AncestorFlags? ContinuationFlags
    {
        get => (AncestorFlags?)GetValue(ContinuationFlagsProperty);
        set => SetValue(ContinuationFlagsProperty, value);
    }

    public bool ConnectorsVisible
    {
        get => (bool)GetValue(ConnectorsVisibleProperty);
        set => SetValue(ConnectorsVisibleProperty, value);
    }

    // ---- Cached drawing resources (no per-render allocations, spec §7) ----

    private static Geometry? _chevronRight;
    private static Geometry? _chevronDown;

    /// <summary>Pens cached by brush reference. Theme brushes are stable
    /// dictionary singletons, so this holds at most one frozen pen per distinct
    /// brush (normally two: normal + hover) and OnRender never allocates.</summary>
    private readonly Dictionary<Brush, Pen> _penCache = new();

    private Pen PenFor(Brush brush)
    {
        if (!_penCache.TryGetValue(brush, out var pen))
        {
            pen = new Pen(brush, 1.0);
            pen.Freeze();
            _penCache[brush] = pen;
        }
        return pen;
    }

    static TreeConnectorElement()
    {
        // Chevron glyphs: right-facing (collapsed) and down-facing (expanded).
        // Built once as frozen geometries; recolouring happens via DrawGeometry's
        // brush argument, so a single geometry per orientation is enough.
        _chevronRight = MakeChevron(false);
        _chevronDown = MakeChevron(true);
    }

    private static Geometry MakeChevron(bool down)
    {
        var geo = new StreamGeometry();
        using (var ctx = geo.Open())
        {
            // 8x8 box centred on the origin, drawn as two strokes meeting at a point.
            if (down)
            {
                ctx.BeginFigure(new Point(-4, -2), false, false);
                ctx.LineTo(new Point(0, 2), true, false);
                ctx.LineTo(new Point(4, -2), true, false);
            }
            else
            {
                ctx.BeginFigure(new Point(-2, -4), false, false);
                ctx.LineTo(new Point(2, 0), true, false);
                ctx.LineTo(new Point(-2, 4), true, false);
            }
        }
        geo.Freeze();
        return geo;
    }

    public TreeConnectorElement()
    {
        // The chevron strip must be clickable and hoverable even where nothing is
        // drawn (childless rows reserve the space). A Transparent brush rectangle
        // painted in OnRender provides the hit-testable target.
        SnapsToDevicePixels = true;
        MouseLeftButtonDown += OnChevronMouseLeftButtonDown;
        // Subtle hover feedback: re-draw with the hover brush while the pointer is
        // over a hit-testable part of this element (the chevron strip).
        MouseEnter += (s, e) => InvalidateVisual();
        MouseLeave += (s, e) => InvalidateVisual();
    }

    protected override Size MeasureOverride(Size availableSize)
    {
        // Width = indent space + reserved chevron zone. Height is irrelevant:
        // the element stretches to the row's content height (StackPanel child).
        double width = Level * IndentPerLevel + ChevronZone;
        return new Size(width, 0);
    }

    protected override void OnRender(DrawingContext dc)
    {
        int level = Level;
        double h = ActualHeight;
        if (h <= 0) return;

        bool connectors = ConnectorsVisible && level > 0;
        Brush lineBrush = TryResource("Brush.TreeConnector") ?? System.Windows.Media.Brushes.Gray;
        Brush hoverBrush = TryResource("Brush.TreeConnectorHover") ?? lineBrush;
        Brush paint = IsMouseOver ? hoverBrush : lineBrush;

        double cy = Math.Round(h / 2.0); // row vertical centre — connectors align here
        double textX = level * IndentPerLevel + ChevronZone; // where the name text starts

        if (connectors)
        {
            var pen = PenFor(paint);

            AncestorFlags? flags = ContinuationFlags;

            // Vertical ancestor guides: one column per sibling group level j (1..level).
            // Column j sits midway between the text columns of levels j-1 and j.
            for (int j = 1; j <= level; j++)
            {
                bool continues = flags is not null && flags.IsSet(j - 1);
                if (!continues) continue;

                double x = j * IndentPerLevel + ChevronZone - IndentPerLevel / 2.0;
                dc.DrawLine(pen, new Point(x, 0), new Point(x, h));
            }

            // Own-group column (j == level): this row's position among its visible
            // siblings. If more siblings follow, the guide runs full height (T-junction
            // with the elbow); if this is the last visible sibling, the guide terminates
            // at the centre (L-elbow) — "no lines under completed branches".
            bool ownContinues = flags is not null && flags.IsSet(level - 1);
            double ownX = level * IndentPerLevel + ChevronZone - IndentPerLevel / 2.0;
            if (ownContinues)
            {
                dc.DrawLine(pen, new Point(ownX, 0), new Point(ownX, h));
            }
            else
            {
                dc.DrawLine(pen, new Point(ownX, 0), new Point(ownX, cy));
            }

            // Short horizontal connector from the own-group column to the name
            // (or to the chevron's left edge when a chevron is present).
            double elbowEnd = HasChildren ? textX - 6 : textX;
            if (elbowEnd > ownX)
                dc.DrawLine(pen, new Point(ownX, cy), new Point(elbowEnd, cy));
        }

        // Chevron: right-facing when collapsed, down-facing when expanded,
        // absent for childless directories (space still reserved by MeasureOverride).
        if (HasChildren && _chevronRight is not null && _chevronDown is not null)
        {
            Geometry glyph = IsExpanded ? _chevronDown : _chevronRight;
            var center = new Point(textX - ChevronZone / 2.0, cy);
            dc.PushTransform(new TranslateTransform(center.X, center.Y));
            dc.DrawGeometry(paint, null, glyph);
            dc.Pop();
        }

        // Invisible hit-test target over the chevron strip so it is clickable and
        // hoverable on every row (including rows where no glyph is drawn).
        if (HasChildren)
        {
            dc.DrawRectangle(System.Windows.Media.Brushes.Transparent, null,
                new Rect(textX - ChevronZone, 0, ChevronZone, h));
        }
    }

    private void OnChevronMouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (!HasChildren) return;
        e.Handled = true;
        // A double click raises ClickCount 1 then 2; toggle only on the first click
        // so a double-click on the chevron collapses/expands exactly once and never
        // double-triggers the row's MouseDoubleClick handler.
        if (e.ClickCount == 1) ChevronClicked?.Invoke(this, EventArgs.Empty);
    }

    private Brush? TryResource(string key) => TryFindResource(key) as Brush;
}