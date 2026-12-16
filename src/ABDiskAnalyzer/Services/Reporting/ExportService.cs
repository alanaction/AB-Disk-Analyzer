using System.Globalization;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Text.Encodings.Web;
using ABDiskAnalyzer.Utilities;

namespace ABDiskAnalyzer.Services.Reporting;

public sealed class ExportTable
{
    public string Title { get; init; } = "";
    public IReadOnlyList<string> Columns { get; init; } = Array.Empty<string>();
    public List<string[]> Rows { get; } = new();
}

public sealed class ExportData
{
    public string AppVersion { get; init; } = AppInfo.Version;
    public string ScanLocation { get; init; } = "";
    public DateTime ScanDateUtc { get; init; }
    public TimeSpan ScanDuration { get; init; }
    public bool ScanCancelled { get; init; }
    public List<KeyValuePair<string, string>> Summary { get; } = new();
    public List<ExportTable> Tables { get; } = new();
    public List<string> Notes { get; } = new();
}

public enum ExportFormat { Csv, Html, Json }

/// <summary>
/// Writes scan data to CSV, HTML or JSON. All writers escape unsafe content:
/// CSV cells beginning with =, +, -, @ or whitespace-controlling characters are
/// prefixed with a single quote (spreadsheet formula injection guard); HTML content
/// is entity-encoded. HTML reports are fully self-contained (inline CSS, no external
/// resources) and printable.
/// </summary>
public static class ExportService
{
    public static void Export(string path, ExportFormat format, ExportData data)
    {
        switch (format)
        {
            case ExportFormat.Csv: WriteCsv(path, data); break;
            case ExportFormat.Html: WriteHtml(path, data); break;
            case ExportFormat.Json: WriteJson(path, data); break;
        }
    }

    public static ExportFormat DetectFormat(string path)
    {
        var ext = System.IO.Path.GetExtension(path).ToLowerInvariant();
        return ext switch { ".csv" => ExportFormat.Csv, ".json" => ExportFormat.Json, _ => ExportFormat.Html };
    }

    // ---------------- CSV ----------------

    private static void WriteCsv(string path, ExportData data)
    {
        var sb = new StringBuilder();
        sb.AppendLine("# AB Disk Analyzer export");
        sb.AppendLine($"# Scan location,{EscapeCsv(data.ScanLocation)}");
        sb.AppendLine($"# Scan date (UTC),{data.ScanDateUtc.ToString("O")}");
        sb.AppendLine($"# Duration,{data.ScanDuration.ToString()}");
        foreach (var (k, v) in data.Summary)
            sb.AppendLine($"# {EscapeCsv(k)},{EscapeCsv(v)}");

        foreach (var table in data.Tables)
        {
            sb.AppendLine();
            sb.AppendLine($"# {EscapeCsv(table.Title)}");
            sb.AppendLine(string.Join(",", table.Columns.Select(EscapeCsv)));
            foreach (var row in table.Rows)
                sb.AppendLine(string.Join(",", row.Select(EscapeCsv)));
        }

        File.WriteAllText(path, sb.ToString(), new UTF8Encoding(true));
    }

    private static string EscapeCsv(string value)
    {
        if (value is null) return "";
        // Formula injection guard: neutralise cells that spreadsheets would evaluate.
        if (value.Length > 0)
        {
            char c0 = value[0];
            if (c0 is '=' or '+' or '-' or '@' or '\t' or '\r')
                value = "'" + value;
        }
        if (value.Contains(',') || value.Contains('"') || value.Contains('\n') || value.Contains('\r'))
        {
            return "\"" + value.Replace("\"", "\"\"") + "\"";
        }
        return value;
    }

    // ---------------- JSON ----------------

    private static void WriteJson(string path, ExportData data)
    {
        var options = new JsonSerializerOptions
        {
            WriteIndented = true,
            Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
        };
        var obj = new
        {
            application = "AB Disk Analyzer",
            version = data.AppVersion,
            scan = new
            {
                location = data.ScanLocation,
                dateUtc = data.ScanDateUtc,
                duration = data.ScanDuration.ToString(),
                cancelled = data.ScanCancelled
            },
            summary = data.Summary.ToDictionary(k => k.Key, v => v.Value),
            notes = data.Notes,
            tables = data.Tables.Select(t => new
            {
                title = t.Title,
                columns = t.Columns,
                rows = t.Rows
            })
        };
        File.WriteAllText(path, JsonSerializer.Serialize(obj, options), new UTF8Encoding(false));
    }

    // ---------------- HTML ----------------

    private static void WriteHtml(string path, ExportData data)
    {
        var sb = new StringBuilder(256 * 1024);
        sb.Append("""
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width, initial-scale=1"/>
""");
        sb.AppendLine("<title>AB Disk Analyzer — Storage Report</title>");
        sb.Append(HtmlCss);
        sb.AppendLine("</head><body>");

        sb.Append("""
<header class="brand">
  <div class="brand-mark"></div>
  <div>
    <h1>AB Disk Analyzer</h1>
    <p class="sub">Storage analysis report &middot; ABServers &middot; https://abservers.com</p>
  </div>
</header>
""");

        sb.AppendLine("<section class=\"cards\">");
        sb.AppendLine($"<div class=\"card\"><div class=\"k\">Scan location</div><div class=\"v mono\">{E(data.ScanLocation)}</div></div>");
        sb.AppendLine($"<div class=\"card\"><div class=\"k\">Scan date (UTC)</div><div class=\"v\">{E(data.ScanDateUtc.ToString("u"))}</div></div>");
        sb.AppendLine($"<div class=\"card\"><div class=\"k\">Duration</div><div class=\"v\">{E(data.ScanDuration.ToString())}</div></div>");
        sb.AppendLine($"<div class=\"card\"><div class=\"k\">Result</div><div class=\"v\">{(data.ScanCancelled ? "Cancelled (partial)" : "Completed")}</div></div>");
        sb.AppendLine("</section>");

        if (data.Summary.Count > 0)
        {
            sb.AppendLine("<h2>Summary</h2><table><tbody>");
            foreach (var (k, v) in data.Summary)
                sb.AppendLine($"<tr><th>{E(k)}</th><td>{E(v)}</td></tr>");
            sb.AppendLine("</tbody></table>");
        }

        foreach (var table in data.Tables)
        {
            sb.AppendLine($"<h2>{E(table.Title)}</h2>");
            sb.AppendLine("<div class=\"tablewrap\"><table>");
            sb.Append("<thead><tr>");
            foreach (var col in table.Columns) sb.Append($"<th>{E(col)}</th>");
            sb.AppendLine("</tr></thead><tbody>");
            foreach (var row in table.Rows)
            {
                sb.Append("<tr>");
                foreach (var cell in row) sb.Append($"<td>{E(cell)}</td>");
                sb.AppendLine("</tr>");
            }
            sb.AppendLine("</tbody></table></div>");
        }

        if (data.Notes.Count > 0)
        {
            sb.AppendLine("<h2>Notes</h2><ul>");
            foreach (var n in data.Notes) sb.AppendLine($"<li>{E(n)}</li>");
            sb.AppendLine("</ul>");
        }

        sb.Append($$"""
<footer>
  <p>AB Disk Analyzer {{AppInfo.Version}} &middot; Developed by ABServers &middot; https://abservers.com &middot; Copyright &copy; 2026 ABServers</p>
  <p>This report is read-only analysis output. No files were modified, moved or deleted by the analysis.</p>
</footer>
</body></html>
""");

        File.WriteAllText(path, sb.ToString(), new UTF8Encoding(false));
    }

    private static string E(string? value) => System.Net.WebUtility.HtmlEncode(value ?? "");

    private const string HtmlCss = """
<style>
:root{
  --bg:#0F172A; --panel:#1E293B; --elev:#263449; --border:#334155;
  --text:#F8FAFC; --text2:#94A3B8; --accent:#3B82F6; --appaccent:#8B5CF6;
  --success:#22C55E; --warning:#F59E0B; --danger:#EF4444;
}
@media print { :root{ --bg:#FFFFFF; --panel:#FFFFFF; --elev:#F8FAFC; --border:#CBD5E1; --text:#0F172A; --text2:#475569; } }
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--text);
     font-family:"Segoe UI Variable Text","Segoe UI",system-ui,sans-serif;font-size:14px;line-height:1.45}
header.brand{display:flex;align-items:center;gap:14px;padding:22px 28px;background:var(--panel);
     border-bottom:2px solid var(--appaccent)}
.brand-mark{width:40px;height:40px;border-radius:8px;
     background:conic-gradient(from 210deg,var(--appaccent) 0 25%,var(--accent) 25% 50%,#60A5FA 50% 75%,var(--accent) 75% 100%)}
h1{margin:0;font-size:20px;font-weight:600}
.sub{margin:2px 0 0;color:var(--text2);font-size:12px}
h2{font-size:16px;font-weight:600;margin:28px 28px 10px;padding-bottom:6px;border-bottom:1px solid var(--border)}
.cards{display:flex;flex-wrap:wrap;gap:12px;padding:20px 28px 0}
.card{background:var(--panel);border:1px solid var(--border);border-radius:8px;padding:12px 16px;min-width:200px;flex:1}
.card .k{color:var(--text2);font-size:11px;text-transform:uppercase;letter-spacing:.05em}
.card .v{font-size:16px;font-weight:600;margin-top:4px;word-break:break-all}
.mono{font-family:"Cascadia Mono",Consolas,monospace;font-size:12px}
.tablewrap{margin:0 28px;overflow-x:auto;border:1px solid var(--border);border-radius:8px}
table{border-collapse:collapse;width:100%;background:var(--panel)}
th{background:var(--elev);color:var(--text2);font-size:11px;text-transform:uppercase;letter-spacing:.04em;
   text-align:left;padding:8px 12px;border-bottom:1px solid var(--border);position:sticky;top:0}
td{padding:7px 12px;border-bottom:1px solid var(--border);vertical-align:top}
tbody tr:nth-child(even){background:rgba(148,163,184,.05)}
tbody tr:hover{background:rgba(59,130,246,.12)}
ul{margin:0 28px 20px;color:var(--text2)}
footer{margin:36px 28px 20px;padding-top:14px;border-top:1px solid var(--border);color:var(--text2);font-size:12px}
@media print{ body{background:#fff} .tablewrap{overflow:visible} }
</style>
""";
}