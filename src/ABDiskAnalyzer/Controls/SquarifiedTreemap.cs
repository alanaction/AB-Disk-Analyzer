using System;
using System.Collections.Generic;

namespace ABDiskAnalyzer.Controls;

/// <summary>
/// Pure squarified treemap layout (Bruls, Huizing &amp; van Wijk). Deliberately free of
/// WPF types so the algorithm is unit-testable and cannot throw on floating-point rounding.
///
/// The strip-shrink accumulates double rounding error; in exact arithmetic the strips tile the
/// source rect perfectly (final dimension = 0), but a strip thickness can overshoot the remaining
/// dimension by ~1 ulp. <see cref="Layout"/> clamps each shrunk dimension to ≥ 0 and stops when
/// the rect degenerates, so a negative width/height never escapes to a caller that would reject it.
/// </summary>
public static class SquarifiedTreemap
{
    /// <summary>A laid-out cell as plain geometry, plus the index (into the input value list)
    /// of the value it represents, so callers can pair it with their own payload.</summary>
    public readonly struct Box
    {
        public readonly double X;
        public readonly double Y;
        public readonly double Width;
        public readonly double Height;
        public readonly int SourceIndex;

        public Box(double x, double y, double width, double height, int sourceIndex)
        {
            X = x; Y = y; Width = width; Height = height; SourceIndex = sourceIndex;
        }
    }

    /// <summary>
    /// Lays out <paramref name="values"/> (source order; summed in that order, then sorted
    /// descending) into a <paramref name="width"/>×<paramref name="height"/> rect.
    /// Returns one box per positive value. Non-positive values are ignored. Never throws on
    /// negative dimensions. Returns an empty list when the rect is smaller than 2×2 or there is
    /// no positive total.
    /// </summary>
    public static List<Box> Layout(IReadOnlyList<double> values, double width, double height)
    {
        var boxes = new List<Box>();
        if (width < 2 || height < 2) return boxes;

        // Filter and sum in SOURCE order (floating-point addition is not associative, so the
        // summation order is part of the algorithm's observable behaviour).
        var sorted = new List<(double Value, int Index)>();
        double total = 0;
        for (int idx = 0; idx < values.Count; idx++)
        {
            double v = values[idx];
            if (v > 0) { sorted.Add((v, idx)); total += v; }
        }
        if (sorted.Count == 0 || total <= 0) return boxes;

        sorted.Sort((a, b) => b.Value.CompareTo(a.Value));

        // Area per unit of value; constant for the whole layout.
        double unit = (width * height) / total;

        double rx = 0, ry = 0, rw = width, rh = height;
        int i = 0;
        while (i < sorted.Count)
        {
            bool horizontal = rw >= rh;
            double stripLength = horizontal ? rw : rh;

            // Greedy row construction: keep adding values while the worst aspect ratio improves.
            double rowSum = 0, rowMax = 0, rowMin = double.MaxValue;
            double worst = double.MaxValue;
            int j = i;
            while (j < sorted.Count)
            {
                double v = sorted[j].Value;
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

            // Lay the row out as a strip of thickness t along the strip length.
            double t = rowSum * unit / stripLength;
            // Cells advance along the strip's own axis: X from rx for horizontal strips,
            // Y from ry for vertical ones (must match the Box placement below).
            double pos = horizontal ? rx : ry;
            for (int k = i; k < j; k++)
            {
                double len = sorted[k].Value * unit / t; // = v * stripLength / rowSum
                // A horizontal strip runs along the width: cells advance along X (pos) at
                // fixed y=ry with height t. A vertical strip runs along the height: cells
                // advance along Y at fixed x=rx with width t. (The axes were previously
                // swapped, so the union of cells was never the source rectangle -- user
                // report 2026-12-16: blocks outside the boundary, not scaling with size.)
                var box = horizontal
                    ? new Box(pos, ry, len, t, sorted[k].Index)
                    : new Box(rx, pos, t, len, sorted[k].Index);
                boxes.Add(box);
                pos += len;
            }

            // Shrink the remaining rect by the strip thickness, clamping each dimension to ≥ 0.
            // Rounding can make a shrunk dimension negative by ~1 ulp; clamping keeps the rect
            // valid, and we stop as soon as it degenerates (no space left to lay out more).
            double shrunkW = horizontal ? rw : Math.Max(0.0, rw - t);
            double shrunkH = horizontal ? Math.Max(0.0, rh - t) : rh;
            if (shrunkW <= 0 || shrunkH <= 0) break;
            if (horizontal) { ry += t; rh = shrunkH; }
            else { rx += t; rw = shrunkW; }
            i = j;
        }
        return boxes;
    }

    /// <summary>Worst aspect ratio of a row laid out as a strip of length L.</summary>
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
}