using System.Globalization;
using System.Windows;
using System.Windows.Data;
using ABDiskAnalyzer.Models;
using ABDiskAnalyzer.Utilities;

namespace ABDiskAnalyzer.Infrastructure;

public class BoolToVisibilityConverter : IValueConverter
{
    public bool Invert { get; set; }
    public object Convert(object? value, Type targetType, object? parameter, CultureInfo culture)
    {
        var b = value is bool bb && bb;
        if (parameter is string p && p == "Inverse") b = !b;
        if (Invert) b = !b;
        return b ? Visibility.Visible : Visibility.Collapsed;
    }
    public object ConvertBack(object? value, Type targetType, object? parameter, CultureInfo culture)
        => throw new NotSupportedException();
}

public class InverseBoolConverter : IValueConverter
{
    public object Convert(object? value, Type targetType, object? parameter, CultureInfo culture)
        => value is not bool b || !b;
    public object ConvertBack(object? value, Type targetType, object? parameter, CultureInfo culture)
        => throw new NotSupportedException();
}

/// <summary>Converts a byte count to a formatted size string using current settings.</summary>
public class SizeConverter : IValueConverter
{
    /// <summary>Optional explicit precision override; when null the settings value is used.</summary>
    public int? Precision { get; set; }

    public object Convert(object? value, Type targetType, object? parameter, CultureInfo culture)
    {
        if (value is not long bytes) return "0 B";
        var mode = parameter as SizeUnitMode? ?? AppServices.Settings.Current.SizeUnit;
        var precision = Precision ?? AppServices.Settings.Current.DecimalPrecision;
        return SizeFormatter.Format(bytes, mode, precision);
    }
    public object ConvertBack(object? value, Type targetType, object? parameter, CultureInfo culture)
        => throw new NotSupportedException();
}

/// <summary>Converts a 0..100 percentage value to the 0..1 range expected by PercentBar.</summary>
public class PercentTo01Converter : IValueConverter
{
    public object Convert(object? value, Type targetType, object? parameter, CultureInfo culture)
    {
        double v = value is double d ? d : 0;
        if (v < 0) v = 0; else if (v > 100) v = 100;
        return v / 100.0;
    }
    public object ConvertBack(object? value, Type targetType, object? parameter, CultureInfo culture)
        => throw new NotSupportedException();
}

/// <summary>Converts a ratio (0..1) to a percentage string.</summary>
public class PercentConverter : IValueConverter
{
    public object Convert(object? value, Type targetType, object? parameter, CultureInfo culture)
    {
        double ratio = value is double d ? d : 0;
        return ratio.ToString("P1", culture);
    }
    public object ConvertBack(object? value, Type targetType, object? parameter, CultureInfo culture)
        => throw new NotSupportedException();
}

public class NullToVisibilityConverter : IValueConverter
{
    public object Convert(object? value, Type targetType, object? parameter, CultureInfo culture)
        => value is null ? Visibility.Visible : Visibility.Collapsed;
    public object ConvertBack(object? value, Type targetType, object? parameter, CultureInfo culture)
        => throw new NotSupportedException();
}

/// <summary>Visible when the bound string is non-empty; collapsed when empty/null.</summary>
public class StringEmptyToVisibilityConverter : IValueConverter
{
    public object Convert(object? value, Type targetType, object? parameter, CultureInfo culture)
        => string.IsNullOrEmpty(value as string) ? Visibility.Collapsed : Visibility.Visible;
    public object ConvertBack(object? value, Type targetType, object? parameter, CultureInfo culture)
        => throw new NotSupportedException();
}

/// <summary>
/// Display-only mapping for <see cref="UpdateCheckFrequency"/> (spec §13): the
/// Settings window must show friendly labels ("Every 24 hours"), never the raw
/// enum identifiers ("Every24Hours"). Enum values, serialization and scheduling
/// behaviour are untouched — this converter only affects what the combo displays.
/// </summary>
public class UpdateFrequencyLabelConverter : IValueConverter
{
    public static readonly UpdateFrequencyLabelConverter Instance = new();

    public object Convert(object? value, Type targetType, object? parameter, CultureInfo culture)
        => value is UpdateCheckFrequency frequency ? LabelFor(frequency) : value?.ToString() ?? "";

    public static string LabelFor(UpdateCheckFrequency frequency) => frequency switch
    {
        UpdateCheckFrequency.EveryLaunch => "Every launch",
        UpdateCheckFrequency.Every24Hours => "Every 24 hours",
        UpdateCheckFrequency.Every7Days => "Every 7 days",
        UpdateCheckFrequency.Every30Days => "Every 30 days",
        _ => frequency.ToString()
    };

    public object ConvertBack(object? value, Type targetType, object? parameter, CultureInfo culture)
        => throw new NotSupportedException();
}