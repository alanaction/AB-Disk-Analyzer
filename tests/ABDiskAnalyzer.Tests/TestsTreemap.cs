using System;
using System.Collections.Generic;
using ABDiskAnalyzer.Controls;

namespace ABDiskAnalyzer.Tests;

/// <summary>
/// Regression tests for the squarified treemap layout (SquarifiedTreemap).
///
/// Guards the fix for the "Width and Height must be non-negative." crash: the strip-shrink
/// accumulates double rounding error, and in exact arithmetic the strips tile the source rect
/// perfectly (final dimension = 0), but a strip thickness can overshoot the remaining dimension
/// by ~1 ulp. The layout clamps each shrunk dimension to >= 0 and stops when the rect degenerates,
/// so no negative width/height ever reaches a Rect constructor (which throws on any negative).
/// </summary>
public static partial class Tests
{
    public static void RunTreemap()
    {
        T33_SquarifiedTreemapLayout();
    }

    // ---------- T33 ----------
    private static void T33_SquarifiedTreemapLayout()
    {
        Harness.Run("T33", "Squarified treemap layout tiles the source rect (no negative dims, extent == w x h)", () =>
        {
            // Fixed seed → deterministic, reproducible.
            var rng = new Random(20261216);

            // Dataset shapes a real treemap can show: skewed directory/file sizes (log-normal),
            // near-equal values, a few huge + many tiny, two values, and geometric growth.
            int totalDatasets = 0, totalBoxes = 0, droppedDatasets = 0;
            double worstAreaDeficit = 0;
            double worstExtentDeviation = 0;

            void CheckDataset(List<double> values, double w, double h)
            {
                totalDatasets++;
                int positive = 0;
                foreach (var v in values) if (v > 0) positive++;

                List<SquarifiedTreemap.Box> boxes;
                try
                {
                    boxes = SquarifiedTreemap.Layout(values, w, h);
                }
                catch (Exception ex)
                {
                    throw new AssertionException($"Layout threw on a {positive}-value dataset: {ex.Message}");
                }

                // Core invariant: no box may have a negative dimension or position. This is exactly
                // the quantity that previously reached `new Rect(...)` and threw the crash message.
                double area = 0, extX = 0, extY = 0;
                foreach (var b in boxes)
                {
                    if (b.Width < 0 || b.Height < 0)
                        throw new AssertionException(
                            $"negative box dimension: W={b.Width:E3} H={b.Height:E3}");
                    if (b.X < 0 || b.Y < 0)
                        throw new AssertionException(
                            $"negative box position: X={b.X:E3} Y={b.Y:E3}");
                    if (b.X + b.Width > w + 1e-6 || b.Y + b.Height > h + 1e-6)
                        throw new AssertionException(
                            $"box escapes the source rect: W={w} H={h} box ends at {b.X + b.Width:E3}x{b.Y + b.Height:E3}");
                    if (!double.IsNaN(b.Width) && !double.IsNaN(b.Height) &&
                        !double.IsInfinity(b.Width) && !double.IsInfinity(b.Height))
                        area += b.Width * b.Height;
                    extX = Math.Max(extX, b.X + b.Width);
                    extY = Math.Max(extY, b.Y + b.Height);
                }
                worstExtentDeviation = Math.Max(worstExtentDeviation,
                    Math.Max(Math.Abs(extX - w) / Math.Max(1, w), Math.Abs(extY - h) / Math.Max(1, h)));

                totalBoxes += boxes.Count;

                // The layout must place every positive value (the degenerate-break only fires once
                // the rect is fully consumed, i.e. after the last strip). Area is conserved to ~1 ulp.
                if (boxes.Count != positive) droppedDatasets++;
                double expect = w * h;
                double deficit = expect - area;
                if (deficit > worstAreaDeficit) worstAreaDeficit = deficit;
            }

            for (int d = 0; d < 4000; d++)
            {
                double w = 2 + rng.NextDouble() * 1278;   // viewport 2..1280 wide
                double h = 2 + rng.NextDouble() * 798;    // viewport 2..800 tall
                int shape = rng.Next(6);
                switch (shape)
                {
                    case 0: CheckDataset(LogNormal(2 + rng.Next(63), rng), w, h); break;
                    case 1: CheckDataset(LogNormal(64 + rng.Next(449), rng), w, h); break;
                    case 2: CheckDataset(Uniform(2 + rng.Next(63), rng), w, h); break;
                    case 3: CheckDataset(MixedHuge(64 + rng.Next(449), rng), w, h); break;
                    case 4:
                        CheckDataset(new List<double> { 1e9 * (1 + rng.NextDouble()), 1 + rng.NextDouble() * 1000 }, w, h);
                        break;
                    case 5: CheckDataset(Geometric(2 + rng.Next(63), rng), w, h); break;
                }
            }

            Harness.Assert(droppedDatasets == 0,
                $"every positive value must be laid out (datasets with dropped values: {droppedDatasets}/{totalDatasets})");
            // Area conservation: a perfect tiling sums to w*h; floating point may differ by ~1 ulp.
            // Allow a generous relative tolerance to stay robust without hiding gross under-coverage.
            Harness.Assert(worstAreaDeficit < 1.0,
                $"box area must conserve the viewport area (worst deficit {worstAreaDeficit:E3} px^2)");
            // Tiling invariant: the union of cells must be exactly the source rect. Area alone cannot
            // detect a transposed layout (swap preserves area), so check the extent on both axes.
            Harness.Assert(worstExtentDeviation < 1e-9,
                $"cell union must cover the viewport rect (worst relative deviation {worstExtentDeviation:E3})");
        });
    }

    // ---------- generators (mirror the simulation harness) ----------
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