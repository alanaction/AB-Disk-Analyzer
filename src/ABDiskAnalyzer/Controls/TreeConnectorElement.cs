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
/// Layout (v1.2.1 refinement). All hierarchy ink sits on one lattice:
/// P(k) = k·IndentPerLevel + ChevronZone/2. A row at level L puts its chevron
/// centre at P(L) and its own sibling-group guide column at P(L-1) — exactly
/// where its parent's chevron sits — so parent chevrons align with the vertical
/// guides carrying their children. Within a row the guide column (P(L-1)), the
/// horizontal elbow, a small gap, the chevron glyph and the name are strictly
/// ordered left-to-right and never overlap. Vertical guides are snapped to
/// half-integer coordinates so 1-DIP strokes render as crisp single-pixel lines.
/// </para>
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

    /// <summary>Half-width of the expand/collapse hit target around the chevron centre
    /// (DIP). Clicks on the vertical guide lines or elsewhere on the element are NOT
    /// expansion targets — they belong to the row (selection / double-click) and are
    /// left unhandled so they bubble to the DataGrid.</summary>
    public const double ChevronHitHalfWidth = 8.0;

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

    /// <summary>Chevron pens are 1.5 DIP with rounded caps/joins (more visible than
    /// the 1-DIP connector strokes); cached separately by brush.</summary>
    private readonly Dictionary<Brush, Pen> _chevronPenCache = new();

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

    private Pen ChevronPenFor(Brush brush)
    {
        if (!_chevronPenCache.TryGetValue(brush, out var pen))
        {
            pen = new Pen(brush, 1.5);
            pen.StartLineCap = PenLineCap.Round;
            pen.EndLineCap = PenLineCap.Round;
            pen.LineJoin = PenLineJoin.Round;
            pen.Freeze();
            _chevronPenCache[brush] = pen;
        }
        return pen;
    }

    static TreeConnectorElement()
    {
        // Chevron glyphs: right-facing (collapsed) and down-facing (expanded).
        // Open polylines stroked with a 1.5-DIP rounded pen — the previous version
        // left the geometry unfilled and drew it with no pen, so nothing was visible.
        _chevronRight = MakeChevron(false);
        _chevronDown = MakeChevron(true);
    }

    private static Geometry MakeChevron(bool down)
    {
        var geo = new StreamGeometry();
        using (var ctx = geo.Open())
        {
            // ~8-10 DIP glyph box, centred on the origin, drawn as two stroked
            // segments meeting at a point.
            if (down)
            {
                ctx.BeginFigure(new Point(-4, -3), false, false);
                ctx.LineTo(new Point(0, 3), true, false);
                ctx.LineTo(new Point(4, -3), true, false);
            }
            else
            {
                ctx.BeginFigure(new Point(-3, -4), false, false);
                ctx.LineTo(new Point(3, 0), true, false);
                ctx.LineTo(new Point(-3, 4), true, false);
            }
        }
        geo.Freeze();
        return geo;
    }

    /// <summary>Element-space x of the chevron centre for a row at the given level:
    /// P(level) = level·IndentPerLevel + ChevronZone/2. Public so the click-target
    /// contract is testable without rendering.</summary>
    public static double ChevronCenterX(int level) => level * IndentPerLevel + ChevronZone - ChevronZone / 2.0;

    /// <summary>True when a click at element-space x falls on the expand/collapse
    /// target for a row at the given level. The hit test is restricted to the
    /// chevron glyph plus a small padding — guide-line columns and the rest of the
    /// element are deliberately NOT expansion targets (spec §3).</summary>
    public static bool IsChevronTargetX(int level, double x) =>
        System.Math.Abs(x - ChevronCenterX(level)) <= ChevronHitHalfWidth;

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
        Brush hoverLineBrush = TryResource("Brush.TreeConnectorHover") ?? lineBrush;
        Brush linePaint = IsMouseOver ? hoverLineBrush : lineBrush;

        Brush chevronBrush = TryResource("Brush.TreeChevron") ?? lineBrush;
        Brush chevronHoverBrush = TryResource("Brush.TreeChevronHover") ?? chevronBrush;
        Brush chevronPaint = IsMouseOver ? chevronHoverBrush : chevronBrush;

        // Pixel-aligned coordinates: a 1-DIP stroke centred on a half-integer covers
        // exactly one device pixel column at 100% scaling, so guides stay crisp and
        // identical across adjacent rows (continuous segments, no blurry strokes).
        double cy = System.Math.Floor(h / 2.0) + 0.5;
        double textX = level * IndentPerLevel + ChevronZone;
        double chevronCX = ChevronCenterX(level);          // P(level)
        double ownX = textX - IndentPerLevel - ChevronZone / 2.0; // P(level-1)
        double ownXs = System.Math.Floor(ownX) + 0.5;

        if (connectors)
        {
            var pen = PenFor(linePaint);

            AncestorFlags? flags = ContinuationFlags;

            // Vertical ancestor guides: one column per ANCESTOR sibling-group level
            // j (1..level-1). Column j sits on the lattice at P(j-1) — the x of the
            // parent chevron that owns group j — so guides align with parent chevrons.
            // The own-group column (j == level) is drawn exactly once below, so no
            // stroke is ever painted twice (no opacity accumulation).
            for (int j = 1; j < level; j++)
            {
                bool continues = flags is not null && flags.IsSet(j - 1);
                if (!continues) continue;

                double x = System.Math.Floor(ChevronCenterX(j - 1)) + 0.5;
                dc.DrawLine(pen, new Point(x, 0), new Point(x, h));
            }

            // Own-group column (j == level): this row's position among its visible
            // siblings. If more siblings follow, the guide runs full height (T-junction
            // with the elbow); if this is the last visible sibling, the guide terminates
            // at the centre (L-elbow) — "no lines under completed branches".
            bool ownContinues = flags is not null && flags.IsSet(level - 1);
            if (ownContinues)
            {
                dc.DrawLine(pen, new Point(ownXs, 0), new Point(ownXs, h));
            }
            else
            {
                dc.DrawLine(pen, new Point(ownXs, 0), new Point(ownXs, cy));
            }

            // Short horizontal connector from the own-group column to the chevron
            // (expandable rows stop a small gap before the glyph; childless rows
            // extend all the way to the name, keeping name alignment with siblings).
            double elbowEnd = HasChildren ? chevronCX - 6.0 : textX;
            if (elbowEnd > ownXs)
                dc.DrawLine(pen, new Point(ownXs, cy), new Point(elbowEnd, cy));
        }

        // Chevron: right-facing when collapsed, down-facing when expanded,
        // absent for childless directories (space still reserved by MeasureOverride).
        // Stroked with a 1.5-DIP rounded pen — an unfilled geometry drawn with no
        // pen is invisible, which is the defect this replaces.
        if (HasChildren)
        {
            Geometry? glyph = IsExpanded ? _chevronDown : _chevronRight;
            if (glyph is not null)
            {
                var center = new Point(chevronCX, cy);
                dc.PushTransform(new TranslateTransform(center.X, center.Y));
                dc.DrawGeometry(null, ChevronPenFor(chevronPaint), glyph);
                dc.Pop();
            }
        }

        // Invisible hit-test target restricted to the intended chevron strip, so the
        // strip is clickable and hoverable on every expandable row (including rows
        // whose glyph is off-screen in a recycled container) and clicks on the guide
        // lines can never trigger expansion.
        if (HasChildren)
        {
            dc.DrawRectangle(System.Windows.Media.Brushes.Transparent, null,
                new Rect(chevronCX - ChevronHitHalfWidth, 0, ChevronHitHalfWidth * 2.0, h));
        }
    }

    private void OnChevronMouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (!HasChildren) return;
        // Restrict expansion to the intended chevron target: a click anywhere else
        // on the element (guide lines, indent space) belongs to the row — selection
        // or double-click open — and must bubble on unhandled.
        if (!IsChevronTargetX(Level, e.GetPosition(this).X)) return;
        e.Handled = true;
        // A double click raises ClickCount 1 then 2; toggle only on the first click
        // so a double-click on the chevron collapses/expands exactly once and never
        // double-triggers the row's MouseDoubleClick handler.
        if (e.ClickCount == 1) ChevronClicked?.Invoke(this, EventArgs.Empty);
    }

    private Brush? TryResource(string key) => TryFindResource(key) as Brush;
}