using System;

namespace ABDiskAnalyzer.Controls;

/// <summary>
/// Immutable per-row wrapper around the ancestor continuation flags used by
/// <see cref="TreeConnectorElement"/> to draw connector termination / T-junctions.
/// <para>
/// The flags themselves are computed once when the flattened Directory Explorer
/// row list is rebuilt (never during rendering): flag k is true when the sibling
/// group at hierarchy level k+1 still has more members after this row's subtree,
/// so the vertical guide at that level must run through the full row height.
/// </para>
/// <para>
/// This wrapper exists because the WPF XAML markup compiler fails (MC4102) on a
/// dependency property whose type is an array (<c>bool[]</c>) when the value is
/// set through a markup extension inside a template section. Exposing the flags
/// as a small immutable class keeps the binding simple and the DP type opaque to
/// the compiler, while preserving the no-artificial-depth-cap design (the flag
/// count equals the row's hierarchy level; there is no fixed bitmask width).
/// </para>
/// </summary>
public sealed class AncestorFlags
{
    /// <summary>Shared empty instance for root rows and rows with no continuation.</summary>
    public static readonly AncestorFlags None = new AncestorFlags(Array.Empty<bool>());

    private readonly bool[] _values;

    public AncestorFlags(bool[] values)
    {
        _values = values ?? Array.Empty<bool>();
    }

    /// <summary>Number of hierarchy levels covered (equals the row's Level).</summary>
    public int LevelCount => _values.Length;

    /// <summary>True when the sibling group at the given level index still continues
    /// below this row. Out-of-range indices are false (never throws).</summary>
    public bool IsSet(int levelIndex) =>
        levelIndex >= 0 && levelIndex < _values.Length && _values[levelIndex];
}