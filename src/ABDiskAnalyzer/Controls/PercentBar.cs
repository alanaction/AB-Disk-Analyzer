using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

namespace ABDiskAnalyzer.Controls;

/// <summary>
/// A compact horizontal percentage bar used inside data grid cells and panels.
/// Renders a track and a fill proportional to Value (0..1), inset slightly from
/// the control edges so the bar never spans the full column. Theme colours are
/// resolved from the active theme dictionary so it works in both themes.
/// </summary>
public sealed class PercentBar : Control
{
    public static readonly DependencyProperty ValueProperty =
        DependencyProperty.Register(nameof(Value), typeof(double), typeof(PercentBar),
            new FrameworkPropertyMetadata(0.0, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty FillBrushProperty =
        DependencyProperty.Register(nameof(FillBrush), typeof(Brush), typeof(PercentBar),
            new PropertyMetadata(null));

    public static readonly DependencyProperty TrackBrushProperty =
        DependencyProperty.Register(nameof(TrackBrush), typeof(Brush), typeof(PercentBar),
            new PropertyMetadata(null));

    /// <summary>Percentage value in the range 0..1.</summary>
    public double Value
    {
        get => (double)GetValue(ValueProperty);
        set => SetValue(ValueProperty, Math.Clamp(value, 0.0, 1.0));
    }

    public Brush? FillBrush
    {
        get => (Brush?)GetValue(FillBrushProperty);
        set => SetValue(FillBrushProperty, value);
    }

    public Brush? TrackBrush
    {
        get => (Brush?)GetValue(TrackBrushProperty);
        set => SetValue(TrackBrushProperty, value);
    }

    static PercentBar()
    {
        // Default styling hooks
        DefaultStyleKeyProperty.OverrideMetadata(typeof(PercentBar),
            new FrameworkPropertyMetadata(typeof(PercentBar)));
    }

    public PercentBar()
    {
        Height = 10;
        MinWidth = 40;
        SnapsToDevicePixels = true;
    }

    protected override void OnRender(DrawingContext drawingContext)
    {
        double w = ActualWidth, h = ActualHeight;
        if (w <= 0 || h <= 0) return;

        var track = TrackBrush ?? TryResource("Brush.Track") ?? Brushes.Transparent;
        var fill = FillBrush ?? TryResource("Brush.Accent") ?? Brushes.DodgerBlue;

        // Small horizontal inset so the bar does not touch the column/panel edges
        // (the fill stays proportional to the inset width, not the raw control width).
        const double inset = 4;
        double innerW = w - 2 * inset;
        if (innerW <= 0) return;

        double radius = h / 2;
        drawingContext.DrawRoundedRectangle(track, null, new Rect(inset, 0, innerW, h), radius, radius);

        double fillWidth = Math.Max(0, Math.Min(innerW, innerW * Value));
        if (fillWidth > 0.5)
            drawingContext.DrawRoundedRectangle(fill, null, new Rect(inset, 0, fillWidth, h), radius, radius);
    }

    private Brush? TryResource(string key) =>
        TryFindResource(key) as Brush;
}