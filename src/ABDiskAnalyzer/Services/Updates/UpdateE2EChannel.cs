using System.IO;
using System.Net;
using System.Net.Http;

namespace ABDiskAnalyzer.Services.Updates;

/// <summary>
/// End-to-end update TEST channel (requirement: isolated E2E self-update testing with
/// disposable keys). It is ENABLED ONLY when the build embeds a disposable TEST trust key
/// (keyOrigin="test" AND non-empty key material). Production builds embed the production
/// key (keyOrigin="prod"), so the gate is closed there and the argument falls
/// through to normal CLI handling — an unknown argument — and the process exits 1.
///
/// The channel replaces only the HTTP TRANSPORT: a local feed handler serves the exact
/// trusted URLs (manifest, signature, download) from a directory of test files. Every
/// cryptographic step — signature verification over the raw bytes, manifest validation,
/// version comparison, staging, SHA-256 verification, the helper handshake, replacement,
/// health confirmation and rollback — is the REAL production code path. No live server,
/// no production credentials, no modification of any production release.
/// </summary>
public static class UpdateE2EChannel
{
    public const string Argument = "--ab-update-e2e";

    /// <summary>True when the process was started with the E2E channel argument.</summary>
    public static bool IsRequested(string[] args) =>
        args.Length == 2 && args[0] == Argument && !string.IsNullOrWhiteSpace(args[1]);

    /// <summary>
    /// The channel is enabled only for builds embedding a NON-EMPTY, STRUCTURALLY VALID
    /// disposable TEST key (keyOrigin="test" AND a genuine RSA SubjectPublicKeyInfo of at
    /// least UpdateVerificationService.MinimumRequiredTrustKeySizeBits). Every gate
    /// condition is checked independently and all must hold:
    ///   - an explicitly recognized TEST origin (prod/unknown/injected origins never open it);
    ///   - non-empty key material;
    ///   - a valid RSA SPKI structure that imports successfully;
    ///   - the required RSA key strength (>= 3072 bits).
    /// Production builds embed the production key (keyOrigin="prod"), so the gate stays
    /// closed there; a malformed or undersized test-origin key ALSO leaves it closed —
    /// non-empty test-origin material alone is never sufficient.
    /// </summary>
    public static bool IsEnabled(UpdateVerificationService verification) =>
        verification.EmbeddedTrustKeyIsTestKey
        && verification.HasEmbeddedTrustKey
        && verification.EmbeddedTrustKeyStructureIsValid;

    /// <summary>
    /// Runs one full check → install cycle against the local feed directory. Returns the
    /// process exit code the host should use (0 = update installed; 1 = refused/failed).
    /// </summary>
    public static async Task<int> RunAsync(string[] args, UpdateConfiguration config, UpdateVerificationService verification, UpdateSettings store)
    {
        string feedDir;
        try
        {
            feedDir = Path.GetFullPath(args[1]);
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine("E2E channel: invalid feed directory — " + ex.Message);
            return 1;
        }

        if (!Directory.Exists(feedDir))
        {
            Console.Error.WriteLine("E2E channel: feed directory not found: " + feedDir);
            return 1;
        }

        using var handler = new LocalFeedHandler(feedDir, config);

        // Real check pipeline (signature verification happens inside UpdateService).
        var updater = new UpdateService(config, verification, store, handler);
        var check = await updater.CheckAsync(manual: true, CancellationToken.None).ConfigureAwait(false);
        Console.WriteLine("E2E channel: check outcome = " + check.Outcome + " — " + check.Message);
        if (check.Outcome != UpdateOutcome.UpdateAvailable || check.Manifest is null)
        {
            Console.Error.WriteLine("E2E channel: update check did not report an available update; diagnostics: " + check.Diagnostics);
            return 1;
        }

        // Real installation pipeline (staging, verification, helper handshake, replacement).
        var installation = new UpdateInstallationService(config, verification, handler);
        var install = await installation.PrepareAndInstallAsync(check.Manifest, null, CancellationToken.None).ConfigureAwait(false);
        Console.WriteLine("E2E channel: install outcome = " + install.Outcome + " — " + install.Message);
        return install.Outcome == UpdateOutcome.Installed ? 0 : 1;
    }

    /// <summary>
    /// Local transport that serves the configured trusted URLs from feed files:
    ///   manifest URL leaf  → &lt;feedDir&gt;\latest.json
    ///   signature URL leaf → &lt;feedDir&gt;\latest.json.sig
    ///   /downloads/...     → &lt;feedDir&gt;\downloads\&lt;file name&gt;
    /// Anything else is refused (404), exactly as an update server would refuse it.
    /// </summary>
    private sealed class LocalFeedHandler : HttpMessageHandler
    {
        private readonly string _feedDir;
        private readonly UpdateConfiguration _config;

        public LocalFeedHandler(string feedDir, UpdateConfiguration config)
        {
            _feedDir = feedDir;
            _config = config;
        }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var uri = request.RequestUri;
            string? filePath = null;

            if (uri is not null && _config.IsTrustedHttps(uri))
            {
                string absolutePath = uri.AbsolutePath;
                if (string.Equals(absolutePath, new Uri(_config.ManifestUrl).AbsolutePath, StringComparison.OrdinalIgnoreCase))
                    filePath = Path.Combine(_feedDir, Path.GetFileName(new Uri(_config.ManifestUrl).AbsolutePath));
                else if (string.Equals(absolutePath, new Uri(_config.SignatureUrl).AbsolutePath, StringComparison.OrdinalIgnoreCase))
                    filePath = Path.Combine(_feedDir, Path.GetFileName(new Uri(_config.SignatureUrl).AbsolutePath));
                else if (absolutePath.StartsWith(_config.RequiredDownloadPathPrefix, StringComparison.OrdinalIgnoreCase))
                    filePath = Path.Combine(_feedDir, "downloads", Path.GetFileName(absolutePath));
            }

            HttpResponseMessage response;
            if (filePath is null || !File.Exists(filePath))
            {
                response = new HttpResponseMessage(HttpStatusCode.NotFound)
                {
                    ReasonPhrase = "Not Found (local E2E feed)",
                };
            }
            else
            {
                var bytes = File.ReadAllBytes(filePath);
                response = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(bytes),
                };
                response.Content.Headers.ContentType = null;
            }
            return Task.FromResult(response);
        }
    }
}