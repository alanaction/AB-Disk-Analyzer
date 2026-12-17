using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace ABDiskAnalyzer.Services.Updates;

/// <summary>Lifecycle states recorded in the portable update state file.</summary>
public static class UpdateStateNames
{
    public const string Pending = "pending";         // staged + verified; helper is working
    public const string Installed = "installed";     // replacement done; health confirmation outstanding
    public const string Confirmed = "confirmed";     // new version started healthy; backup may be removed
    public const string RolledBack = "rolled-back";  // backup restored after a failed update
}

/// <summary>
/// The portable update state file (JSON, beside the executable). It coordinates three
/// process generations: the updater UI, the temporary helper (the same executable
/// relaunched with --ab-update-helper) and the restarted application. Only paths inside
/// the application's own folder are recorded; no identity or telemetry data is stored.
/// </summary>
public sealed class UpdateStateFile
{
    private static readonly JsonSerializerOptions Json = new() { WriteIndented = true };

    [JsonPropertyName("application")] public string Application { get; set; } = "";
    [JsonPropertyName("oldVersion")] public string OldVersion { get; set; } = "";
    [JsonPropertyName("newVersion")] public string NewVersion { get; set; } = "";
    [JsonPropertyName("expectedSha256")] public string ExpectedSha256 { get; set; } = "";
    [JsonPropertyName("expectedFileSize")] public long ExpectedFileSize { get; set; }
    [JsonPropertyName("exePath")] public string ExePath { get; set; } = "";
    [JsonPropertyName("stagedFilePath")] public string StagedFilePath { get; set; } = "";
    [JsonPropertyName("backupPath")] public string BackupPath { get; set; } = "";
    [JsonPropertyName("state")] public string State { get; set; } = UpdateStateNames.Pending;
    [JsonPropertyName("createdUtc")] public DateTime CreatedUtc { get; set; } = DateTime.UtcNow;
    [JsonPropertyName("pendingSinceUtc")] public DateTime PendingSinceUtc { get; set; }
    [JsonPropertyName("confirmedUtc")] public DateTime? ConfirmedUtc { get; set; }
    [JsonPropertyName("rollbackCount")] public int RollbackCount { get; set; }
    [JsonPropertyName("lastError")] public string? LastError { get; set; }

    public static UpdateStateFile? Load(string path)
    {
        try
        {
            if (!File.Exists(path)) return null;
            return JsonSerializer.Deserialize<UpdateStateFile>(File.ReadAllText(path), Json);
        }
        catch
        {
            return null; // corrupt state file — treated as "no pending update" (fail safe)
        }
    }

    public void Save(string path)
    {
        var dir = Path.GetDirectoryName(path);
        if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir!);
        File.WriteAllText(path, JsonSerializer.Serialize(this, Json));
    }

    public static void DeleteFile(string path)
    {
        try { if (File.Exists(path)) File.Delete(path); } catch { /* best effort */ }
    }
}