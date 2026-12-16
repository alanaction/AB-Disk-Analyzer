using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using System.Windows.Media.Imaging;

// Identifies which WPF operations throw "Width and Height must be non-negative."
// Each operation is isolated; exceptions are reported with type + message (+ stack for hits).

static class Probe
{
    private static int _throws;
    private static int _hits;

    private static void Try(string name, Action action)
    {
        try
        {
            action();
            Console.WriteLine($"ok      {name}");
        }
        catch (Exception ex)
        {
            _throws++;
            var hit = ex.Message.Contains("non-negative", StringComparison.OrdinalIgnoreCase);
            if (hit) _hits++;
            Console.WriteLine($"THROW   {name} :: {ex.GetType().Name}: {ex.Message}");
            if (hit) Console.WriteLine(ex.StackTrace);
        }
    }

    [STAThread]
    private static void Main(string[] args)
    {
        if (args.Length > 0 && args[0] == "simulate") { Sim.Run(args); return; }

        Console.WriteLine("=== FrameworkElement size DPs ===");
        Try("TextBlock.Width=-1", () => { var t = new TextBlock { Width = -1 }; });
        Try("TextBlock.Height=-1", () => { var t = new TextBlock { Height = -1 }; });
        Try("TextBlock.MinWidth=-1", () => { var t = new TextBlock { MinWidth = -1 }; });
        Try("TextBlock.MaxWidth=-1", () => { var t = new TextBlock { MaxWidth = -1 }; });
        Try("TextBlock.MinHeight=-1", () => { var t = new TextBlock { MinHeight = -1 }; });
        Try("TextBlock.MaxHeight=-1", () => { var t = new TextBlock { MaxHeight = -1 }; });
        Try("TextBlock.FontSize=-1", () => { var t = new TextBlock { FontSize = -1 }; });
        Try("Button.Width=-1", () => { var b = new Button { Width = -1 }; });
        Try("Border.Width=-1", () => { var b = new Border { Width = -1 }; });
        Try("Image.Width=-1", () => { var i = new Image { Width = -1 }; });
        Try("ProgressBar.Width=-1", () => { var p = new ProgressBar { Width = -1 }; });
        Try("ProgressBar.Value=-1 (Min0 Max100)", () => { var p = new ProgressBar { Minimum = 0, Maximum = 100, Value = -1 }; });
        Try("Window.Width=-1", () => { var w = new Window { Width = -1 }; });
        Try("Window.Height=-1", () => { var w = new Window { Height = -1 }; });
        Try("ContextMenu.Width=-1", () => { var c = new ContextMenu { Width = -1 }; });
        Try("Popup.Width=-1", () => { var p = new Popup { Width = -1 }; });
        Try("ToolTip.Width=-1", () => { var t = new ToolTip { Width = -1 }; });

        Console.WriteLine("=== GridLength / DataGridLength ===");
        Try("new GridLength(-1)", () => { var g = new GridLength(-1); });
        Try("RowDefinition.Height=GridLength(-1)", () => { var r = new RowDefinition { Height = new GridLength(-1) }; });
        Try("ColumnDefinition.Width=GridLength(-1)", () => { var c = new ColumnDefinition { Width = new GridLength(-1) }; });
        Try("new DataGridLength(-1)", () => { var d = new DataGridLength(-1); });
        Try("DataGridTextColumn.Width=DataGridLength(-1)", () =>
        {
            var col = new DataGridTextColumn { Width = new DataGridLength(-1) };
        });
        Try("DataGrid.RowHeight=-1", () => { var g = new DataGrid { RowHeight = -1 }; });

        Console.WriteLine("=== Measure / Arrange with negative size ===");
        Try("TextBlock.Measure(Size(-1,-1))", () => { var t = new TextBlock { Text = "x" }; t.Measure(new Size(-1, -1)); });
        Try("TextBlock.Measure(Size(100,-1))", () => { var t = new TextBlock { Text = "x" }; t.Measure(new Size(100, -1)); });
        Try("TextBlock.Arrange(Rect(-10x-10))", () => { var t = new TextBlock { Text = "x" }; t.Arrange(new Rect(0, 0, -10, -10)); });
        Try("DataGrid.Arrange(Rect(0,0,-10,-10))", () => { var g = new DataGrid(); g.Arrange(new Rect(0, 0, -10, -10)); });
        Try("TextBlock.Measure(Size(NaN,NaN))", () => { var t = new TextBlock { Text = "x" }; t.Measure(new Size(double.NaN, double.NaN)); });
        Try("Grid.Measure(Size(-1,-1))", () => { var g = new Grid(); g.Measure(new Size(-1, -1)); });
        Try("DataGrid.Measure(Size(-1,-1))", () => { var g = new DataGrid(); g.Measure(new Size(-1, -1)); });
        Try("ScrollViewer.Measure(Size(-1,-1))", () => { var s = new ScrollViewer(); s.Measure(new Size(-1, -1)); });
        Try("ScrollViewer.ScrollToVerticalOffset(-1)", () => { var s = new ScrollViewer(); s.ScrollToVerticalOffset(-1); });

        Console.WriteLine("=== FormattedText ===");
        Try("FormattedText emSize=-1", () =>
        {
            var ft = new FormattedText("x", CultureInfo.InvariantCulture, FlowDirection.LeftToRight,
                new Typeface(new FontFamily("Segoe UI"), FontStyles.Normal, FontWeights.Normal, FontStretches.Normal),
                -1, Brushes.Black, 1.0);
        });
        Try("FormattedText MaxTextWidth=-1", () =>
        {
            var ft = new FormattedText("x", CultureInfo.InvariantCulture, FlowDirection.LeftToRight,
                new Typeface(new FontFamily("Segoe UI"), FontStyles.Normal, FontWeights.Normal, FontStretches.Normal),
                12, Brushes.Black, 1.0) { MaxTextWidth = -1 };
        });
        Try("FormattedText MaxLineCount=-1", () =>
        {
            var ft = new FormattedText("x", CultureInfo.InvariantCulture, FlowDirection.LeftToRight,
                new Typeface(new FontFamily("Segoe UI"), FontStyles.Normal, FontWeights.Normal, FontStretches.Normal),
                12, Brushes.Black, 1.0) { MaxLineCount = -1 };
        });

        Console.WriteLine("=== Bitmaps ===");
        Try("RenderTargetBitmap(-1,-1,96,96)", () => { var rt = new RenderTargetBitmap(-1, -1, 96, 96, PixelFormats.Pbgra32); });
        Try("WriteableBitmap(-1,-1,96,96)", () => { var wb = new WriteableBitmap(-1, -1, 96, 96, PixelFormats.Pbgra32, null); });
        Try("BitmapImage.DecodePixelWidth=-1", () => { var bi = new System.Windows.Media.Imaging.BitmapImage { DecodePixelWidth = -1 }; });

        Console.WriteLine("=== DrawingContext with negative geometry ===");
        Try("DrawRectangle negative rect (RTB)", () =>
        {
            var rt = new RenderTargetBitmap(10, 10, 96, 96, PixelFormats.Pbgra32);
            var dv = new DrawingVisual();
            using (var dc = dv.RenderOpen())
            {
                dc.DrawRectangle(Brushes.Black, null, new Rect(0, 0, -10, -10));
            }
            rt.Render(dv);
        });
        Try("DrawRoundedRectangle negative (RTB)", () =>
        {
            var rt = new RenderTargetBitmap(10, 10, 96, 96, PixelFormats.Pbgra32);
            var dv = new DrawingVisual();
            using (var dc = dv.RenderOpen())
            {
                dc.DrawRoundedRectangle(Brushes.Black, null, new Rect(0, 0, -10, -10), 5, 5);
            }
            rt.Render(dv);
        });
        Try("DrawRectangle negative via RenderOpen", () =>
        {
            var dv = new DrawingVisual();
            using (var dc = dv.RenderOpen())
            {
                dc.DrawRectangle(Brushes.Black, null, new Rect(0, 0, -10, -10));
            }
        });
        Try("PushClip negative RectangleGeometry", () =>
        {
            var dv = new DrawingVisual();
            using (var dc = dv.RenderOpen())
            {
                dc.PushClip(new RectangleGeometry(new Rect(0, 0, -10, -10)));
                dc.DrawRectangle(Brushes.Black, null, new Rect(0, 0, 10, 10));
                dc.Pop();
            }
        });

        Console.WriteLine("=== Misc structures (expected ok) ===");
        Try("new Thickness(-1,0,0,0)", () => { var th = new Thickness(-1, 0, 0, 0); });
        Try("new Rect(0,0,-1,-1)", () => { var r = new Rect(0, 0, -1, -1); });
        Try("new Size(-1,-1)", () => { var s = new Size(-1, -1); });

        Console.WriteLine($"--- done: {_throws} throws, {_hits} 'non-negative' hits ---");
    }
}