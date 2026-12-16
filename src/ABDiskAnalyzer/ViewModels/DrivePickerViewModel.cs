using System.Collections.ObjectModel;
using ABDiskAnalyzer.Infrastructure;

namespace ABDiskAnalyzer.ViewModels;

public sealed class DriveRow
{
    public string Path { get; init; } = "";
    public string Label { get; init; } = "";
    public string Detail { get; init; } = "";
    public long TotalSize { get; init; }
    public long FreeSpace { get; init; }
    public bool IsReady { get; init; }
    public bool IsNetwork { get; init; }

    public double UsedPercent => TotalSize > 0 ? (double)(TotalSize - FreeSpace) / TotalSize * 100.0 : 0;
    public string TotalText => Utilities.SizeFormatter.FormatWithUnit(TotalSize,
        AppServices.Settings.Current.SizeUnit, AppServices.Settings.Current.DecimalPrecision);
    public string FreeText => Utilities.SizeFormatter.FormatWithUnit(FreeSpace,
        AppServices.Settings.Current.SizeUnit, AppServices.Settings.Current.DecimalPrecision);
}

/// <summary>Lists ready fixed/removable/network drives for the "Select Drive" dialog.</summary>
public sealed class DrivePickerViewModel : ObservableObject
{
    private DriveRow? _selected;

    public ObservableCollection<DriveRow> Drives { get; } = new();
    public string ConfirmedPath { get; private set; } = "";

    public DriveRow? Selected
    {
        get => _selected;
        set
        {
            if (Set(ref _selected, value)) OnPropertyChanged(nameof(CanConfirm));
        }
    }

    public bool CanConfirm => _selected is not null && _selected.IsReady;

    public DrivePickerViewModel()
    {
        try
        {
            foreach (var drive in System.IO.DriveInfo.GetDrives())
            {
                bool ready;
                long total = 0, free = 0;
                string? label = null, format = null;
                try
                {
                    ready = drive.IsReady;
                    if (ready)
                    {
                        total = drive.TotalSize;
                        free = drive.AvailableFreeSpace;
                        label = string.IsNullOrEmpty(drive.VolumeLabel) ? null : drive.VolumeLabel;
                        format = drive.DriveFormat;
                    }
                }
                catch { ready = false; }

                if (!ready && drive.DriveType == System.IO.DriveType.NoRootDirectory) continue;

                var kind = drive.DriveType switch
                {
                    System.IO.DriveType.Fixed => "Local disk",
                    System.IO.DriveType.Removable => "Removable",
                    System.IO.DriveType.Network => "Network",
                    System.IO.DriveType.CDRom => "Optical",
                    _ => drive.DriveType.ToString()
                };

                var detail = ready
                    ? $"{kind} — {format ?? "?"} — {Utilities.SizeFormatter.FormatWithUnit(total, AppServices.Settings.Current.SizeUnit, AppServices.Settings.Current.DecimalPrecision)} total, {free:N0} free"
                    : $"{kind} — not ready";

                Drives.Add(new DriveRow
                {
                    Path = drive.Name,
                    Label = string.IsNullOrEmpty(label) ? drive.Name.TrimEnd('\\') : label,
                    Detail = detail,
                    TotalSize = total,
                    FreeSpace = free,
                    IsReady = ready,
                    IsNetwork = drive.DriveType == System.IO.DriveType.Network
                });
            }
        }
        catch (Exception ex)
        {
            AppLogger.Warn("Drive enumeration failed: " + ex.Message);
        }

        if (Drives.Count > 0) Selected = Drives[0];
    }

    public void Confirm(string? path)
    {
        if (string.IsNullOrWhiteSpace(path)) return;
        ConfirmedPath = path.TrimEnd('\\') + "\\";
    }
}