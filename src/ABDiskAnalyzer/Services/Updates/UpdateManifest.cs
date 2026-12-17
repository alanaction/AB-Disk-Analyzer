using System.Text.Json;
using System.Text.Json.Serialization;

namespace ABDiskAnalyzer.Services.Updates;

/// <summary>
/// The update manifest (latest.json). Property names mirror the server contract exactly
/// (spec §2). The manifest is only trusted after its detached RSA-PSS signature has been
/// verified over the exact raw UTF-8 bytes (spec §7); UpdateManifest.Validate enforces
/// the remaining field-level rules. Changelog entries are treated as plain text everywhere.
/// </summary>
public sealed class UpdateManifest
{
    [JsonPropertyName("application")]
    public string Application { get; set; } = "";

    [JsonPropertyName("version")]
    public string Version { get; set; } = "";

    [JsonPropertyName("releaseDate")]
    public string ReleaseDate { get; set; } = "";

    [JsonPropertyName("downloadUrl")]
    public string DownloadUrl { get; set; } = "";

    [JsonPropertyName("releaseNotesUrl")]
    public string ReleaseNotesUrl { get; set; } = "";

    [JsonPropertyName("sha256")]
    public string Sha256 { get; set; } = "";

    [JsonPropertyName("fileSize")]
    public long FileSize { get; set; }

    [JsonPropertyName("mandatory")]
    public bool Mandatory { get; set; }

    [JsonPropertyName("changelog")]
    public List<string> Changelog { get; set; } = new();

    /// <summary>
    /// Raw UTF-8 bytes of the manifest exactly as received over HTTPS and covered by the
    /// detached signature. Carried (never serialized) from the verified check through to
    /// installation so the update helper can re-verify the signature itself immediately
    /// before replacing the executable. Null when provenance is unavailable — installation
    /// must then be refused.
    /// </summary>
    [JsonIgnore]
    public byte[]? RawJsonBytes { get; set; }

    /// <summary>Raw detached signature bytes (base64-decoded) covering <see cref="RawJsonBytes"/>.</summary>
    [JsonIgnore]
    public byte[]? RawSignatureBytes { get; set; }

    /// <summary>Parses manifest JSON. Throws on malformed JSON (caller reports the failure).</summary>
    public static UpdateManifest ParseJson(string json)
        => JsonSerializer.Deserialize<UpdateManifest>(json)
           ?? throw new JsonException("Manifest decoded to null.");

    /// <summary>
    /// Field-level validation against the configuration and the installed application
    /// identity. Returns the list of violations (empty = valid). Never trusts any field:
    /// every value is checked before the manifest contents are presented or acted on.
    /// </summary>
    public IReadOnlyList<string> Validate(UpdateConfiguration config)
    {
        var errors = new List<string>();

        if (!string.Equals(Application?.Trim(), config.ApplicationName, StringComparison.Ordinal))
            errors.Add($"Manifest application identity mismatch: expected '{config.ApplicationName}', got '{Application}'.");

        if (!UpdateVersion.TryParse(Version, out _))
            errors.Add($"Manifest version is not a valid dot-separated numeric version: '{Version}'.");

        if (string.IsNullOrWhiteSpace(Sha256) || !IsHexDigits(Sha256, 64))
            errors.Add("Manifest sha256 field is not a 64-character hexadecimal digest.");

        if (FileSize <= 0)
            errors.Add($"Manifest fileSize must be positive (got {FileSize}).");
        else if (FileSize > config.MaxDownloadBytes)
            errors.Add($"Manifest fileSize {FileSize} exceeds the configured maximum download size {config.MaxDownloadBytes}.");

        if (!TryParseHttpsUri(DownloadUrl, out var downloadUri) || !config.IsTrustedDownloadUrl(downloadUri))
            errors.Add($"Manifest downloadUrl is not a trusted HTTPS URL inside '{config.RequiredDownloadPathPrefix}': '{DownloadUrl}'.");

        if (RequireTrustedNotes(config))
        {
            if (!TryParseHttpsUri(ReleaseNotesUrl, out var notesUri) || !config.IsTrustedHttps(notesUri))
                errors.Add($"Manifest releaseNotesUrl is not a trusted HTTPS URL: '{ReleaseNotesUrl}'.");
        }
        else if (!string.IsNullOrWhiteSpace(ReleaseNotesUrl) && !TryParseHttpsUri(ReleaseNotesUrl, out _))
        {
            errors.Add($"Manifest releaseNotesUrl is not a valid HTTPS URL: '{ReleaseNotesUrl}'.");
        }

        if (Changelog.Count > 200)
            errors.Add("Manifest changelog contains more than 200 entries.");

        return errors;
    }

    private static bool RequireTrustedNotes(UpdateConfiguration config) => config.RequireTrustedReleaseNotes;

    private static bool TryParseHttpsUri(string? text, out Uri uri)
    {
        uri = null!;
        if (string.IsNullOrWhiteSpace(text)) return false;
        if (!Uri.TryCreate(text.Trim(), UriKind.Absolute, out var parsed)) return false;
        if (!parsed.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)) return false;
        uri = parsed;
        return true;
    }

    private static bool IsHexDigits(string text, int expectedLength)
    {
        if (text.Length != expectedLength) return false;
        foreach (var c in text)
        {
            bool hex = (c >= '0' && c <= '9') || (c >= 'A' && c <= 'F') || (c >= 'a' && c <= 'f');
            if (!hex) return false;
        }
        return true;
    }
}