using System.IO;
using System.Net;
using System.Net.Http;
using System.Text;
using ABDiskAnalyzer.Utilities;

namespace ABDiskAnalyzer.Services.Updates;

/// <summary>
/// Orchestrates update checks (spec §2/§4): fetch the manifest and its detached signature
/// over HTTPS, verify the RSA-PSS signature over the EXACT raw bytes, validate every field,
/// compare versions numerically and apply the user's suppression rules. The check is a plain
/// anonymous GET — no computer name, username, path, hardware identifier or usage data is
/// sent with it (nothing beyond the request line is attached by this code).
/// </summary>
public sealed class UpdateService
{
    private readonly UpdateConfiguration _config;
    private readonly UpdateVerificationService _verification;
    private readonly UpdateSettings _settings;
    private readonly HttpMessageHandler? _handler; // test seam: injected transport (null = real network)
    private int _checkInProgress; // 0/1 concurrency guard (spec §4: never two checks at once)

    public UpdateService(UpdateConfiguration config, UpdateVerificationService verification, UpdateSettings settings, HttpMessageHandler? handler = null)
    {
        _config = config;
        _verification = verification;
        _settings = settings;
        _handler = handler;
    }

    /// <summary>True when an update check is currently running.</summary>
    public bool IsCheckInProgress => Volatile.Read(ref _checkInProgress) == 1;

    /// <summary>The installed application version (single source of truth: AppInfo.Version).</summary>
    public UpdateVersion InstalledVersion =>
        UpdateVersion.TryParse(AppInfo.Version, out var v) ? v : default;

    /// <summary>
    /// Performs a full update check. <paramref name="manual"/> distinguishes a user-initiated
    /// check (errors are reported meaningfully) from a background check (failures stay silent).
    /// </summary>
    public async Task<UpdateResult> CheckAsync(bool manual, CancellationToken cancellationToken)
    {
        if (Interlocked.CompareExchange(ref _checkInProgress, 1, 0) != 0)
            return manual
                ? UpdateResult.Failure("An update check is already in progress.")
                : UpdateResult.Cancelled("Update check already running.");

        try
        {
            // 1. Fetch the manifest body with a hard size limit.
            byte[] manifestBytes;
            try
            {
                manifestBytes = await FetchBytesAsync(_config.ManifestUrl, _config.MaxManifestBytes, cancellationToken)
                    .ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
            {
                throw;
            }
            catch (Exception ex)
            {
                return manual
                    ? UpdateResult.Failure("Could not reach the update server: " + RootMessage(ex), Describe(ex))
                    : UpdateResult.Failure("Update check failed (background).", Describe(ex));
            }

            // 2. Fetch the detached signature and decode it to raw RSA bytes.
            //    The server serves the .sig document as base64 TEXT (Sign-UpdateManifest.ps1),
            //    while VerifySignature requires the decoded signature bytes.
            byte[]? signatureBytes;
            try
            {
                var signatureFileBytes = await FetchBytesAsync(_config.SignatureUrl, 16 * 1024, cancellationToken)
                    .ConfigureAwait(false);
                signatureBytes = UpdateVerificationService.DecodeSignature(Encoding.UTF8.GetString(signatureFileBytes));
            }
            catch (Exception ex)
            {
                return manual
                    ? UpdateResult.Failure("Could not download the manifest signature: " + RootMessage(ex), Describe(ex))
                    : UpdateResult.Failure("Signature download failed (background).", Describe(ex));
            }

            // 3. Cryptographic verification BEFORE any field is trusted (spec §7).
            var status = _verification.VerifySignature(manifestBytes, signatureBytes);
            if (status != SignatureVerificationStatus.Valid)
            {
                string diag = $"Signature verification failed: {status}";
                return UpdateResult.Failure(
                    "The update manifest signature could not be verified, so the update was rejected.", diag);
            }

            // 4. Parse + field validation.
            UpdateManifest manifest;
            try
            {
                var json = Encoding.UTF8.GetString(manifestBytes);
                manifest = UpdateManifest.ParseJson(json);
            }
            catch (Exception ex)
            {
                return UpdateResult.Failure("The update manifest could not be parsed and was rejected.", Describe(ex));
            }

            var violations = manifest.Validate(_config);
            if (violations.Count > 0)
                return UpdateResult.Failure(
                    "The update manifest failed validation and was rejected: " + violations[0],
                    string.Join(Environment.NewLine, violations));

            // Carry the exact verified raw bytes through to installation: the update helper
            // re-verifies the detached signature over these bytes itself before replacing
            // the executable (trust anchored in the embedded public key, never in files).
            manifest.RawJsonBytes = manifestBytes;
            manifest.RawSignatureBytes = signatureBytes;

            // 5. Version comparison — never downgrade (spec §2: numeric comparison).
            var latest = UpdateVersion.Parse(manifest.Version!);
            var installed = InstalledVersion;
            if (latest.CompareTo(installed) <= 0)
            {
                _settings.LatestKnownVersion = latest.Display;
                _settings.RecordSuccessfulCheck();
                return UpdateResult.UpToDate($"Installed version {installed.Display} is up to date.");
            }

            // 6. Suppression rules (spec §6). Manual checks always show availability,
            //    even for a skipped version; "Remind Me Later" only suppresses the
            //    automatic notification.
            bool skipped = !string.IsNullOrEmpty(_settings.SkippedVersion) &&
                           UpdateVersion.TryParse(_settings.SkippedVersion, out var skippedV) &&
                           skippedV == latest;

            if (!manual && skipped)
                return UpdateResult.Skipped($"Version {latest.Display} was skipped by the user.");

            if (!manual && _settings.IsRemindLaterActive)
                return UpdateResult.Cancelled("Update notification suppressed (remind later).");

            _settings.LatestKnownVersion = latest.Display;
            _settings.RecordSuccessfulCheck();
            return UpdateResult.Available(manifest);
        }
        finally
        {
            Volatile.Write(ref _checkInProgress, 0);
        }
    }

    /// <summary>Fetches a URL, enforcing the HTTPS/trust rules and a hard response size limit.</summary>
    private async Task<byte[]> FetchBytesAsync(string url, long maxBytes, CancellationToken ct)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || !_config.IsTrustedHttps(uri))
            throw new InvalidOperationException($"Refusing to fetch untrusted URL: {url}");

        // An injected handler (tests) is owned by the caller and must not be disposed here;
        // a handler created for real network use is disposed with the request. The static
        // UpdateHttpTransport.Override is the test-only E2E seam (null in production).
        var effectiveHandler = _handler ?? UpdateHttpTransport.Override;
        using var ownedHandler = effectiveHandler is null
            ? new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false, UseDefaultCredentials = false }
            : null;
        using var http = new HttpClient(effectiveHandler ?? ownedHandler!);
        http.Timeout = _config.MetadataTimeout;
        http.DefaultRequestHeaders.UserAgent.ParseAdd("AB-Disk-Ana updater");

        using var response = await http.GetAsync(uri, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
        if (response.StatusCode == HttpStatusCode.NotFound)
            throw new HttpRequestException("The update feed was not found on the server (404).");
        response.EnsureSuccessStatusCode();

        using var stream = await response.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
        using var ms = new MemoryStream();
        var buffer = new byte[81920];
        long total = 0;
        int read;
        while ((read = await stream.ReadAsync(buffer.AsMemory(0, buffer.Length), ct).ConfigureAwait(false)) > 0)
        {
            total += read;
            if (total > maxBytes)
                throw new InvalidOperationException($"Response from {_config.ManifestUrl} exceeded the size limit and was rejected.");
            ms.Write(buffer, 0, read);
        }
        return ms.ToArray();
    }

    private static string RootMessage(Exception ex)
    {
        for (var e = ex; e is not null; e = e.InnerException)
            if (e is HttpRequestException or System.Security.Cryptography.CryptographicException)
                return e.Message;
        return ex.Message;
    }

    private static string Describe(Exception ex) => ex.ToString();
}