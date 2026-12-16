using System.Collections.Specialized;
using System.Globalization;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using ABDiskAnalyzer.ViewModels;

namespace ABDiskAnalyzer.Controls;

/// <summary>
/// Squarified treemap rendered as a single FrameworkElement using DrawingContext
/// visuals (decision D-003). No per-cell UIElements are created; layout is recomputed
/// only when the size or items change.
///
/// Interaction:
///   - Hover highlights a cell.
///   - Double-click raises ItemInvoked (zoom into a directory).
///   - Right-click raises ItemContextMenuRequested (null item = empty area).
/// </summary>
public sealed class TreemapControl : FrameworkElement
{
    public static readonly DependencyProperty ItemsSourceProperty =
        DependencyProperty.Register(nameof(ItemsSource), typeof(IEnumerable<TreemapItem>), typeof(TreemapControl),
            new FrameworkPropertyMetadata(null, OnItemsSourceChanged));

    private static void OnItemsSourceChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        var control = (TreemapControl)d;
        control.HookCollection(e.OldValue as INotifyCollectionChanged, attach: false);
        control.HookCollection(e.NewValue as INotifyCollectionChanged, attach: true);
        control.InvalidateArrange();
        control.InvalidateVisual();
    }

    private INotifyCollectionChanged? _hooked;

    public IEnumerable<TreemapItem>? ItemsSource
    {
        get => (IEnumerable<TreemapItem>?)GetValue(ItemsSourceProperty);
        set => SetValue(ItemsSourceProperty, value);
    }

    /// <summary>Raised on double-click over a cell (null when clicking empty space).</summary>
    public event EventHandler<TreemapItem?>? ItemInvoked;

    /// <summary>Raised on right-click (null item = empty area).</summary>
    public event EventHandler<TreemapItem?>? ItemContextMenuRequested;

    private readonly List<(Rect Rect, TreemapItem Item)> _boxes = new();
    private int _hoverIndex = -1;

    public TreemapControl()
    {
        ClipToBounds = true;
        Focusable = false;
        SnapsToDevicePixels = true;
    }

    private void HookCollection(INotifyCollectionChanged? collection, bool attach)
    {
        if (collection is null || ReferenceEquals(collection, _hooked)) return;
        if (_hooked is not null) _hooked.CollectionChanged -= OnCollectionChanged;
        _hooked = attach ? collection : null;
        if (_hooked is not null) _hooked.CollectionChanged += OnCollectionChanged;
    }

    private void OnCollectionChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        // Batch rapid updates into the next arrange pass.
        InvalidateArrange();
        InvalidateVisual();
    }

    protected override Size MeasureOverride(Size availableSize) => availableSize;

    protected override Size ArrangeOverride(Size finalSize)
    {
        Layout(finalSize);
        return finalSize;
    }

    // ---------- Squarified layout (algorithm lives in SquarifiedTreemap) ----------

    private void Layout(Size size)
    {
        _boxes.Clear();
        if (size.Width < 2 || size.Height < 2) return;

        var source = (IEnumerable<TreemapItem>?)GetValue(ItemsSourceProperty);
        if (source is null) return;

        // Collect positive values in source order; the layout sums them in this order
        // (floating-point addition is not associative, so the order is observable).
        var vals = new List<double>();
        var items = new List<TreemapItem>();
        foreach (var item in source)
            if (item.Value > 0) { vals.Add(item.Value); items.Add(item); }
        if (vals.Count == 0) return;

        // SquarifiedTreemap.Layout is pure and unit-tested; it clamps each shrunk dimension to
        // ≥ 0 so a negative width/height never reaches the Rect constructor (which would throw
        // "Width and Height must be non-negative."). Map each box back to its item via SourceIndex.
        var boxes = SquarifiedTreemap.Layout(vals, size.Width, size.Height);
        foreach (var b in boxes)
            _boxes.Add((new Rect(b.X, b.Y, b.Width, b.Height), items[b.SourceIndex]));
    }

    // ---------- Rendering ----------

    protected override void OnRender(DrawingContext dc)
    {
        base.OnRender(dc);
        if (_boxes.Count == 0) return;

        var background = TryFindResource("Brush.AppBackground") as Brush ?? Brushes.Transparent;
        dc.DrawRectangle(background, null, new Rect(0, 0, ActualWidth, ActualHeight));

        var borderBrush = TryFindResource("Brush.Border") as Brush ?? Brushes.Gray;
        var textBrush = TryFindResource("Brush.TextPrimary") as Brush ?? Brushes.White;
        var fontFamily = TryFindResource("Font.Default") as FontFamily
                         ?? new FontFamily("Segoe UI Variable Text, Segoe UI");
        var hoverPen = new Pen(new SolidColorBrush(Color.FromArgb(0x80, 0xFF, 0xFF, 0xFF)), 2);
        hoverPen.Freeze();

        for (int i = 0; i < _boxes.Count; i++)
        {
            var (rect, item) = _boxes[i];
            if (rect.Width < 1 || rect.Height < 1) continue;

            var fill = item.Brush ?? Brushes.Gray;
            dc.DrawRectangle(fill, null, rect);

            // 1px separation border
            if (rect.Width > 3 && rect.Height > 3)
                dc.DrawRectangle(null, new Pen(borderBrush, 1),
                    new Rect(rect.X + 0.5, rect.Y + 0.5, rect.Width - 1, rect.Height - 1));

            if (i == _hoverIndex)
                dc.DrawRectangle(null, hoverPen, rect);

            // Label when the cell is big enough
            if (rect.Width > 46 && rect.Height > 18)
            {
                double fontSize = Math.Min(13, rect.Height * 0.38);
                var typeface = new Typeface(fontFamily, FontStyles.Normal, FontWeights.SemiBold, FontStretches.Normal);
                var ft = new FormattedText(item.Label, CultureInfo.CurrentCulture, FlowDirection.LeftToRight,
                    typeface, fontSize, textBrush, 1.0)
                {
                    MaxTextWidth = rect.Width - 8,
                    MaxLineCount = rect.Height > 34 ? 2 : 1,
                    Trimming = TextTrimming.CharacterEllipsis
                };
                dc.DrawText(ft, new Point(rect.X + 4, rect.Y + 3));
            }
        }
    }

    // ---------- Interaction ----------

    protected override void OnMouseMove(MouseEventArgs e)
    {
        base.OnMouseMove(e);
        int idx = HitTest(e.GetPosition(this));
        if (idx != _hoverIndex)
        {
            _hoverIndex = idx;
            InvalidateVisual();
        }
    }

    protected override void OnMouseLeave(MouseEventArgs e)
    {
        base.OnMouseLeave(e);
        if (_hoverIndex != -1) { _hoverIndex = -1; InvalidateVisual(); }
    }

    protected override void OnMouseLeftButtonDown(MouseButtonEventArgs e)
    {
        base.OnMouseLeftButtonDown(e);
        if (e.ClickCount == 2)
        {
            ItemInvoked?.Invoke(this, HitTestItem(e.GetPosition(this)));
            e.Handled = true;
        }
    }

    protected override void OnMouseRightButtonDown(MouseButtonEventArgs e)
    {
        base.OnMouseRightButtonDown(e);
        ItemContextMenuRequested?.Invoke(this, HitTestItem(e.GetPosition(this)));
        e.Handled = true;
    }

    private int HitTest(Point p)
    {
        for (int i = _boxes.Count - 1; i >= 0; i--)
            if (_boxes[i].Rect.Contains(p)) return i;
        return -1;
    }

    private TreemapItem? HitTestItem(Point p)
    {
        int idx = HitTest(p);
        return idx >= 0 ? _boxes[idx].Item : null;
    }
}