using System;
using System.Collections.Generic;

// Exact replica of TreemapControl.Layout()'s floating-point arithmetic.
// Measures how often the strip-shrink produces a negative rect dimension
// (which makes `new Rect(...)` throw "Width and Height must be non-negative.").

static class Sim
{
    // Verbatim copy of TreemapControl.RowWorstRatio
    private static double RowWorstRatio(double rowMax, double rowMin, double rowSum, double stripLength, double unit)
    {
        double t = rowSum * unit / stripLength;
        if (t <= 0) return double.MaxValue;
        double lenMax = rowMax * unit / t;
        double lenMin = rowMin * unit / t;
        return Math.Max(
            Math.Max(lenMax / t, t / lenMax),
            Math.Max(lenMin / t, t / lenMin));
    }

    // Runs the Layout() loop over one dataset; returns true if any shrink produced a
    // negative dimension (i.e. `new Rect(...)` would throw).
    // fixedLogic=true applies the shipped fix (clamp shrunk dim to >=0, break on degenerate).
    private static bool RunDataset(List<double> values, double W, double H, bool fixedLogic, out double worstNeg)
    {
        worstNeg = 0;
        double total = 0;
        foreach (var v in values) total += v; // matches Layout(): sums in SOURCE order, before sorting
        if (values.Count == 0 || total <= 0) return false;

        var sorted = new List<double>(values);
        sorted.Sort((a, b) => b.CompareTo(a));

        double unit = (W * H) / total;
        double rw = W, rh = H; // rect.Width / rect.Height
        int i = 0;
        while (i < sorted.Count)
        {
            bool horizontal = rw >= rh;
            double stripLength = horizontal ? rw : rh;

            double rowSum = 0, rowMax = 0, rowMin = double.MaxValue;
            double worst = double.MaxValue;
            int j = i;
            while (j < sorted.Count)
            {
                double v = sorted[j];
                double newSum = rowSum + v;
                double newMax = Math.Max(rowMax, v);
                double newMin = Math.Min(rowMin, v);
                double ratio = RowWorstRatio(newMax, newMin, newSum, stripLength, unit);
                if (rowSum == 0 || ratio <= worst)
                {
                    rowSum = newSum; rowMax = newMax; rowMin = newMin; worst = ratio;
                    j++;
                }
                else break;
            }

            double t = rowSum * unit / stripLength;
            double newH, newW;
            if (fixedLogic)
            {
                // Shipped fix: clamp the shrunk dimension to >= 0 and stop when degenerate.
                newW = horizontal ? rw : Math.Max(0.0, rw - t);
                newH = horizontal ? Math.Max(0.0, rh - t) : rh;
                if (newW <= 0 || newH <= 0) break;
            }
            else
            {
                newH = horizontal ? rh - t : rh;
                newW = horizontal ? rw : rw - t;
                if (newH < 0 || newW < 0)
                {
                    double neg = Math.Min(newH, newW);
                    if (worstNeg == 0 || neg < worstNeg) worstNeg = neg;
                    return true;
                }
            }
            rw = newW; rh = newH;
            i = j;
        }
        return false;
    }

    public static void Run(string[] args)
    {
        int datasets = args.Length > 1 ? int.Parse(args[1]) : 20000;
        int seed = args.Length > 2 ? int.Parse(args[2]) : 12345;
        var rng = new Random(seed);

        // Dataset shapes a real treemap can show:
        //  - "dirs": skewed directory sizes (log-normal), few..many items
        //  - "files": skewed file sizes at a leaf node
        //  - "uniform": near-equal values (worst case for exact tiling)
        //  - "mixed": a few huge + many tiny (extreme skew)
        var shapes = new (string Name, Func<int, List<double>> Gen)[]
        {
            ("lognormal-2..64",   n => LogNormal(n, rng)),
            ("lognormal-64..512", n => LogNormal(n, rng)),
            ("lognormal-512..4096", n => LogNormal(n, rng)),
            ("uniform",           n => Uniform(n, rng)),
            ("mixed-huge",        n => MixedHuge(n, rng)),
            ("two-values",        n => new List<double> { 1_000_000_000 * (1 + rng.NextDouble()), 1 + rng.NextDouble() * 1000 }),
            ("geometric",         n => Geometric(n, rng)),
        };

        foreach (var (name, gen) in shapes)
        {
            int hitsOld = 0, hitsFixed = 0;
            double worst = 0;
            for (int d = 0; d < datasets; d++)
            {
                int count = 2 + rng.Next(0, name.Contains("4096") ? 4095 : name.Contains("512") ? 449 : 63);
                var values = gen(count);
                // Plausible treemap viewport sizes (tab content area)
                double W = 300 + rng.NextDouble() * 1000;
                double H = 150 + rng.NextDouble() * 550;
                if (RunDataset(values, W, H, fixedLogic: false, out double neg))
                {
                    hitsOld++;
                    if (neg < worst || worst == 0) worst = neg;
                }
                if (RunDataset(values, W, H, fixedLogic: true, out _)) hitsFixed++;
            }
            Console.WriteLine($"{name,-22} datasets={datasets,6}  OLD throws={hitsOld,6} ({100.0 * hitsOld / datasets:F2}%)  FIXED throws={hitsFixed,6}  worst={worst:E3}");
        }
    }

    private static List<double> LogNormal(int n, Random rng)
    {
        var list = new List<double>(n);
        for (int k = 0; k < n; k++)
            list.Add(Math.Max(1.0, Math.Exp(rng.NextDouble() * 16) * (1 + rng.NextDouble())));
        return list;
    }

    private static List<double> Uniform(int n, Random rng)
    {
        var list = new List<double>(n);
        for (int k = 0; k < n; k++) list.Add(1000 + rng.NextDouble() * 1000);
        return list;
    }

    private static List<double> MixedHuge(int n, Random rng)
    {
        var list = new List<double>(n);
        for (int k = 0; k < n; k++)
            list.Add(rng.NextDouble() < 0.02 ? 1e9 * (1 + rng.NextDouble()) : 1 + rng.NextDouble() * 10000);
        return list;
    }

    private static List<double> Geometric(int n, Random rng)
    {
        var list = new List<double>(n);
        double v = 1;
        for (int k = 0; k < n; k++) { list.Add(v); v *= 1.0 + rng.NextDouble(); }
        return list;
    }
}