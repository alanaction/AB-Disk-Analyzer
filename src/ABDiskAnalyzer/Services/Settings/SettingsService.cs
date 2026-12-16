using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;
using ABDiskAnalyzer.Models;

namespace ABDiskAnalyzer.Services.Settings;

/// <summary>
/// Portable settings storage. Saves a JSON file next to the executable.
/// If the directory is not writable the service falls back to in-memory settings
/// and raises StorageUnavailable so the UI can notify the user.
/// </summary>
public sealed class SettingsService
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        // Window position defaults to double.NaN ("no saved position"); STJ throws on
        // NaN/Infinity unless named floating-point literals are allowed.
        NumberHandling = JsonNumberHandling.AllowNamedFloatingPointLiterals
    };

    public AppSettings Current { get; private set; } = new();
    public string SettingsFilePath { get; }
    public bool StorageUnavailable { get; private set; }
    public string? StorageMessage { get; private set; }

    public SettingsService()
    {
        try
        {
            var dir = AppContext.BaseDirectory;
            SettingsFilePath = Path.Combine(dir, "ABDiskAnalyzer.settings.json");
        }
        catch
        {
            SettingsFilePath = "";
        }
    }

    public void Load()
    {
        try
        {
            if (SettingsFilePath.Length > 0 && File.Exists(SettingsFilePath))
            {
                var loaded = JsonSerializer.Deserialize<AppSettings>(File.ReadAllText(SettingsFilePath), JsonOptions);
                if (loaded is not null) Current = loaded;
            }
            StorageUnavailable = false;
        }
        catch (Exception ex)
        {
            Current = new AppSettings();
            StorageUnavailable = true;
            StorageMessage = $"Settings file could not be read: {ex.Message}";
        }
    }

    public void Save()
    {
        try
        {
            if (SettingsFilePath.Length == 0) { MarkUnavailable("Settings storage path unknown."); return; }
            File.WriteAllText(SettingsFilePath, JsonSerializer.Serialize(Current, JsonOptions));
            StorageUnavailable = false;
            StorageMessage = null;
        }
        catch (Exception ex)
        {
            MarkUnavailable(ex.Message);
        }
    }

    public void RestoreDefaults()
    {
        Current = new AppSettings();
        Save();
    }

    public void ClearStoredPreferences()
    {
        Current = new AppSettings();
        try { if (File.Exists(SettingsFilePath)) File.Delete(SettingsFilePath); } catch { /* best effort */ }
        StorageUnavailable = false;
        StorageMessage = null;
    }

    public void AddRecentLocation(string path)
    {
        if (!Current.RememberRecentLocations || string.IsNullOrWhiteSpace(path)) return;
        var list = Current.RecentLocations;
        list.Remove(path);
        list.Insert(0, path);
        while (list.Count > 12) list.RemoveAt(list.Count - 1);
        Save();
    }

    private void MarkUnavailable(string message)
    {
        StorageUnavailable = true;
        StorageMessage = "Settings cannot be saved (" + message + "). Running with in-memory settings for this session.";
    }
}