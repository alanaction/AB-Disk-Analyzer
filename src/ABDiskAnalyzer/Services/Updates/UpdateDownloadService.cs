using System.IO;
using System.Net.Http;

namespace ABDiskAnalyzer.Services.Updates;

/// <summary>Progress snapshot for an in-flight download (UI-independent: plain data only).</summary>
public sealed class UpdateDownloadProgress
{
    public long BytesDownloaded { get; init; }
    public long TotalBytes { get; init; }          // -1 when unknown
    public double BytesPerSecond { get; init; }    // smoothed
    public TimeSpan Eta { get; init; }
    public string Stage { get; init; } = "";       // e.g. "Downloading", "Verifying"
}

/// <summary>
/// Downloads the update package to a unique staging directory with live progress,
/// cancellation, hard size limits and strict URL validation (spec §7/§9):
///  - HTTPS only, normal TLS validation (no overrides);
///  - every redirect hop re-validated against the trusted hosts;
///  - downloads restricted to the product folder path prefix;
///  - the response body size is capped while streaming (never trusts headers alone);
///  - the file is never returned without passing SHA-256 + size verification.
/// Nothing is ever executed or moved by this service — it only produces a verified file.
/// </summary>
public sealed class UpdateDownloadService
{
    private readonly UpdateConfiguration _config;
    private readonly HttpMessageHandler? _handler; // test seam: injected transport (null = real network)

    public UpdateDownloadService(UpdateConfiguration config, HttpMessageHandler? handler = null)
    {
        _config = config;
        _handler = handler;
    }

    /// <summary>
    /// Downloads <paramref name="manifest"/>.DownloadUrl into a fresh staging directory
    /// and verifies size + SHA-256 against the authenticated manifest. Throws
    /// <see cref="UpdateDownloadException"/> (or OperationCanceledException) on failure.
    /// </summary>
    public async Task<string> DownloadAsync(
        UpdateManifest manifest,
        IProgress<UpdateDownloadProgress>? progress,
        CancellationToken cancellationToken)
    {
        if (!Uri.TryCreate(manifest.DownloadUrl, UriKind.Absolute, out var downloadUri))
            throw new UpdateDownloadException("Manifest download URL is not a valid absolute URL.");
        if (!_config.IsTrustedDownloadUrl(downloadUri))
            throw new UpdateDownloadException($"Download URL is not trusted: {manifest.DownloadUrl}");

        long expectedSize = manifest.FileSize;
        long maxBytes = Math.Min(expectedSize > 0 ? expectedSize : long.MaxValue, _config.MaxDownloadBytes);

        // Free-space check on the staging drive before transferring anything.
        string stagingDir = CreateStagingDirectory();
        try
        {
            CheckFreeSpace(stagingDir, maxBytes);

            // An injected handler (tests) is owned by the caller and must not be disposed here;
            // a handler created for real network use is disposed with the request. The static
            // UpdateHttpTransport.Override is the test-only E2E seam (null in production).
            var effectiveHandler = _handler ?? UpdateHttpTransport.Override;
            using var ownedHandler = effectiveHandler is null
                ? new HttpClientHandler
                {
                    AllowAutoRedirect = false, // every hop is validated manually
                    UseCookies = false,
                    UseDefaultCredentials = false,
                }
                : null;
            using var http = new HttpClient(effectiveHandler ?? ownedHandler!);
            http.Timeout = Timeout.InfiniteTimeSpan; // progress-driven; cancellation is explicit
            http.DefaultRequestHeaders.UserAgent.ParseAdd("AB-Disk-Ana updater");

            var response = await GetValidatedResponseAsync(http, downloadUri, cancellationToken).ConfigureAwait(false);
            using (response)
            {
                response.EnsureSuccessStatusCode();

                long? contentLength = response.Content.Headers.ContentLength;
                if (contentLength.HasValue && contentLength.Value > maxBytes)
                    throw new UpdateDownloadException($"Server announced {contentLength} bytes; limit is {maxBytes}.");

                string targetPath = Path.Combine(stagingDir, _config.ApplicationExeName);
                using (var fs = new FileStream(targetPath, FileMode.CreateNew, FileAccess.Write, FileShare.None, 131072, FileOptions.Asynchronous | FileOptions.SequentialScan))
                {
                    await CopyWithLimitAsync(response, fs, maxBytes, expectedSize, progress, cancellationToken).ConfigureAwait(false);
                }

                var actual = new FileInfo(targetPath);
                long actualLength = actual.Length; // capture before deleting — FileInfo.Length throws once the file is gone
                if (expectedSize > 0 && actualLength != expectedSize)
                {
                    actual.Delete();
                    throw new UpdateDownloadException($"Downloaded file size {actualLength} does not match the signed manifest ({expectedSize}).");
                }
                if (actualLength == 0)
                {
                    actual.Delete();
                    throw new UpdateDownloadException("Downloaded file is empty.");
                }

                var actualSha = UpdateVerificationService.ComputeSha256Hex(targetPath);
                if (!string.Equals(actualSha, manifest.Sha256, StringComparison.OrdinalIgnoreCase))
                {
                    actual.Delete();
                    throw new UpdateDownloadException($"SHA-256 mismatch: file is {actualSha}, signed manifest requires {manifest.Sha256}.");
                }

                progress?.Report(new UpdateDownloadProgress
                {
                    BytesDownloaded = actual.Length,
                    TotalBytes = actual.Length,
                    Stage = "Verified",
                });
                return targetPath;
            }
        }
        catch
        {
            TryDeleteDirectory(stagingDir);
            throw;
        }
    }

    /// <summary>Creates a unique staging directory under the system temp folder.</summary>
    public string CreateStagingDirectory()
    {
        string dir = Path.Combine(Path.GetTempPath(), "ABDiskAnalyzer-update-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(dir);
        return dir;
    }

    public static void TryDeleteDirectory(string? dir)
    {
        try
        {
            if (!string.IsNullOrEmpty(dir) && Directory.Exists(dir))
                Directory.Delete(dir, true);
        }
        catch { /* best effort; leftover staging dirs are harmless and never executed */ }
    }

    private async Task<HttpResponseMessage> GetValidatedResponseAsync(HttpClient http, Uri startUri, CancellationToken ct)
    {
        var uri = startUri;
        for (int hop = 0; ; hop++)
        {
            if (!_config.IsTrustedHttps(uri))
                throw new UpdateDownloadException($"Refusing to fetch untrusted URL: {uri}");

            using var request = new HttpRequestMessage(HttpMethod.Get, uri);
            HttpResponseMessage response;
            try
            {
                response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
            }
            catch (HttpRequestException ex)
            {
                throw new UpdateDownloadException("Network error while checking for updates: " + ex.Message, ex);
            }
            catch (TaskCanceledException ex) when (!ct.IsCancellationRequested)
            {
                throw new UpdateDownloadException("The update request timed out.", ex);
            }

            if ((int)response.StatusCode is >= 300 and <= 399 && response.Headers.Location is { } location)
            {
                response.Dispose();
                if (hop >= _config.MaxRedirects)
                    throw new UpdateDownloadException("Too many redirects while downloading.");
                if (!Uri.TryCreate(uri, location, out var next))
                    throw new UpdateDownloadException("Redirect target is not a valid URL.");
                // Every hop must remain on a trusted host; a redirect to an untrusted host is fatal.
                if (!_config.IsTrustedHttps(next))
                    throw new UpdateDownloadException($"Redirect to untrusted host refused: {next}");
                uri = next;
                continue;
            }
            return response;
        }
    }

    private async Task CopyWithLimitAsync(
        HttpResponseMessage response, FileStream fs, long maxBytes, long expectedSize,
        IProgress<UpdateDownloadProgress>? progress, CancellationToken ct)
    {
        await using var input = await response.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
        var buffer = new byte[131072];
        long total = 0;
        var started = DateTime.UtcNow;
        var lastReport = started;
        double smoothedBps = 0;

        while (true)
        {
            ct.ThrowIfCancellationRequested();
            int read = await input.ReadAsync(buffer.AsMemory(0, buffer.Length), ct).ConfigureAwait(false);
            if (read == 0) break;

            total += read;
            if (total > maxBytes)
                throw new UpdateDownloadException($"Download exceeded the configured size limit ({maxBytes} bytes) and was aborted.");

            await fs.WriteAsync(buffer.AsMemory(0, read), ct).ConfigureAwait(false);

            var now = DateTime.UtcNow;
            var elapsed = (now - started).TotalSeconds;
            if (elapsed >= 0.25 && (now - lastReport).TotalMilliseconds >= 250) // ~4 Hz reporting
            {
                smoothedBps = elapsed > 0 ? total / elapsed : 0;
                var remaining = expectedSize > 0 ? Math.Max(0, expectedSize - total) : -1;
                var eta = smoothedBps > 0 && remaining >= 0 ? TimeSpan.FromSeconds(remaining / smoothedBps) : TimeSpan.Zero;
                progress?.Report(new UpdateDownloadProgress
                {
                    BytesDownloaded = total,
                    TotalBytes = expectedSize > 0 ? expectedSize : -1,
                    BytesPerSecond = smoothedBps,
                    Eta = eta,
                    Stage = "Downloading",
                });
                lastReport = now;
            }
        }
        await fs.FlushAsync(ct).ConfigureAwait(false);
    }

    private void CheckFreeSpace(string stagingDir, long requiredBytes)
    {
        try
        {
            var root = Path.GetPathRoot(Path.GetFullPath(stagingDir));
            if (string.IsNullOrEmpty(root)) return;
            var drive = new DriveInfo(root!);
            // Require the signed size plus a safety margin (backup copy + temp state).
            long needed = requiredBytes * 2 + 64L * 1024 * 1024;
            if (drive.AvailableFreeSpace < needed)
                throw new UpdateDownloadException(
                    $"Insufficient free disk space: need about {needed / (1024 * 1024)} MB, have {drive.AvailableFreeSpace / (1024 * 1024)} MB.");
        }
        catch (UpdateDownloadException) { throw; }
        catch { /* unable to query drive — proceed; the copy itself will fail if truly full */ }
    }
}

/// <summary>Download/verification failure (message is user-facing plain text).</summary>
public class UpdateDownloadException : Exception
{
    public UpdateDownloadException(string message) : base(message) { }
    public UpdateDownloadException(string message, Exception inner) : base(message, inner) { }
}