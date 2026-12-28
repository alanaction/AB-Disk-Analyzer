using System.Net.Http;

namespace ABDiskAnalyzer.Services.Updates;

/// <summary>
/// Optional process-wide HTTP transport override for the update engine.
///
/// PRODUCTION BEHAVIOUR: the override is null, so every update request uses the
/// service's own default HttpClientHandler exactly as before — this class never
/// changes production behaviour, adds no network access and never relaxes any
/// trust boundary. Signature verification, HTTPS/trust checks, size caps and
/// manifest validation all run unchanged on top of whatever handler is used.
///
/// The ONLY code that sets a non-null value is the test-only E2E path: the
/// <c>--ab-update-e2e-ui</c> argument handled by <see cref="UpdateE2EChannel"/>
/// (gated on the embedded trust key having keyOrigin="test"), which is refused
/// with exit code 1 in production builds. The override routes update metadata
/// and download requests through a local feed handler so the real WPF update
/// notification window and its real commands can be exercised end-to-end
/// against a disposable signed feed without touching the network or production.
/// </summary>
public static class UpdateHttpTransport
{
    /// <summary>
    /// When non-null, update metadata fetches (UpdateService) and update
    /// downloads (UpdateDownloadService) use this handler instead of creating
    /// their own. Null in production. The owner of the handler remains the
    /// setter; services never dispose it.
    /// </summary>
    public static HttpMessageHandler? Override { get; set; }
}
