using ABDiskAnalyzer.Models;

namespace ABDiskAnalyzer.Utilities;

/// <summary>Formats byte counts per user settings (IEC binary units).</summary>
public static class SizeFormatter
{
    private static readonly string[] Units = { "B", "KiB", "MiB", "GiB", "TiB", "PiB" };

    public static string Format(long bytes, SizeUnitMode mode, int precision)
    {
        if (bytes < 0) bytes = 0;
        if (mode == SizeUnitMode.Auto)
        {
            int unit = 0;
            double v = bytes;
            while (v >= 1024 && unit < Units.Length - 1) { v /= 1024; unit++; }
            return unit == 0 ? $"{bytes} {Units[0]}" : $"{v.ToString("F" + precision)} {Units[unit]}";
        }

        int index = mode switch
        {
            SizeUnitMode.Bytes => 0,
            SizeUnitMode.KiB => 1,
            SizeUnitMode.MiB => 2,
            SizeUnitMode.GiB => 3,
            SizeUnitMode.TiB => 4,
            SizeUnitMode.PiB => 5,
            _ => 0
        };
        double value = index == 0 ? bytes : (double)bytes / Math.Pow(1024, index);
        return value.ToString("F" + precision);
    }

    public static string FormatWithUnit(long bytes, SizeUnitMode mode, int precision)
    {
        var s = Format(bytes, mode, precision);
        return s.EndsWith("B") ? s : s + " " + Units[UnitIndex(mode)];
    }

    private static int UnitIndex(SizeUnitMode mode) => mode switch
    {
        SizeUnitMode.Bytes => 0,
        SizeUnitMode.KiB => 1,
        SizeUnitMode.MiB => 2,
        SizeUnitMode.GiB => 3,
        SizeUnitMode.TiB => 4,
        SizeUnitMode.PiB => 5,
        _ => -1
    };
}