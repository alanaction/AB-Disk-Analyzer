namespace ABDiskAnalyzer.Services.Updates;

/// <summary>
/// Numeric version comparison for update manifests (spec §2: 1.10.0 must be newer
/// than 1.9.0 — segment-wise numeric comparison, never string comparison).
/// Versions are dot-separated non-negative integer segments ("1.2.0", "1.2", "1.2.0.1");
/// missing trailing segments compare as zero, so "1.2" == "1.2.0".
/// </summary>
public readonly struct UpdateVersion : IComparable<UpdateVersion>, IEquatable<UpdateVersion>
{
    private readonly int[] _segments;

    private UpdateVersion(int[] segments) => _segments = segments;

    /// <summary>Parses a version string. Throws <see cref="FormatException"/> when invalid.</summary>
    public static UpdateVersion Parse(string text)
    {
        if (!TryParse(text, out var version))
            throw new FormatException($"Invalid version string: '{text}'.");
        return version;
    }

    /// <summary>
    /// Parses a version string. A valid version is 1..8 dot-separated segments of
    /// ASCII digits with no leading zeros beyond a single "0" (e.g. "1.2.0", "10.0.1").
    /// Empty, whitespace, negative, non-numeric or malformed input returns false.
    /// </summary>
    public static bool TryParse(string? text, out UpdateVersion version)
    {
        version = default;
        if (string.IsNullOrWhiteSpace(text)) return false;
        var parts = text.Trim().Split('.');
        if (parts.Length is < 1 or > 8) return false;

        var segments = new int[parts.Length];
        for (int i = 0; i < parts.Length; i++)
        {
            var part = parts[i];
            if (part.Length == 0 || part.Length > 9) return false;
            if (part.Length > 1 && part[0] == '0') return false; // no leading zeros
            foreach (var c in part)
                if (c < '0' || c > '9') return false;
            if (!int.TryParse(part, out segments[i])) return false;
        }
        version = new UpdateVersion(segments);
        return true;
    }

    /// <summary>The canonical dotted representation (trailing zeros preserved as supplied, normalized to at least "0").</summary>
    public string Display => string.Join(".", _segments.Length == 0 ? new[] { "0" } : _segments.Select(s => s.ToString()));

    public int CompareTo(UpdateVersion other)
    {
        int count = Math.Max(_segments.Length, other._segments.Length);
        for (int i = 0; i < count; i++)
        {
            int a = i < _segments.Length ? _segments[i] : 0;
            int b = i < other._segments.Length ? other._segments[i] : 0;
            if (a != b) return a < b ? -1 : 1;
        }
        return 0;
    }

    public bool Equals(UpdateVersion other) => CompareTo(other) == 0;
    public override bool Equals(object? obj) => obj is UpdateVersion v && Equals(v);
    public override int GetHashCode()
    {
        var h = new HashCode();
        foreach (var s in _segments) h.Add(s);
        h.Add(_segments.Length);
        return h.ToHashCode();
    }
    public override string ToString() => Display;

    public static bool operator <(UpdateVersion a, UpdateVersion b) => a.CompareTo(b) < 0;
    public static bool operator >(UpdateVersion a, UpdateVersion b) => a.CompareTo(b) > 0;
    public static bool operator <=(UpdateVersion a, UpdateVersion b) => a.CompareTo(b) <= 0;
    public static bool operator >=(UpdateVersion a, UpdateVersion b) => a.CompareTo(b) >= 0;
    public static bool operator ==(UpdateVersion a, UpdateVersion b) => a.Equals(b);
    public static bool operator !=(UpdateVersion a, UpdateVersion b) => !a.Equals(b);
}