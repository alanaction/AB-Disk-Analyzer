using System.Windows;
using ABDiskAnalyzer.Models;

namespace ABDiskAnalyzer.Infrastructure;

/// <summary>Swaps the active theme resource dictionary at runtime.</summary>
public static class ThemeService
{
    private const string DarkUri = "pack://application:,,,/Resources/Branding/DarkTheme.xaml";
    private const string LightUri = "pack://application:,,,/Resources/Branding/LightTheme.xaml";

    public static ThemeMode EffectiveMode(ThemeMode setting) => setting switch
    {
        ThemeMode.System => IsLightSystemTheme() ? ThemeMode.Light : ThemeMode.Dark,
        _ => setting
    };

    public static void Apply(ThemeMode setting)
    {
        var mode = EffectiveMode(setting);
        var uri = mode == ThemeMode.Light ? LightUri : DarkUri;
        var app = Application.Current;
        if (app is null) return;

        // Replace only the theme dictionary (the last merged dictionary).
        var merged = app.Resources.MergedDictionaries;
        for (int i = merged.Count - 1; i >= 0; i--)
        {
            if (merged[i].Source is not null &&
                (merged[i].Source.OriginalString.EndsWith("DarkTheme.xaml") ||
                 merged[i].Source.OriginalString.EndsWith("LightTheme.xaml")))
            {
                merged.RemoveAt(i);
            }
        }
        var dict = new ResourceDictionary { Source = new System.Uri(uri, System.UriKind.Absolute) };
        merged.Add(dict);
    }

    private static bool IsLightSystemTheme()
    {
        try
        {
            using var key = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(
                @"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
            var value = key?.GetValue("AppsUseLightTheme");
            return value is int i && i == 1;
        }
        catch { return false; }
    }
}