#Requires -Version 7.4

<#
.SYNOPSIS
    The desktop interface of jf, which looks like Jellyfin's desktop app: walls of posters in the
    terminal.

.DESCRIPTION
    jf starts this when Interface is set to Desktop in Settings, or with: jf -Interface Desktop.
    It can also be started directly.

    It uses the sign-in, settings, library queries and mpv playback of jf.ps1, which must be in the
    same folder, and replaces its lists with full-screen pages: a home page with rows of posters,
    libraries, detail pages, search and settings.

    It needs a terminal that can show sixel images, such as Windows Terminal 1.22 or later, and a
    window of at least 80 by 24 characters. fzf is not used.

    Keys: arrows move, Enter opens, Space plays, Esc goes back, Tab switches between home, the
    libraries, search and settings, / searches, Ctrl+W marks watched, F5 reloads, Ctrl+Q quits. In a
    library, a letter jumps to the first title starting with it. The mouse works too, on Windows.

.PARAMETER Query
    Opens the search page with the results for this text.

.PARAMETER Quality
    'original' or a bitrate such as 4M or 1500k, as in jf. Without it, the quality chosen in
    Settings is used.

.PARAMETER Resume
    Ask, Always or Never: overrides the resume behaviour chosen in Settings for this run.

.PARAMETER NoSync
    Does not report progress or watched state to the server.

.PARAMETER Insecure
    Skips TLS certificate checks, for servers with a self-signed certificate.

.EXAMPLE
    .\jf-desktop.ps1
    Opens the home page.

.EXAMPLE
    .\jf-desktop.ps1 -Quality 4M
    Plays everything transcoded to 4 Mbit/s.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Position = 0)][Alias('f')][string]$Query,
    [Alias('q')][ValidatePattern('^(?i)(original|\d+(\.\d+)?[km]?)$')][string]$Quality,
    [Alias('rm')][ValidateSet('Ask', 'Always', 'Never')][string]$Resume,
    [Alias('ns')][switch]$NoSync,
    [Alias('k')][switch]$Insecure
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Saved first, because dot-sourcing jf.ps1 sets variables with the names of its own parameters.
$script:DeskOption = @{} + $PSBoundParameters
$script:DeskIsMain = $MyInvocation.InvocationName -ne '.'

. (Join-Path $PSScriptRoot 'jf.ps1')

# Like jf.ps1, this file is pure ASCII: symbols are built from code points.

#region Parts of jf that behave differently on a full-screen page ----------------------------

# The functions below replace functions of jf.ps1, so that playback and errors from there show up
# on the page. Outside the pages (signing in, for example) they call the original.
$script:DeskOriginal = @{}
foreach ($name in 'Show-JfLine', 'Show-JfSuccess', 'Show-JfWarning', 'Show-JfStatus', 'Show-JfTrace', 'Select-JfItem', 'Invoke-JfLogin', 'Test-JfStopKey') {
    $script:DeskOriginal[$name] = (Get-Item -LiteralPath "function:$name").ScriptBlock
}

function Test-JfDeskActive {
    <#
    .SYNOPSIS
        True while the full-screen pages are on the screen.
    #>
    (Test-Path variable:script:Desk) -and $script:Desk -and $script:Desk.Active
}

function Show-JfLine {
    <#
    .SYNOPSIS
        Writes a line: at the bottom of the page, or as usual when no page is open.
    #>
    param([AllowEmptyString()][string]$Text = '', [switch]$NoNewline)
    if (Test-JfDeskActive) { Show-JfDeskMessage $Text }
    else { & $script:DeskOriginal['Show-JfLine'] -Text $Text -NoNewline:$NoNewline }
}

function Show-JfSuccess {
    <#
    .SYNOPSIS
        Writes a status line: at the bottom of the page, or as usual when no page is open.
    #>
    param([string]$Text)
    if (Test-JfDeskActive) { Show-JfDeskMessage $Text }
    else { & $script:DeskOriginal['Show-JfSuccess'] $Text }
}

function Show-JfWarning {
    <#
    .SYNOPSIS
        Writes a warning: at the bottom of the page, or as usual when no page is open.
    #>
    param([string]$Text)
    if (Test-JfDeskActive) { Show-JfDeskMessage $Text -Warning }
    else { & $script:DeskOriginal['Show-JfWarning'] $Text }
}

function Show-JfStatus {
    <#
    .SYNOPSIS
        Shows a short "Loading..." text; without text it is cleared.
    #>
    param([AllowEmptyString()][string]$Text = '')
    if (Test-JfDeskActive) { Show-JfDeskMessage $Text }
    else { & $script:DeskOriginal['Show-JfStatus'] $Text }
}

function Show-JfTrace {
    <#
    .SYNOPSIS
        Diagnostic lines would break the page, so they are only shown when no page is open.
    #>
    param([string]$Text)
    if (-not (Test-JfDeskActive)) { & $script:DeskOriginal['Show-JfTrace'] $Text }
}

function Invoke-JfLogin {
    <#
    .SYNOPSIS
        Signs in, or explains how when that is needed while a page is open.
    #>
    if (Test-JfDeskActive) { throw [JfException]::new('Your sign-in has expired. Quit with Ctrl+Q and start again to sign in.') }
    & $script:DeskOriginal['Invoke-JfLogin']
}

function Test-JfStopKey {
    <#
    .SYNOPSIS
        Called all the time while mpv runs: returns $true on Ctrl+C or Ctrl+Q, and finishes the page.
    #>
    if (-not (Test-JfDeskActive)) { return & $script:DeskOriginal['Test-JfStopKey'] }
    $stop = $false
    while ($null -ne ($key = $script:Desk.Console::Read())) {
        if ($key.Kind -ne 'Key' -or -not $key.Control -or $key.Key -notin 'C', 'Q') { continue }
        $stop = $true
        if ($key.Key -eq 'Q') { $script:Desk.Quit = $true }
    }
    if (Sync-JfDeskWindow) { Show-JfDeskPage -Page $script:Desk.Page }
    $null = Sync-JfDeskImage -Milliseconds 50
    $stop
}

function Select-JfItem {
    <#
    .SYNOPSIS
        Asks a question of jf.ps1 (which version, continue the queue) in a small window.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Items,
        [Parameter(Mandatory)][scriptblock]$Label,
        [string]$Prompt = 'jf',
        [string]$Header = '',
        [switch]$Multi,
        [AllowNull()][string[]]$Expect,
        [AllowNull()][scriptblock]$Preview,
        [string]$Image = '',
        [int]$StartIndex = 0,
        [switch]$NoSort,
        [switch]$Small
    )
    if (-not (Test-JfDeskActive)) { return & $script:DeskOriginal['Select-JfItem'] @PSBoundParameters }
    $index = Show-JfDeskDialog -Title $Prompt -Option @(foreach ($item in $Items) { & $Label $item }) -Index $StartIndex
    if ($index -lt 0) { return $null }
    [pscustomobject]@{ Key = ''; Index = $index; Items = @($Items[$index]) }
}

function Get-JfImageQuery {
    <#
    .SYNOPSIS
        The part of an item query that asks for pictures: posters, wide pictures and backdrops.
    #>
    @{ enableImages = $true; enableImageTypes = 'Primary', 'Backdrop', 'Thumb'; imageTypeLimit = 1 }
}

#endregion

#region Pictures, keyboard and mouse (C#) ----------------------------------------------------

function Get-JfDeskSource {
    <#
    .SYNOPSIS
        Returns the C# code: jf's image code, plus painting, loading and reading keys and mouse.
    #>
    # The classes below use parts of JfSixel that jf.ps1 itself only needs inside that class.
    # They get other names, because the lists of jf may have compiled that code already.
    (Get-JfPosterSource).Replace('private static', 'internal static').Replace('JfSixel', 'JfDeskSixel').Replace('JfPosterLoader', 'JfDeskPosterLoader') + @'

// Turns a picture from the server into sixel in exactly the size of its place on the page.
public static class JfDeskPaint
{
    private const int Back = 0x101010;
    public static int Accent = 0x00A4DC;

    public static byte[] Paint(byte[] png, string kind, int width, int height, int percent)
    {
        int w, h;
        int[] from = JfDeskSixel.ReadPng(png, out w, out h);
        var to = new int[width * height];
        // Fill the whole place and cut off what sticks out, evenly on both sides.
        double scale = Math.Min((double)w / width, (double)h / height);
        double left = (w - width * scale) / 2, top = (h - height * scale) / (kind == "Backdrop" ? 4 : 2);
        for (int y = 0; y < height; y++)
            for (int x = 0; x < width; x++)
                to[y * width + x] = Sample(from, w, h, left + (x + 0.5) * scale - 0.5, top + (y + 0.5) * scale - 0.5);
        if (kind == "Backdrop") Fade(to, width, height);
        else
        {
            if (percent > 0) Progress(to, width, height, percent);
            Corners(to, width, height, 7);
        }
        var palette = JfDeskSixel.GetPalette(to, 255);
        return Encoding.ASCII.GetBytes(JfDeskSixel.Write(JfDeskSixel.ToPalette(to, width, height, palette), width, height, palette));
    }

    private static int Sample(int[] p, int w, int h, double x, double y)
    {
        x = Math.Clamp(x, 0, w - 1); y = Math.Clamp(y, 0, h - 1);
        int x0 = (int)x, y0 = (int)y, x1 = Math.Min(x0 + 1, w - 1), y1 = Math.Min(y0 + 1, h - 1);
        return Mix(Mix(p[y0 * w + x0], p[y0 * w + x1], x - x0), Mix(p[y1 * w + x0], p[y1 * w + x1], x - x0), y - y0);
    }

    private static int Mix(int a, int b, double share)
    {
        int result = 0;
        for (int shift = 16; shift >= 0; shift -= 8)
        {
            int from = a >> shift & 255, to = b >> shift & 255;
            result |= (int)(from + (to - from) * share + 0.5) << shift;
        }
        return result;
    }

    private static double Smooth(double v) { v = Math.Clamp(v, 0, 1); return v * v * (3 - 2 * v); }

    // Lets a backdrop run into the background on the left and at the bottom.
    private static void Fade(int[] p, int width, int height)
    {
        for (int y = 0; y < height; y++)
            for (int x = 0; x < width; x++)
            {
                double show = 0.9 * Smooth(x / (0.6 * width)) * Smooth((height - 1 - y) / (0.4 * height));
                p[y * width + x] = Mix(Back, p[y * width + x], show);
            }
    }

    private static void Progress(int[] p, int width, int height, int percent)
    {
        for (int y = Math.Max(0, height - 8); y < height; y++)
            for (int x = 0; x < width; x++)
                p[y * width + x] = x < width * percent / 100 ? Accent : Mix(p[y * width + x], 0x202020, 0.85);
    }

    private static void Corners(int[] p, int width, int height, int radius)
    {
        for (int y = 0; y < Math.Min(radius, height); y++)
            for (int x = 0; x < Math.Min(radius, width); x++)
            {
                double dx = radius - x - 0.5, dy = radius - y - 0.5;
                if (dx * dx + dy * dy <= radius * radius) continue;
                foreach (int row in new[] { y, height - 1 - y })
                {
                    p[row * width + x] = Back;
                    p[row * width + width - 1 - x] = Back;
                }
            }
    }

    // The upper rows of a picture, for places that are partly below the bottom of the window.
    // Sixel is written in strips of 6 rows, each ending in '-'. A character from '?' on holds one
    // column of a strip, with the top row in the lowest bit.
    public static byte[] Clip(byte[] sixel, int rows)
    {
        int at = -1, last = 0;
        for (int strip = 0; strip < (rows + 5) / 6; strip++)
        {
            last = at + 1;
            at = Array.IndexOf(sixel, (byte)'-', at + 1);
            if (at < 0) return sixel;
        }
        var part = new byte[at + 2];
        Array.Copy(sixel, part, at);
        if (rows % 6 != 0 && rows > 6)
            for (int i = last; i < at; i++)
                if (part[i] >= 63) part[i] = (byte)((part[i] - 63 & (1 << rows % 6) - 1) + 63);
        part[at] = 0x1b;
        part[at + 1] = (byte)'\\';
        return part;
    }
}

// Loads pictures in the background, the ones asked for last first. A picture is named
// 'kind|width|height|percent|url'.
public sealed class JfDeskLoader : IDisposable
{
    private readonly object gate = new object();
    private readonly HttpClient client;
    private readonly CancellationTokenSource stop = new CancellationTokenSource();
    private readonly SemaphoreSlim work = new SemaphoreSlim(0);
    private readonly Dictionary<string, byte[]> done = new Dictionary<string, byte[]>();
    private readonly HashSet<string> busy = new HashSet<string>(), failed = new HashSet<string>();
    private readonly Task[] workers;
    private readonly int keep;
    private string[] wanted = new string[0];

    public JfDeskLoader(HttpClient client, int count, int keep)
    {
        this.client = client;
        this.keep = keep;
        workers = new Task[count];
        for (int i = 0; i < count; i++) workers[i] = Task.Run(Work);
    }

    // Replaces the list of pictures to load, most important first.
    public void Want(string[] names)
    {
        lock (gate) wanted = names;
        if (names.Length > 0) work.Release(workers.Length);
    }

    public byte[] Get(string name) { lock (gate) { byte[] sixel; return done.TryGetValue(name, out sixel) ? sixel : null; } }
    public void Forget() { lock (gate) { done.Clear(); failed.Clear(); } }
    public bool HasFailed(string name) { lock (gate) return failed.Contains(name); }
    public bool Has(string name) { lock (gate) return done.ContainsKey(name); }

    private string Next()
    {
        lock (gate)
            foreach (string name in wanted)
                if (!done.ContainsKey(name) && !failed.Contains(name) && busy.Add(name)) return name;
        return null;
    }

    private async Task Work()
    {
        try
        {
            while (true)
            {
                string name = Next();
                if (name == null) { await work.WaitAsync(stop.Token).ConfigureAwait(false); continue; }
                byte[] sixel = null;
                try
                {
                    var part = name.Split('|', 5);
                    using (var limit = CancellationTokenSource.CreateLinkedTokenSource(stop.Token))
                    {
                        limit.CancelAfter(20000);
                        var png = await client.GetByteArrayAsync(part[4], limit.Token).ConfigureAwait(false);
                        sixel = JfDeskPaint.Paint(png, part[0], int.Parse(part[1]), int.Parse(part[2]), int.Parse(part[3]));
                    }
                }
                catch (Exception) { }   // the place on the page then keeps showing the name
                stop.Token.ThrowIfCancellationRequested();
                lock (gate)
                {
                    busy.Remove(name);
                    if (sixel == null) failed.Add(name);
                    else
                    {
                        if (done.Count >= keep)
                        {
                            var stay = new HashSet<string>(wanted);
                            foreach (string old in new List<string>(done.Keys)) if (!stay.Contains(old)) done.Remove(old);
                        }
                        done[name] = sixel;
                    }
                }
            }
        }
        catch (OperationCanceledException) { }
    }

    public void Dispose()
    {
        stop.Cancel();
        try { Task.WaitAll(workers, 2000); } catch (AggregateException) { }
    }
}

public sealed class JfDeskEvent
{
    public string Kind = "Key";   // Key, Click, Up or Down (the mouse wheel)
    public ConsoleKey Key;
    public char Char;
    public bool Control, Shift, Alt;
    public int X, Y;              // counted from 1, like the terminal does
}

// Reads keys and the mouse, and writes to the terminal without PowerShell in between.
public static class JfDeskConsole
{
    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Explicit, Size = 20)]
    private struct Record
    {
        [System.Runtime.InteropServices.FieldOffset(0)] public ushort Type;
        [System.Runtime.InteropServices.FieldOffset(4)] public int KeyDown;
        [System.Runtime.InteropServices.FieldOffset(10)] public ushort KeyCode;
        [System.Runtime.InteropServices.FieldOffset(14)] public ushort Char;
        [System.Runtime.InteropServices.FieldOffset(16)] public uint KeyState;
        [System.Runtime.InteropServices.FieldOffset(4)] public short MouseX;
        [System.Runtime.InteropServices.FieldOffset(6)] public short MouseY;
        [System.Runtime.InteropServices.FieldOffset(8)] public int Buttons;
        [System.Runtime.InteropServices.FieldOffset(16)] public uint MouseFlags;
    }

    [System.Runtime.InteropServices.DllImport("kernel32")] private static extern IntPtr GetStdHandle(int which);
    [System.Runtime.InteropServices.DllImport("kernel32")] private static extern bool GetConsoleMode(IntPtr handle, out uint mode);
    [System.Runtime.InteropServices.DllImport("kernel32")] private static extern bool SetConsoleMode(IntPtr handle, uint mode);
    [System.Runtime.InteropServices.DllImport("kernel32")] private static extern bool GetNumberOfConsoleInputEvents(IntPtr handle, out uint count);
    [System.Runtime.InteropServices.DllImport("kernel32")] private static extern bool ReadConsoleInputW(IntPtr handle, out Record record, uint size, out uint count);

    private static readonly Stream Out = Console.OpenStandardOutput();
    private static uint inMode, outMode;
    private static bool saved, held;

    // Turns on the mouse, and turns off everything that would handle keys before we see them.
    public static void Start()
    {
        if (!OperatingSystem.IsWindows()) { Console.TreatControlCAsInput = true; return; }
        IntPtr input = GetStdHandle(-10), output = GetStdHandle(-11);
        if (!saved) { GetConsoleMode(input, out inMode); GetConsoleMode(output, out outMode); saved = true; }
        SetConsoleMode(input, 0x0008 | 0x0010 | 0x0080);   // window, mouse, extended flags (no quick edit)
        SetConsoleMode(output, outMode | 0x0001 | 0x0004);
    }

    public static void Stop()
    {
        if (!OperatingSystem.IsWindows()) { Console.TreatControlCAsInput = false; return; }
        if (!saved) return;
        SetConsoleMode(GetStdHandle(-10), inMode | 0x0080);
        SetConsoleMode(GetStdHandle(-11), outMode);
        saved = false;
    }

    // The next key press, click or turn of the wheel, or null when there is none waiting.
    public static JfDeskEvent Read()
    {
        if (!OperatingSystem.IsWindows())
        {
            if (!Console.KeyAvailable) return null;
            var key = Console.ReadKey(true);
            return new JfDeskEvent
            {
                Key = key.Key, Char = key.KeyChar, Control = key.Modifiers.HasFlag(ConsoleModifiers.Control),
                Shift = key.Modifiers.HasFlag(ConsoleModifiers.Shift), Alt = key.Modifiers.HasFlag(ConsoleModifiers.Alt)
            };
        }
        IntPtr input = GetStdHandle(-10);
        uint count;
        Record r;
        while (GetNumberOfConsoleInputEvents(input, out count) && count > 0 && ReadConsoleInputW(input, out r, 1, out count) && count > 0)
        {
            if (r.Type == 1 && r.KeyDown != 0 && r.KeyCode != 16 && r.KeyCode != 17 && r.KeyCode != 18 && (r.KeyCode != 0 || r.Char != 0))
                return new JfDeskEvent
                {
                    Key = (ConsoleKey)r.KeyCode, Char = (char)r.Char, Shift = (r.KeyState & 0x10) != 0,
                    // AltGr counts as Ctrl+Alt, but is only used to type characters.
                    Control = (r.KeyState & 0x0C) != 0 && (r.KeyState & 0x03) == 0, Alt = (r.KeyState & 0x03) != 0
                };
            if (r.Type != 2) continue;
            bool left = (r.Buttons & 1) != 0;
            if (r.MouseFlags == 4) return new JfDeskEvent { Kind = r.Buttons > 0 ? "Up" : "Down", X = r.MouseX + 1, Y = r.MouseY + 1 };
            bool click = left && !held && r.MouseFlags != 1;
            held = left;
            if (click) return new JfDeskEvent { Kind = "Click", X = r.MouseX + 1, Y = r.MouseY + 1 };
        }
        return null;
    }

    public static void Write(string text) { Write(Encoding.UTF8.GetBytes(text)); }
    public static void Write(byte[] data) { Out.Write(data, 0, data.Length); Out.Flush(); }
}
'@
}

#endregion

#region State, sizes and text ----------------------------------------------------------------

function Initialize-JfDesk {
    <#
    .SYNOPSIS
        Sets up the state of the pages.
    #>
    $e = [char]27
    $back = '48;2;16;16;16'
    $script:Desk = @{
        Active      = $false
        Console     = $null                                                 # the class JfDeskConsole
        Paint       = $null                                                 # the class JfDeskPaint
        Loader      = $null
        Libraries   = @()
        Cell        = [pscustomobject]@{ Sixel = $true; CellWidth = 10; CellHeight = 20 }
        Width       = 0
        Height      = 0
        Bottom      = 0                                                     # the last line of the page
        Size        = $null
        Out         = [System.Text.StringBuilder]::new()
        Pages       = [System.Collections.Generic.List[hashtable]]::new()    # the last one is shown
        Roots       = @{}                                                   # the pages behind the tabs
        Tabs        = @()
        TabAt       = 0
        TabHits     = @()
        Records     = @()                                                   # what is on the screen now
        Page        = $null                                                 # the page on the screen
        Shown       = ''
        ShownBands  = 0
        ShownTop    = 0
        Stamp       = 0                                                     # grows when data changes
        Dirty       = 'Clear'                                               # '', 'Draw' or 'Clear'
        Names       = @{}
        Message     = ''
        IsWarning   = $false
        MessageEnds = [datetime]::MaxValue
        Quit        = $false
        Switch      = $false                                                # to the lists, after quitting
        Goodbye     = ''                                                    # shown after quitting
        ByItself    = $false                                                # a countdown chose the answer
        Style       = @{
            Text     = "$e[0;38;2;204;204;204;${back}m"
            Bold     = "$e[0;1;38;2;255;255;255;${back}m"
            Dim      = "$e[0;38;2;140;140;140;${back}m"
            Accent   = "$e[0;1;38;2;0;164;220;${back}m"
            Logo     = "$e[0;1;38;2;170;92;195;${back}m"
            TabOn    = "$e[0;1;4;38;2;255;255;255;${back}m"
            Selected = "$e[0;1;38;2;255;255;255;48;2;0;164;220m"
            Button   = "$e[0;38;2;230;230;230;48;2;48;48;48m"
            Hole     = "$e[0;38;2;150;150;150;48;2;32;32;32m"
            Box      = "$e[0;38;2;230;230;230;48;2;36;36;36m"
            BoxBold  = "$e[0;1;38;2;255;255;255;48;2;36;36;36m"
            Warning  = "$e[0;1;38;2;255;196;84;${back}m"
        }
        Sign        = @{
            Play = [string][char]0x25B6; Check = [string][char]0x2713; Dot = [string][char]0x00B7; Star = [string][char]0x2605
            Dash = [string][char]0x2013; Ellipsis = [string][char]0x2026; Logo = [string][char]0x25B2; Cursor = [string][char]0x2588
            Less = [string][char]0x2039; More = [string][char]0x203A; Again = [string][char]0x21BA
            # A frame of half blocks touches the picture on all sides.
            TopLeft = [string][char]0x2597; Top = [string][char]0x2584; TopRight = [string][char]0x2596
            Left = [string][char]0x2590; Right = [string][char]0x258C
            BottomLeft = [string][char]0x259D; Bottom = [string][char]0x2580; BottomRight = [string][char]0x2598
        }
    }
}

function Sync-JfDeskColor {
    <#
    .SYNOPSIS
        Applies the accent color from the settings.
    #>
    $desk = $script:Desk
    $color = @{ Blue = 0x00A4DC; Purple = 0xAA5CC3; Pink = 0xD9508E; Red = 0xD34545; Orange = 0xD9822B; Green = 0x3C9D5A }[$script:Jf.Config.AccentColor]
    $rgb = "$($color -shr 16);$($color -shr 8 -band 255);$($color -band 255)"
    $e = [char]27
    $desk.Style.Accent = "$e[0;1;38;2;$rgb;48;2;16;16;16m"
    $desk.Style.Selected = "$e[0;1;38;2;255;255;255;48;2;${rgb}m"
    if ($desk.Paint -and $desk.Paint::Accent -ne $color) {
        $desk.Paint::Accent = $color
        if ($desk.Loader) { $desk.Loader.Forget() }   # progress bars in pictures have this color
    }
    $desk.Dirty = 'Clear'
}

function Get-JfDeskSize {
    <#
    .SYNOPSIS
        Decides how large the pictures are for a window size, in characters.
    #>
    param([int]$Width, [int]$Height, [object]$Cell)
    $room = $Height - 3   # without the top bar and the bottom line
    $cellWidth, $cellHeight = $Cell.CellWidth, $Cell.CellHeight
    $shape = {
        param([int]$Rows, [double]$Ratio)
        $columns = [int][math]::Ceiling($Rows * $cellHeight * $Ratio / $cellWidth)
        [pscustomobject]@{ Rows = $Rows; Columns = $columns }
    }
    $heroRows = [math]::Clamp([int][math]::Round($room * 0.52), 12, 24)
    $size = [pscustomobject]@{
        Room     = $room
        Poster   = & $shape ([math]::Clamp([int][math]::Round($room * 0.33), 7, 16)) (2 / 3)
        Wide     = & $shape ([math]::Clamp([int][math]::Round($room * 0.2), 5, 10)) (16 / 9)
        Thumb    = & $shape 5 (16 / 9)
        Hero     = & $shape $heroRows (2 / 3)
        Backdrop = & $shape $heroRows (16 / 9)
    }
    $size.Backdrop.Columns = [math]::Min($size.Backdrop.Columns, [int][math]::Floor($Width * 0.42))
    $size
}

function Format-JfDeskText {
    <#
    .SYNOPSIS
        Makes a text exactly -Width columns wide: cut off with an ellipsis, or filled with spaces.
    #>
    param([AllowEmptyString()][string]$Text, [int]$Width, [switch]$Center)
    if ($Width -le 0) { return '' }
    $wide = $Text -cmatch '[^\x20-\x7e]'
    $length = if ($wide) { Get-JfTextWidth $Text } else { $Text.Length }
    if ($length -gt $Width) {
        $take = [math]::Min($Text.Length, $Width - 1)
        if ($wide) { while ($take -gt 0 -and (Get-JfTextWidth $Text.Substring(0, $take)) -gt $Width - 1) { $take-- } }
        if ($take -gt 0 -and [char]::IsHighSurrogate($Text[$take - 1])) { $take-- }
        $Text = $Text.Substring(0, $take).TrimEnd() + $script:Desk.Sign.Ellipsis
        $length = if ($wide) { Get-JfTextWidth $Text } else { $Text.Length }
    }
    $before = if ($Center) { [int][math]::Floor(($Width - $length) / 2) } else { 0 }
    (' ' * $before) + $Text + (' ' * [math]::Max(0, $Width - $length - $before))
}

function Add-JfDeskText {
    <#
    .SYNOPSIS
        Puts a text on the page. Parts below the last line of the page are left out.
    #>
    param([int]$X, [int]$Y, [AllowEmptyString()][string]$Text, [string]$Style = 'Text', [switch]$Anywhere)
    if ($Y -gt $script:Desk.Bottom -and -not $Anywhere) { return }
    $null = $script:Desk.Out.Append("$([char]27)[$Y;${X}H").Append($script:Desk.Style[$Style]).Append($Text)
}

function Write-JfDeskOutput {
    <#
    .SYNOPSIS
        Sends everything added so far to the terminal, which shows it in one go.
    #>
    $e = [char]27
    if ($script:Desk.Out.Length -eq 0) { return }
    $script:Desk.Console::Write("$e[?2026h$($script:Desk.Out)$e[?2026l")
    $null = $script:Desk.Out.Clear()
}

function Show-JfDeskMessage {
    <#
    .SYNOPSIS
        Shows a message on the bottom line for a few seconds, or clears it.
    #>
    param([AllowEmptyString()][string]$Text = '', [switch]$Warning)
    $desk = $script:Desk
    $desk.Message = ConvertTo-JfPlainText (Hide-JfSecret $Text)
    $desk.IsWarning = [bool]$Warning
    $desk.MessageEnds = [datetime]::UtcNow.AddSeconds($(if ($Warning) { 9 } else { 5 }))
    Show-JfDeskBottom
    Write-JfDeskOutput
}

#endregion

#region Items: pictures, captions and queries -------------------------------------------------

function Get-JfDeskPicture {
    <#
    .SYNOPSIS
        Names the picture for an item the way JfDeskLoader wants it, or returns ''.
    .DESCRIPTION
        Wide pictures of episodes in mixed lists show the series, as in Jellyfin. In a list of
        episodes (Still) they show a scene from that episode.
    #>
    param(
        [Parameter(Mandatory)][object]$Item,
        [Parameter(Mandatory)][ValidateSet('Poster', 'Wide', 'Still', 'Backdrop')][string]$Kind,
        [Parameter(Mandatory)][object]$Shape
    )
    $percent = if ($Kind -eq 'Backdrop') { 0 } else { Get-JfDeskPercent $Item }
    $id = [string](Get-JfProp $Item 'Id' -Default '')
    $isSpoiler = Test-JfSpoiler $Item
    $key = "$id|$Kind|$($Shape.Columns)|$($Shape.Rows)|$percent|$isSpoiler"
    if ($script:Desk.Names.ContainsKey($key)) { return $script:Desk.Names[$key] }

    $own = @{ Id = $id; Type = 'Primary'; Tag = Get-JfProp $Item 'ImageTags.Primary' }
    $thumb = @{ Id = $id; Type = 'Thumb'; Tag = Get-JfProp $Item 'ImageTags.Thumb' }
    $backdrop = @{ Id = $id; Type = 'Backdrop/0'; Tag = (Get-JfProp $Item 'BackdropImageTags' -Default @()) | Select-Object -First 1 }
    $series = @{ Id = Get-JfProp $Item 'SeriesId'; Type = 'Primary'; Tag = Get-JfProp $Item 'SeriesPrimaryImageTag' }
    $parentThumb = @{ Id = Get-JfProp $Item 'ParentThumbItemId'; Type = 'Thumb'; Tag = Get-JfProp $Item 'ParentThumbImageTag' }
    $parentBackdrop = @{
        Id   = Get-JfProp $Item 'ParentBackdropItemId'
        Type = 'Backdrop/0'
        Tag  = (Get-JfProp $Item 'ParentBackdropImageTags' -Default @()) | Select-Object -First 1
    }
    $isEpisode = (Get-JfProp $Item 'Type') -eq 'Episode'
    $choices = switch ($Kind) {
        'Poster' { if ($isEpisode) { $series, $own } else { $own, $series } }
        'Still' { $own, $parentThumb, $parentBackdrop }
        'Wide' { if ($isEpisode) { $parentThumb, $parentBackdrop, $own } else { $thumb, $backdrop, $own } }
        'Backdrop' { $backdrop, $parentBackdrop, $parentThumb }
    }
    if ($isSpoiler) { $choices = @($parentThumb; $parentBackdrop; $series) }
    if ($isSpoiler -and $Kind -eq 'Poster') { $choices = @($series) }
    $name = ''
    foreach ($choice in $choices) {
        if (-not $choice.Id -or -not $choice.Tag) { continue }
        $width = $Shape.Columns * $script:Desk.Cell.CellWidth
        $height = $Shape.Rows * $script:Desk.Cell.CellHeight
        $url = Get-JfUrl -BaseUrl $script:Jf.ServerUrl -Path "/Items/$($choice.Id)/Images/$($choice.Type)" -Query @{
            fillWidth = $width; fillHeight = $height; format = 'Png'; tag = $choice.Tag
        }
        $name = "$Kind|$width|$height|$percent|$url"
        break
    }
    $script:Desk.Names[$key] = $name
    $name
}

function Get-JfDeskPercent {
    <#
    .SYNOPSIS
        Returns how much of a movie or episode was watched, for its progress bar; 0 for no bar.
    #>
    param([Parameter(Mandatory)][object]$Item)
    if ((Get-JfProp $Item 'Type') -notin 'Movie', 'Episode', 'Video') { return 0 }
    $watch = Get-JfWatchState $Item
    if ($watch.State -ne 'InProgress') { return 0 }
    [math]::Max(1, $watch.Percent)
}

function Get-JfDeskBadge {
    <#
    .SYNOPSIS
        Returns the mark in the corner of a picture: watched, the number of unwatched episodes, or ''.
    #>
    param([Parameter(Mandatory)][object]$Item)
    if ((Get-JfProp $Item 'Type') -notin 'Movie', 'Episode', 'Video', 'Series', 'Season') { return '' }
    $unwatched = [int](Get-JfProp $Item 'UserData.UnplayedItemCount' -Default 0)
    if ($unwatched -gt 0) { return " $unwatched " }
    if ((Get-JfWatchState $Item).State -eq 'Watched') { return " $($script:Desk.Sign.Check) " }
    ''
}

function Get-JfDeskCaption {
    <#
    .SYNOPSIS
        Returns the two lines below a picture. -InSeries: on a page about that series, so its name
        is not needed.
    #>
    param([Parameter(Mandatory)][object]$Item, [switch]$InSeries)
    $name = ConvertTo-JfPlainText (Get-JfProp $Item 'Name' -Default '')
    switch (Get-JfProp $Item 'Type') {
        'Episode' {
            if ($InSeries) {
                Get-JfItemTitle $Item
                "$(Get-JfEpisodeCode $Item)"
                return
            }
            ConvertTo-JfPlainText (Get-JfProp $Item 'SeriesName' -Default '')
            "$(Get-JfEpisodeCode $Item) $(Get-JfItemTitle $Item)".Trim()
            return
        }
        'Season' {
            if (-not $InSeries) {
                ConvertTo-JfPlainText (Get-JfProp $Item 'SeriesName' -Default '')
                Get-JfItemTitle $Item
                return
            }
            Get-JfItemTitle $Item
            $count = [int](Get-JfProp $Item 'RecursiveItemCount' -Default (Get-JfProp $Item 'ChildCount' -Default 0))
            if ($count -gt 0) { Format-JfCount -Count $count -Singular 'episode' -Plural 'episodes' } else { '' }
            return
        }
        'Series' {
            $name
            $first = "$(Get-JfProp $Item 'ProductionYear' -Default '')"
            $last = if ((Get-JfProp $Item 'Status') -eq 'Continuing') { 'Present' } else { Get-JfDeskYear (Get-JfProp $Item 'EndDate') }
            if ($first -and $last -and $last -ne $first) { "$first $($script:Desk.Sign.Dash) $last" } else { $first }
            return
        }
    }
    $name
    "$(Get-JfProp $Item 'ProductionYear' -Default '')"
}

function Get-JfDeskYear {
    <#
    .SYNOPSIS
        Returns the year of a date from the server, or ''.
    #>
    param([AllowNull()][object]$Date)
    if ($Date -is [datetime]) { return "$($Date.Year)" }
    if ("$Date" -match '^(\d{4})-') { return $Matches[1] }
    ''
}

function Get-JfDeskFact {
    <#
    .SYNOPSIS
        Returns the facts on a detail page (year, length, rating, age limit, state) as lines of at
        most -Width columns, without breaking a fact in two.
    #>
    param([Parameter(Mandatory)][object]$Item, [int]$Width = 80)
    $type = Get-JfProp $Item 'Type'
    $runTime = [long](Get-JfProp $Item 'RunTimeTicks' -Default 0)
    $watch = Get-JfWatchState $Item
    $rating = Get-JfProp $Item 'CommunityRating'
    $playable = $type -in 'Movie', 'Episode', 'Video'
    $years = if ($type -eq 'Series') { @(Get-JfDeskCaption $Item)[1] } else { "$(Get-JfProp $Item 'ProductionYear' -Default '')" }
    $facts = @(
        $years
        if ($playable) { Format-JfDuration $runTime }
        if ($rating) { "$($script:Desk.Sign.Star) $(([double]$rating).ToString('0.0', [cultureinfo]::InvariantCulture))" }
        ConvertTo-JfPlainText (Get-JfProp $Item 'OfficialRating' -Default '')
        if ($playable -and $runTime -gt 0) {
            $left = $runTime - $(if ($watch.State -eq 'InProgress') { $watch.Position } else { 0 })
            "Ends at $([datetime]::Now.AddTicks($left).ToString('t'))"
        }
        if ($watch.State -eq 'Watched') { "$($script:Desk.Sign.Check) Watched" }
    )
    $line = ''
    foreach ($fact in $facts) {
        if (-not $fact) { continue }
        $longer = if ($line) { "$line $($script:Desk.Sign.Dot) $fact" } else { $fact }
        if ($line -and (Get-JfTextWidth $longer) -gt $Width) {
            $line
            $longer = $fact
        }
        $line = $longer
    }
    $line
}

function Get-JfDeskLatest {
    <#
    .SYNOPSIS
        Returns what was added last to one library; new episodes are grouped by series.
    #>
    param([Parameter(Mandatory)][object]$Library)
    $query = @{
        userId     = $script:Jf.UserId; parentId = $Library.Id; includeItemTypes = 'Movie', 'Episode'
        groupItems = $true; limit = 20; fields = 'Overview', 'Genres'
    } + (Get-JfImageQuery)
    @(Invoke-JfApi -Path '/Items/Latest' -Query $query) | Where-Object { $_ }
}

function Get-JfDeskSimilar {
    <#
    .SYNOPSIS
        Returns movies and series that are like this one.
    #>
    param([Parameter(Mandatory)][object]$Item)
    $query = @{ userId = $script:Jf.UserId; limit = 16; fields = 'Overview', 'Genres' } + (Get-JfImageQuery)
    @((Invoke-JfApi -Path "/Items/$($Item.Id)/Similar" -Query $query).Items) | Where-Object { $_ }
}

function Get-JfDeskNext {
    <#
    .SYNOPSIS
        Returns the episode that Play starts for a series or season: the next one to watch.
    #>
    param([Parameter(Mandatory)][object]$Item)
    if ((Get-JfProp $Item 'Type') -eq 'Series') {
        $query = @{ userId = $script:Jf.UserId; seriesId = $Item.Id; limit = 1 } + (Get-JfImageQuery)
        $next = @((Invoke-JfApi -Path '/Shows/NextUp' -Query $query).Items) | Where-Object { $_ } | Select-Object -First 1
        if ($next) { return $next }
        $episodes = @(Get-JfEpisode -SeriesId $Item.Id | Where-Object { (Get-JfProp $_ 'ParentIndexNumber' -Default -1) -ne 0 })
    }
    else { $episodes = @(Get-JfEpisode -SeriesId $Item.SeriesId -SeasonId $Item.Id) }
    if ($episodes.Count -eq 0) { return $null }
    $episodes[(Get-JfStartIndex $episodes)]
}

#endregion

#region Layout: parts, bands and moving around -------------------------------------------------

# A page has parts: Hero (details and buttons), Row (scrolls sideways), Grid (a wall), Episodes (a
# list), Input (the search box) and Settings (one group of them). For drawing, parts are cut into bands: one line of pictures each.
# The focus is a part (Page.At, -1 is the top bar) and an item in it (Part.Index).

function Get-JfDeskPart {
    <#
    .SYNOPSIS
        Creates one part of a page.
    #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('Hero', 'Row', 'Grid', 'Episodes', 'Input', 'Settings')][string]$Kind,
        [string]$Title = '',
        [ValidateSet('Poster', 'Wide', 'Still')][string]$Picture = 'Poster',
        [AllowEmptyCollection()][object[]]$Items = @()
    )
    @{ Name = $Name; Kind = $Kind; Title = $Title; Picture = $Picture; Items = $Items; Index = 0; Offset = 0; Text = '' }
}

function Test-JfDeskPart {
    <#
    .SYNOPSIS
        True when a part is shown: lists without items are not.
    #>
    param([Parameter(Mandatory)][hashtable]$Part)
    $Part.Kind -in 'Hero', 'Input' -or $Part.Items.Count -gt 0
}

function Get-JfDeskShape {
    <#
    .SYNOPSIS
        Returns the picture size of a part.
    #>
    param([Parameter(Mandatory)][hashtable]$Part)
    $size = $script:Desk.Size
    if ($Part.Kind -eq 'Hero') { return $size.Hero }
    if ($Part.Kind -eq 'Episodes') { return $size.Thumb }
    if ($Part.Kind -eq 'Settings') { return [pscustomobject]@{ Rows = 0; Columns = 0 } }
    if ($Part.Picture -eq 'Poster') { $size.Poster } else { $size.Wide }
}

function Get-JfDeskPerBand {
    <#
    .SYNOPSIS
        Returns how many pictures fit next to each other. Each takes a frame and a gap: 3 columns.
    #>
    param([Parameter(Mandatory)][hashtable]$Part)
    if ($Part.Kind -notin 'Row', 'Grid') { return 1 }
    [math]::Max(1, [int][math]::Floor(($script:Desk.Width - 4) / ((Get-JfDeskShape $Part).Columns + 3)))
}

function Get-JfDeskBand {
    <#
    .SYNOPSIS
        Cuts a page into bands, from top to bottom.
    #>
    param([Parameter(Mandatory)][hashtable]$Page)
    for ($p = 0; $p -lt $Page.Parts.Count; $p++) {
        $part = $Page.Parts[$p]
        if (-not (Test-JfDeskPart $part)) { continue }
        $rows = (Get-JfDeskShape $part).Rows
        $per = Get-JfDeskPerBand $part
        if ($part.Kind -eq 'Settings') {
            $last = $part.Items.Count - 1
            for ($i = 0; $i -le $last; $i++) {
                [pscustomobject]@{
                    Part = $part; Number = $p; Start = $i; Count = 1; Title = if ($i -eq 0) { $part.Title } else { '' }
                    Height = 1 + [int]($i -eq 0) + [int]($i -eq $last)
                }
            }
            continue
        }
        if ($part.Kind -in 'Grid', 'Episodes') {
            $height = $rows + $(if ($part.Kind -eq 'Grid') { 4 } else { 2 })
            for ($start = 0; $start -lt $part.Items.Count; $start += $per) {
                $title = if ($start -eq 0) { $part.Title } else { '' }
                [pscustomobject]@{
                    Part = $part; Number = $p; Start = $start; Count = [math]::Min($per, $part.Items.Count - $start)
                    Title = $title; Height = $height + [int][bool]$title
                }
            }
            continue
        }
        if ($part.Kind -eq 'Row') {
            $part.Offset = Get-JfDeskOffset -Index $part.Index -Offset $part.Offset -Visible $per -Count $part.Items.Count
            $count = [math]::Min($per, $part.Items.Count - $part.Offset)
            [pscustomobject]@{ Part = $part; Number = $p; Start = $part.Offset; Count = $count; Title = $part.Title; Height = $rows + 6 }
            continue
        }
        $height = if ($part.Kind -eq 'Hero') { $rows + 1 } else { 3 }
        [pscustomobject]@{ Part = $part; Number = $p; Start = 0; Count = 0; Title = ''; Height = $height }
    }
}

function Get-JfDeskOffset {
    <#
    .SYNOPSIS
        Returns the first item to show in a row, moving no further than needed to show -Index.
    #>
    param([int]$Index, [int]$Offset, [int]$Visible, [int]$Count)
    if ($Index -lt $Offset) { $Offset = $Index }
    if ($Index -ge $Offset + $Visible) { $Offset = $Index - $Visible + 1 }
    [math]::Max(0, [math]::Min($Offset, $Count - $Visible))
}

function Get-JfDeskTop {
    <#
    .SYNOPSIS
        Returns the first band to show, moving no further than needed to show band -Focus whole.
    #>
    param([int[]]$Height, [int]$Focus, [int]$Top, [int]$Room)
    if ($Focus -le $Top) { return [math]::Max(0, $Focus) }
    $total = 0
    for ($i = $Focus; $i -ge 0; $i--) {
        $total += $Height[$i]
        if ($total -gt $Room) { return [math]::Max($Top, [math]::Min($Focus, $i + 1)) }
    }
    $Top
}

function Get-JfDeskFocusBand {
    <#
    .SYNOPSIS
        Returns the number of the band with the focus (0 when the focus is on the top bar).
    #>
    param([AllowEmptyCollection()][object[]]$Band, [Parameter(Mandatory)][hashtable]$Page)
    for ($i = 0; $i -lt $Band.Count; $i++) {
        if ($Band[$i].Number -ne $Page.At) { continue }
        if ($Band[$i].Count -eq 0) { return $i }
        $index = $Band[$i].Part.Index
        if ($index -ge $Band[$i].Start -and $index -lt $Band[$i].Start + $Band[$i].Count) { return $i }
    }
    0
}

function Move-JfDeskFocus {
    <#
    .SYNOPSIS
        Moves the focus for one of: Up, Down, Left, Right, PageUp, PageDown, Home, End.
    #>
    param([Parameter(Mandatory)][hashtable]$Page, [Parameter(Mandatory)][string]$To)
    $desk = $script:Desk
    if ($Page.At -lt 0) {
        if ($To -eq 'Left') { $desk.TabAt = [math]::Max(0, $desk.TabAt - 1) }
        elseif ($To -eq 'Right') { $desk.TabAt = [math]::Min($desk.Tabs.Count - 1, $desk.TabAt + 1) }
        elseif ($To -in 'Down', 'PageDown') { $Page.At = Get-JfDeskNearPart -Page $Page -From -1 -Step 1 }
        return
    }
    $part = $Page.Parts[$Page.At]
    $last = $part.Items.Count - 1
    $per = Get-JfDeskPerBand $part
    $isWall = $part.Kind -in 'Grid', 'Episodes', 'Settings'
    $before = $Page.At
    switch ($To) {
        'Left' { if ($part.Kind -notin 'Episodes', 'Settings') { $part.Index = [math]::Max(0, $part.Index - 1) } }
        'Right' { if ($part.Kind -notin 'Episodes', 'Settings') { $part.Index = [math]::Max(0, [math]::Min($last, $part.Index + 1)) } }
        'Home' { $part.Index = 0 }
        'End' { $part.Index = [math]::Max(0, $last) }
        { $_ -in 'PageUp', 'PageDown' } {
            if ($isWall) {
                $bands = [math]::Max(1, [int][math]::Floor($desk.Size.Room / ((Get-JfDeskShape $part).Rows + 4)))
                $step = $per * $bands * $(if ($To -eq 'PageUp') { -1 } else { 1 })
                $part.Index = [math]::Clamp($part.Index + $step, 0, [math]::Max(0, $last))
            }
            else { $part.Index = [math]::Clamp($part.Index + $(if ($To -eq 'PageUp') { - $per } else { $per }), 0, [math]::Max(0, $last)) }
        }
        'Up' {
            if ($isWall -and $part.Index -ge $per) { $part.Index -= $per }
            else {
                $Page.At = Get-JfDeskNearPart -Page $Page -From $Page.At -Step -1
                if ($Page.At -lt 0) { $desk.TabAt = Get-JfDeskTabIndex }
            }
        }
        'Down' {
            $lastBand = [math]::Floor($last / $per)
            if ($isWall -and [math]::Floor($part.Index / $per) -lt $lastBand) { $part.Index = [math]::Min($last, $part.Index + $per) }
            else {
                $next = Get-JfDeskNearPart -Page $Page -From $Page.At -Step 1
                if ($next -ge 0) { $Page.At = $next }
            }
        }
    }
    # Groups of settings are one list: enter the next at its first line, the one above at its last.
    if ($Page.At -ge 0 -and $Page.At -ne $before -and $Page.Parts[$Page.At].Kind -eq 'Settings') {
        $Page.Parts[$Page.At].Index = if ($Page.At -gt $before) { 0 } else { $Page.Parts[$Page.At].Items.Count - 1 }
    }
}

function Get-JfDeskNearPart {
    <#
    .SYNOPSIS
        Returns the next shown part above (-Step -1) or below; -1 when there is none.
    #>
    param([Parameter(Mandatory)][hashtable]$Page, [int]$From, [int]$Step)
    for ($i = $From + $Step; $i -ge 0 -and $i -lt $Page.Parts.Count; $i += $Step) {
        if (Test-JfDeskPart $Page.Parts[$i]) { return $i }
    }
    -1
}

function Get-JfDeskFocusItem {
    <#
    .SYNOPSIS
        Returns the item with the focus, or the item a detail page is about.
    #>
    param([Parameter(Mandatory)][hashtable]$Page)
    if ($Page.At -lt 0) { return $null }
    $part = $Page.Parts[$Page.At]
    if ($part.Kind -eq 'Hero') { return $Page.Item }
    if ($part.Items.Count -eq 0) { return $null }
    $part.Items[$part.Index]
}

function Get-JfDeskJump {
    <#
    .SYNOPSIS
        Returns the number of the first item starting with a letter, ignoring The, A and An; or -1.
    #>
    param([AllowEmptyCollection()][object[]]$Items, [char]$Letter)
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $name = (Get-JfProp $Items[$i] 'SortName' -Default (Get-JfProp $Items[$i] 'Name' -Default '')) -replace '^(?i)(the|an?)\s+(?=\S)', ''
        if ($name.StartsWith([string]$Letter, [StringComparison]::OrdinalIgnoreCase)) { return $i }
    }
    -1
}

#endregion

#region Drawing --------------------------------------------------------------------------------

function Show-JfDeskPage {
    <#
    .SYNOPSIS
        Draws a page. Pictures that are already in the right place are left alone, because sending
        them again would take most of the time.
    #>
    param([Parameter(Mandatory)][hashtable]$Page)
    $desk = $script:Desk
    $e = [char]27
    $clear = $desk.Dirty -eq 'Clear' -or $desk.Shown -ne $Page.Id
    $desk.Dirty = ''
    if ($desk.Width -lt 80 -or $desk.Height -lt 24) {
        $desk.Records = @()
        $desk.Page = $Page
        $desk.Shown = ''
        $null = $desk.Out.Append("$($desk.Style.Text)$e[2J")
        $text = "Please make the window larger: at least 80 by 24, it is $($desk.Width) by $($desk.Height)."
        $y = 1
        foreach ($line in @(Split-JfText -Text $text -Width ([math]::Max(10, $desk.Width - 1)))) { Add-JfDeskText -X 1 -Y ($y++) -Text $line -Anywhere }
        Write-JfDeskOutput
        return
    }
    $bands = @(Get-JfDeskBand $Page)
    $focus = Get-JfDeskFocusBand -Band $bands -Page $Page
    $heights = @($bands | ForEach-Object { $_.Height })
    $Page.Top = [math]::Min([math]::Max(0, $bands.Count - 1), $Page.Top)
    if ($bands.Count -gt 0) { $Page.Top = Get-JfDeskTop -Height $heights -Focus $focus -Top $Page.Top -Room $desk.Size.Room }

    $null = $desk.Out.Append($desk.Style.Text)
    if ($clear) {
        $null = $desk.Out.Append("$e[2J")
        $desk.Records = @()
    }
    elseif ($desk.ShownTop -ne $Page.Top -and $desk.ShownBands -eq $bands.Count) {
        # The terminal can move the lines, pictures included, much faster than they can be redrawn.
        $low = [math]::Min($desk.ShownTop, $Page.Top)
        $high = [math]::Max($desk.ShownTop, $Page.Top)
        $lines = ($heights[$low..($high - 1)] | Measure-Object -Sum).Sum
        if ($lines -lt $desk.Size.Room) {
            $down = $Page.Top -gt $desk.ShownTop
            $null = $desk.Out.Append("$e[3;$($desk.Bottom)r$e[$lines$(if ($down) { 'S' } else { 'T' })$e[r")
            Move-JfDeskRecord -Lines $(if ($down) { - $lines } else { $lines })
        }
    }

    Show-JfDeskTopBar -Page $Page
    $old = $desk.Records
    $new = [System.Collections.Generic.List[hashtable]]::new()
    $ahead = [System.Collections.Generic.List[string]]::new()
    $y = 3
    $i = $Page.Top
    for (; $i -lt $bands.Count -and $y -le $desk.Bottom; $i++) {
        $new.Add((Show-JfDeskBand -Page $Page -Band $bands[$i] -Y $y -Focused ($i -eq $focus -and $Page.At -ge 0) -Old $old -Ahead $ahead))
        $y += $bands[$i].Height
    }
    # Load the next line of a wall before it is needed.
    if ($i -lt $bands.Count -and $bands[$i].Part.Kind -in 'Grid', 'Episodes') {
        $band = $bands[$i]
        foreach ($item in $band.Part.Items[$band.Start..($band.Start + $band.Count - 1)]) {
            $ahead.Add((Get-JfDeskPicture -Item $item -Kind $band.Part.Picture -Shape (Get-JfDeskShape $band.Part)))
        }
    }
    if (-not $clear) { for (; $y -le $desk.Bottom; $y++) { Add-JfDeskText -X 1 -Y $y -Text "$e[2K" } }
    $desk.Records = $new.ToArray()
    $desk.Page = $Page
    $desk.Shown = $Page.Id
    $desk.ShownTop = $Page.Top
    $desk.ShownBands = $bands.Count
    if ($bands.Count -eq 0 -and $Page.Load.Count -eq 0) {
        Add-JfDeskText -X 4 -Y 5 -Text 'There is nothing here.' -Style Dim
    }
    Show-JfDeskBottom -Page $Page
    Write-JfDeskOutput
    $wanted = @(foreach ($record in $desk.Records) { foreach ($slot in $record.Slots) { if (-not $slot.Drawn) { $slot.Name } } }) + $ahead
    $desk.Loader.Want([string[]]@($wanted | Where-Object { $_ }))
}

function Move-JfDeskRecord {
    <#
    .SYNOPSIS
        Notes that the terminal moved the page up or down by some lines.
    #>
    param([int]$Lines)
    $desk = $script:Desk
    $desk.Records = @(
        foreach ($record in $desk.Records) {
            $record.Y += $Lines
            $record.Look = ''   # texts are written again
            if ($record.Y -lt 3 -or $record.Y -gt $desk.Bottom) { continue }
            $record.Slots = @(
                foreach ($slot in $record.Slots) {
                    $slot.Y += $Lines
                    $slot.Rows = [math]::Min($slot.Rows, $desk.Bottom - $slot.Y + 1)
                    if ($slot.Rows -gt 0) { $slot }
                }
            )
            $record
        }
    )
}

function Show-JfDeskTopBar {
    <#
    .SYNOPSIS
        Draws the bar with the tabs.
    #>
    param([Parameter(Mandatory)][hashtable]$Page)
    $desk = $script:Desk
    $e = [char]27
    Add-JfDeskText -X 1 -Y 1 -Text "$e[2K"
    Add-JfDeskText -X 3 -Y 1 -Text $desk.Sign.Logo -Style Logo
    Add-JfDeskText -X 5 -Y 1 -Text 'Jellyfin' -Style Bold
    $current = Get-JfDeskTabIndex
    $x = 17
    $name = ConvertTo-JfPlainText $script:Jf.UserName
    $end = $desk.Width - $name.Length - 4
    $desk.TabHits = @(
        for ($i = 0; $i -lt $desk.Tabs.Count; $i++) {
            $text = Format-JfDeskText -Text $desk.Tabs[$i].Title -Width ([math]::Min(20, (Get-JfTextWidth $desk.Tabs[$i].Title)))
            $width = Get-JfTextWidth $text
            if ($x + $width + 2 -gt $end) { break }
            $style = if ($Page.At -lt 0 -and $i -eq $desk.TabAt) { 'Selected' } elseif ($i -eq $current) { 'TabOn' } else { 'Dim' }
            Add-JfDeskText -X $x -Y 1 -Text $(if ($style -eq 'Selected') { " $text " } else { ' ' })  -Style $(if ($style -eq 'Selected') { $style } else { 'Text' })
            if ($style -ne 'Selected') { Add-JfDeskText -X ($x + 1) -Y 1 -Text $text -Style $style }
            @{ X = $x; Y = 1; Width = $width + 2; Height = 1; Tab = $i }
            $x += $width + 3
        }
    )
    Add-JfDeskText -X ($desk.Width - $name.Length - 1) -Y 1 -Text $name -Style Dim
}

function Show-JfDeskBottom {
    <#
    .SYNOPSIS
        Draws the bottom line: a message, or the keys that work here (-Choosing: in a dialog).
    #>
    param([AllowNull()][hashtable]$Page, [switch]$Choosing)
    $desk = $script:Desk
    if (-not $Page) { $Page = $desk.Page }
    $y = $desk.Height
    $text = $desk.Message
    $style = if ($desk.IsWarning) { 'Warning' } else { 'Accent' }
    if (-not $text) {
        $style = 'Dim'
        $keys = @('enter open', 'space play', '/ search', 'tab next page')
        if ($Page -and $Page.Kind -eq 'Search' -and $Page.At -eq 0) { $keys = @('type to search', 'down results', 'tab next page') }
        elseif ($Page -and $Page.Kind -eq 'Library') { $keys += 'a-z jump' }
        if (-not $Page -or $Page.Kind -ne 'Search' -or $Page.At -ne 0) { $keys += 'ctrl-w watched' }
        if ($Page -and $Page.Kind -eq 'Settings') { $keys = 'enter change', 'tab next page' }
        $keys += if ($desk.Pages.Count -le 1 -and $Page -and $Page.Kind -eq 'Home') { 'esc quit' } else { 'esc back' }
        if ($Page -and $Page.Kind -eq 'Playing') { $keys = 'ctrl-c stop', 'ctrl-q quit' }
        if ($Choosing) { $keys = 'enter choose', 'esc cancel' }
        $text = $keys -join " $($desk.Sign.Dot) "
        # In a narrow window there is no room for the explanation beside the setting.
        if ($Page -and $Page.Kind -eq 'Settings' -and -not $Choosing -and $desk.Width -lt 100 -and $Page.At -ge 0) { $text = (Get-JfDeskFocusItem $Page).Help }
    }
    $place = ''
    if ($Page -and $Page.At -ge 0) {
        $part = $Page.Parts[$Page.At]
        if ($part.Kind -in 'Grid', 'Row', 'Episodes' -and $part.Items.Count -gt 0) { $place = "$($part.Index + 1) of $($part.Items.Count)" }
    }
    $width = $desk.Width - 4 - $place.Length - 1
    Add-JfDeskText -X 1 -Y $y -Text ('  ' + (Format-JfDeskText -Text $text -Width $width)) -Style $style -Anywhere
    Add-JfDeskText -X ($width + 3) -Y $y -Text "$place$([char]27)[K" -Style Dim -Anywhere
}

function Show-JfDeskBand {
    <#
    .SYNOPSIS
        Draws one band and returns the record of what is there now.
    #>
    param(
        [Parameter(Mandatory)][hashtable]$Page,
        [Parameter(Mandatory)][object]$Band,
        [int]$Y,
        [bool]$Focused,
        [AllowEmptyCollection()][object[]]$Old,
        [System.Collections.Generic.List[string]]$Ahead
    )
    $desk = $script:Desk
    $part = $Band.Part
    $shape = Get-JfDeskShape $part
    $chosen = if ($Focused) { $part.Index } else { -1 }
    $visible = [math]::Min($Band.Height, $desk.Bottom - $Y + 1)
    $record = @{
        Y      = $Y
        # Bands of the same form can be drawn over each other. Otherwise the lines are cleared first.
        Form   = "$($part.Kind)|$($part.Picture)|$($Band.Count)|$([bool]$Band.Title)|$($Band.Height)|$(if ($part.Kind -eq 'Hero') { $Page.Id })"
        Look   = "$($part.Name)|$($Band.Start)|$chosen|$($desk.Stamp)|$visible|$($part.Text)"
        Slots  = @()
        Hits   = @()
    }
    $before = $Old | Where-Object { $_.Y -eq $Y -and $_.Form -eq $record.Form } | Select-Object -First 1
    if ($before -and $before.Look -eq $record.Look) { return $before }
    if (-not $before) { for ($line = $Y; $line -lt $Y + $visible; $line++) { Add-JfDeskText -X 1 -Y $line -Text "$([char]27)[2K" } }

    $draw = @{ Band = $Band; Y = $Y; Focused = $Focused }
    $made = switch ($part.Kind) {
        'Hero' { Show-JfDeskHero @draw -Page $Page -Shape $shape }
        'Input' { Show-JfDeskInput @draw -Page $Page }
        'Episodes' { Show-JfDeskEpisode @draw -Shape $shape }
        'Settings' { Show-JfDeskSetting @draw }
        default { Show-JfDeskCardLine @draw -Shape $shape -Chosen $chosen }
    }
    $record.Slots = @($made | Where-Object { $_.ContainsKey('Name') -and $_.Rows -gt 0 })
    $record.Hits = @($made | Where-Object { $_.ContainsKey('Width') })
    foreach ($slot in $record.Slots) {
        $same = if ($before) { $before.Slots | Where-Object { $_.X -eq $slot.X -and $_.Rows -eq $slot.Rows -and $_.Name -eq $slot.Name -and $_.Badge -eq $slot.Badge -and $_.Drawn } }
        if ($same) { $slot.Drawn = $true }
        elseif (-not $slot.Under -and -not ($slot.Name -and $desk.Loader.Has($slot.Name))) {
            Show-JfDeskHole -Slot $slot
            $slot.Drawn = -not $slot.Name   # nothing else will come
        }
    }
    if ($part.Kind -eq 'Row') {
        for ($i = $Band.Start + $Band.Count; $i -lt [math]::Min($part.Items.Count, $Band.Start + $Band.Count + 3); $i++) {
            $Ahead.Add((Get-JfDeskPicture -Item $part.Items[$i] -Kind $part.Picture -Shape $shape))
        }
    }
    $record
}

function Get-JfDeskSlot {
    <#
    .SYNOPSIS
        Describes a place for a picture. Under: something else shows while it is not there yet.
    #>
    param([int]$X, [int]$Y, [Parameter(Mandatory)][object]$Shape, [AllowEmptyString()][string]$Name, [string]$Badge = '', [string]$Title = '', [switch]$Under)
    @{
        X = $X; Y = $Y; Columns = $Shape.Columns; Rows = [math]::Min($Shape.Rows, $script:Desk.Bottom - $Y + 1); AllRows = $Shape.Rows
        Name = $Name; Badge = $Badge; Title = $Title; Under = [bool]$Under; Drawn = $false
    }
}

function Show-JfDeskHole {
    <#
    .SYNOPSIS
        Fills the place of a picture that is not there (yet) with a grey card with its name.
    #>
    param([Parameter(Mandatory)][hashtable]$Slot)
    $names = @(if ($Slot.Title) { Split-JfText -Text $Slot.Title -Width ($Slot.Columns - 2) })
    $first = [int][math]::Floor(($Slot.AllRows - $names.Count) / 2)
    for ($row = 0; $row -lt $Slot.Rows; $row++) {
        $text = if ($row -ge $first -and $row -lt $first + $names.Count) { $names[$row - $first] } else { '' }
        Add-JfDeskText -X $Slot.X -Y ($Slot.Y + $row) -Text (Format-JfDeskText -Text $text -Width $Slot.Columns -Center) -Style Hole
    }
    Show-JfDeskBadge -Slot $Slot
}

function Show-JfDeskBadge {
    <#
    .SYNOPSIS
        Writes the mark in the top right corner of a picture.
    #>
    param([Parameter(Mandatory)][hashtable]$Slot)
    if ($Slot.Badge) { Add-JfDeskText -X ($Slot.X + $Slot.Columns - $Slot.Badge.Length) -Y $Slot.Y -Text $Slot.Badge -Style Selected }
}

function Show-JfDeskFrame {
    <#
    .SYNOPSIS
        Draws the frame around the chosen picture, or removes it.
    #>
    param([int]$X, [int]$Y, [Parameter(Mandatory)][object]$Shape, [bool]$On)
    $sign = $script:Desk.Sign
    $width = $Shape.Columns
    $top, $bottom, $left, $right = if ($On) {
        ($sign.TopLeft + $sign.Top * $width + $sign.TopRight), ($sign.BottomLeft + $sign.Bottom * $width + $sign.BottomRight), $sign.Left, $sign.Right
    }
    else { (' ' * ($width + 2)), (' ' * ($width + 2)), ' ', ' ' }
    Add-JfDeskText -X ($X - 1) -Y $Y -Text $top -Style Accent
    for ($row = 1; $row -le $Shape.Rows; $row++) {
        Add-JfDeskText -X ($X - 1) -Y ($Y + $row) -Text $left -Style Accent
        Add-JfDeskText -X ($X + $width) -Y ($Y + $row) -Text $right -Style Accent
    }
    Add-JfDeskText -X ($X - 1) -Y ($Y + $Shape.Rows + 1) -Text $bottom -Style Accent
}

function Show-JfDeskCardLine {
    <#
    .SYNOPSIS
        Draws a line of pictures with captions, and returns their places.
    #>
    param([object]$Band, [object]$Shape, [int]$Y, [int]$Chosen, [bool]$Focused)
    $desk = $script:Desk
    $part = $Band.Part
    if ($Band.Title) {
        $title = $Band.Title
        Add-JfDeskText -X 4 -Y $Y -Text (Format-JfDeskText -Text $title -Width ($desk.Width - 12)) -Style $(if ($Focused) { 'Bold' } else { 'Text' })
        if ($part.Kind -eq 'Row') {
            $less = if ($Band.Start -gt 0) { $desk.Sign.Less } else { ' ' }
            $more = if ($Band.Start + $Band.Count -lt $part.Items.Count) { $desk.Sign.More } else { ' ' }
            Add-JfDeskText -X ($desk.Width - 5) -Y $Y -Text "$less $more" -Style Accent
        }
        $Y++
    }
    $gap = $Shape.Columns + 3
    $x = 4
    if ($part.Kind -eq 'Grid') { $x += [int][math]::Floor(($desk.Width - 4 - $gap * (Get-JfDeskPerBand $part)) / 2) }
    for ($i = $Band.Start; $i -lt $Band.Start + $Band.Count; $i++) {
        $item = $part.Items[$i]
        $on = $i -eq $Chosen
        $caption = @(Get-JfDeskCaption $item -InSeries:($part.Name -in 'Seasons', 'More'))
        Show-JfDeskFrame -X $x -Y $Y -Shape $Shape -On $on
        $width = $Shape.Columns + 2
        Add-JfDeskText -X $x -Y ($Y + $Shape.Rows + 2) -Text (Format-JfDeskText -Text $caption[0] -Width $Shape.Columns -Center) -Style $(if ($on) { 'Accent' } else { 'Text' })
        Add-JfDeskText -X $x -Y ($Y + $Shape.Rows + 3) -Text (Format-JfDeskText -Text $caption[1] -Width $Shape.Columns -Center) -Style Dim
        Get-JfDeskSlot -X $x -Y ($Y + 1) -Shape $Shape -Name (Get-JfDeskPicture -Item $item -Kind $part.Picture -Shape $Shape) -Badge (Get-JfDeskBadge $item) -Title $caption[0]
        @{ X = $x - 1; Y = $Y; Width = $width; Height = $Shape.Rows + 4; Part = $Band.Number; Index = $i }
        $x += $gap
    }
}

function Show-JfDeskEpisode {
    <#
    .SYNOPSIS
        Draws one episode of a season: a scene, with the title and the story beside it.
    #>
    param([object]$Band, [object]$Shape, [int]$Y, [bool]$Focused)
    $desk = $script:Desk
    $item = $Band.Part.Items[$Band.Start]
    if ($Band.Title) {
        Add-JfDeskText -X 4 -Y $Y -Text (Format-JfDeskText -Text $Band.Title -Width ($desk.Width - 6)) -Style $(if ($Focused) { 'Bold' } else { 'Text' })
        $Y++
    }
    Show-JfDeskFrame -X 4 -Y $Y -Shape $Shape -On $Focused
    $x = $Shape.Columns + 7
    $width = $desk.Width - $x - 2
    $number = Get-JfProp $item 'IndexNumber'
    $title = "$(if ($null -ne $number) { "$number. " })$(Get-JfItemTitle $item)"
    $watch = Get-JfWatchState $item
    $rating = Get-JfProp $item 'CommunityRating'
    $facts = @(
        Format-JfDuration (Get-JfProp $item 'RunTimeTicks' -Default 0)
        Get-JfDeskYear (Get-JfProp $item 'PremiereDate')
        if ($rating) { "$($desk.Sign.Star) $(([double]$rating).ToString('0.0', [cultureinfo]::InvariantCulture))" }
        if ($watch.State -eq 'InProgress') { "$(Format-JfPosition $watch.Position) of $(Format-JfPosition $watch.RunTime)" }
    ) | Where-Object { $_ }
    Add-JfDeskText -X $x -Y ($Y + 1) -Text (Format-JfDeskText -Text $title -Width $width) -Style $(if ($Focused) { 'Accent' } else { 'Bold' })
    Add-JfDeskText -X $x -Y ($Y + 2) -Text (Format-JfDeskText -Text ($facts -join " $($desk.Sign.Dot) ") -Width $width) -Style Dim
    $story = @(Get-JfDeskStory -Item $item -Width ([math]::Min(110, $width)) -Lines 3)
    for ($i = 0; $i -lt 3; $i++) { Add-JfDeskText -X $x -Y ($Y + 3 + $i) -Text (Format-JfDeskText -Text $(if ($i -lt $story.Count) { $story[$i] } else { '' }) -Width $width) }
    Get-JfDeskSlot -X 4 -Y ($Y + 1) -Shape $Shape -Name (Get-JfDeskPicture -Item $item -Kind Still -Shape $Shape) -Badge (Get-JfDeskBadge $item)
    @{ X = 3; Y = $Y; Width = $desk.Width - 4; Height = $Shape.Rows + 2; Part = $Band.Number; Index = $Band.Start }
}

function Show-JfDeskSetting {
    <#
    .SYNOPSIS
        Draws one setting: its name, its value and, with enough room, what it does.
    #>
    param([object]$Band, [int]$Y, [bool]$Focused)
    $desk = $script:Desk
    if ($Band.Title) {
        Add-JfDeskText -X 4 -Y $Y -Text (Format-JfDeskText -Text $Band.Title -Width ($desk.Width - 6)) -Style $(if ($Focused) { 'Bold' } else { 'Text' })
        $Y++
    }
    $setting = $Band.Part.Items[$Band.Start]
    $name = "  $(Format-JfDeskText -Text $setting.Text -Width 25)"
    $value = "$(Format-JfDeskText -Text (Get-JfSettingText $setting) -Width 28)  "
    if ($desk.Width -lt 100) { $value = "$(Format-JfDeskText -Text (Get-JfSettingText $setting) -Width ($desk.Width - 36))  " }
    Add-JfDeskText -X 4 -Y $Y -Text $name -Style $(if ($Focused) { 'Selected' } else { 'Text' })
    Add-JfDeskText -X 31 -Y $Y -Text $value -Style $(if ($Focused) { 'Selected' } else { 'Bold' })
    if ($desk.Width -ge 100) { Add-JfDeskText -X 63 -Y $Y -Text (Format-JfDeskText -Text $setting.Help -Width ($desk.Width - 64)) -Style Dim }
    @{ X = 4; Y = $Y; Width = $desk.Width - 6; Height = 1; Part = $Band.Number; Index = $Band.Start }
}

function Get-JfDeskStory {
    <#
    .SYNOPSIS
        Returns an item's description in at most -Lines lines.
    #>
    param([Parameter(Mandatory)][object]$Item, [int]$Width, [int]$Lines)
    $text = ConvertTo-JfPlainText ((Get-JfProp $Item 'Overview' -Default '') -replace '<[^>]+>', ' ')
    if (-not $text -or $Lines -lt 1) { return }
    if (Test-JfSpoiler $Item) { $text = $script:HiddenStory }
    $all = @(Split-JfText -Text $text -Width $Width)
    if ($all.Count -le $Lines) { return $all }
    $all | Select-Object -First ($Lines - 1)
    Format-JfDeskText -Text ($all[($Lines - 1)..($Lines)] -join ' ').PadRight($Width + 1) -Width $Width
}

function Get-JfDeskCredit {
    <#
    .SYNOPSIS
        Returns lines such as 'Director  Sam Mendes' for a detail page.
    #>
    param([Parameter(Mandatory)][object]$Item)
    $people = @((Get-JfProp $Item 'People' -Default @()) | Where-Object { $_ })
    foreach ($job in @{ Type = 'Director'; Text = 'Director' }, @{ Type = 'Writer'; Text = 'Writer  ' }, @{ Type = 'Actor'; Text = 'Starring' }) {
        $names = @($people | Where-Object { (Get-JfProp $_ 'Type') -eq $job.Type } | ForEach-Object { ConvertTo-JfPlainText $_.Name } | Select-Object -Unique -First 5)
        if ($names.Count -gt 0) { "$($job.Text)  $($names -join ', ')" }
    }
}

function Get-JfDeskButton {
    <#
    .SYNOPSIS
        Returns the buttons of a detail page.
    #>
    param([Parameter(Mandatory)][hashtable]$Page)
    if ($Page.Kind -ne 'Details') { return }
    $sign = $script:Desk.Sign
    $watch = Get-JfWatchState $Page.Item
    if ((Get-JfProp $Page.Item 'Type') -in 'Series', 'Season') {
        $code = if ($Page.Next) { Get-JfEpisodeCode $Page.Next } else { '' }
        [pscustomobject]@{ Do = 'Play'; Text = "$($sign.Play) Play $code".Trim() }
    }
    elseif ($watch.State -eq 'InProgress') {
        [pscustomobject]@{ Do = 'Play'; Text = "$($sign.Play) Resume from $(Format-JfPosition $watch.Position)" }
        [pscustomobject]@{ Do = 'Start'; Text = "$($sign.Again) From the start" }
    }
    else { [pscustomobject]@{ Do = 'Play'; Text = "$($sign.Play) Play" } }
    [pscustomobject]@{ Do = 'Watched'; Text = "$($sign.Check) $(if ($watch.State -eq 'Watched') { 'Mark unwatched' } else { 'Mark watched' })" }
}

function Show-JfDeskHero {
    <#
    .SYNOPSIS
        Draws the top of a detail page: poster, facts, buttons and story, and the backdrop.
    #>
    param([hashtable]$Page, [object]$Band, [object]$Shape, [int]$Y, [bool]$Focused)
    $desk = $script:Desk
    $item = $Page.Item
    $wide = $desk.Size.Backdrop
    $backdrop = Get-JfDeskPicture -Item $item -Kind Backdrop -Shape $wide
    $x = $Shape.Columns + 8
    $width = $desk.Width - $x - 2
    if ($backdrop) { $width -= $wide.Columns }
    $lines = [System.Collections.Generic.List[object]]::new()
    $isEpisode = (Get-JfProp $item 'Type') -eq 'Episode'
    if ($isEpisode -or (Get-JfProp $item 'Type') -eq 'Season') {
        $lines.Add(@('Accent', (ConvertTo-JfPlainText (Get-JfProp $item 'SeriesName' -Default ''))))
    }
    $title = if ($isEpisode) { "$(Get-JfEpisodeCode $item)  $(Get-JfItemTitle $item)" } elseif ((Get-JfProp $item 'Type') -eq 'Season') { Get-JfItemTitle $item } else { ConvertTo-JfPlainText (Get-JfProp $item 'Name' -Default '') }
    foreach ($part in (@(Split-JfText -Text $title -Width $width) | Select-Object -First 2)) { $lines.Add(@('Bold', $part)) }
    foreach ($part in (@(Get-JfDeskFact -Item $item -Width $width) | Select-Object -First 2)) { $lines.Add(@('Text', $part)) }
    $genres = (Get-JfProp $item 'Genres' -Default @()) -join ', '
    if ($genres) { $lines.Add(@('Dim', (ConvertTo-JfPlainText $genres))) }
    $lines.Add(@('Text', ''))
    if ($Page.Kind -eq 'Playing') {
        $lines.Add(@('Accent', "$($desk.Sign.Play) Now playing in mpv"))
        $lines.Add(@('Dim', 'q in mpv or ctrl-c here stops it'))
        $lines.Add(@('Text', ''))
    }
    $buttonLine = $lines.Count
    $buttons = @(Get-JfDeskButton $Page)
    $Band.Part.Items = $buttons
    if ($buttons.Count -gt 0) {
        $Band.Part.Index = [math]::Min($Band.Part.Index, $buttons.Count - 1)
        $lines.Add(@('Text', ''))
        $lines.Add(@('Text', ''))
    }
    foreach ($line in @(Get-JfDeskStory -Item $item -Width ([math]::Min(100, $width)) -Lines ($Shape.Rows - $lines.Count))) { $lines.Add(@('Text', $line)) }
    $credits = @(Get-JfDeskCredit -Item $item)
    if ($credits.Count -gt 0 -and $lines.Count + 1 + $credits.Count -le $Shape.Rows) {
        $lines.Add(@('Text', ''))
        foreach ($line in $credits) { $lines.Add(@('Dim', $line)) }
    }
    for ($i = 0; $i -lt $Shape.Rows; $i++) {
        $style, $text = if ($i -lt $lines.Count) { $lines[$i] } else { 'Text', '' }
        Add-JfDeskText -X $x -Y ($Y + $i) -Text (Format-JfDeskText -Text $text -Width $width) -Style $style
    }
    $at = $x
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        $text = "  $($buttons[$i].Text)  "
        if ($at + $text.Length -gt $x + $width) { break }
        Add-JfDeskText -X $at -Y ($Y + $buttonLine) -Text $text -Style $(if ($Focused -and $i -eq $Band.Part.Index) { 'Selected' } else { 'Button' })
        @{ X = $at; Y = $Y + $buttonLine; Width = $text.Length; Height = 1; Part = $Band.Number; Index = $i }
        $at += $text.Length + 1
    }
    Get-JfDeskSlot -X 4 -Y $Y -Shape $Shape -Name (Get-JfDeskPicture -Item $item -Kind Poster -Shape $Shape) -Title (ConvertTo-JfPlainText (Get-JfProp $item 'Name' -Default ''))
    if ($backdrop) { Get-JfDeskSlot -X ($desk.Width - $wide.Columns + 1) -Y $Y -Shape $wide -Name $backdrop -Under }
}

function Show-JfDeskInput {
    <#
    .SYNOPSIS
        Draws the search box.
    #>
    param([hashtable]$Page, [object]$Band, [int]$Y, [bool]$Focused)
    $desk = $script:Desk
    $width = [math]::Min(70, $desk.Width - 8)
    $text = $Band.Part.Text
    while ((Get-JfTextWidth $text) -gt $width - 4) { $text = $text.Substring(1) }   # show the end of long texts
    $shown = if ($text) { $text } elseif (-not $Focused) { 'Search' } else { '' }
    if ($Focused) { $shown += $desk.Sign.Cursor }
    Add-JfDeskText -X 4 -Y $Y -Text (Format-JfDeskText -Text "  $shown" -Width $width) -Style $(if ($Focused) { 'BoxBold' } else { 'Box' })
    $note = if ($Page.Note) { $Page.Note } else { '' }
    Add-JfDeskText -X 4 -Y ($Y + 1) -Text (Format-JfDeskText -Text $note -Width ($desk.Width - 6)) -Style Dim
    @{ X = 4; Y = $Y; Width = $width; Height = 1; Part = $Band.Number; Index = 0 }
}

function Sync-JfDeskImage {
    <#
    .SYNOPSIS
        Draws pictures that have finished loading, for about -Milliseconds, so that keys keep
        working in between. Returns whether any was drawn.
    #>
    param([int]$Milliseconds)
    $desk = $script:Desk
    $e = [char]27
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $any = $false
    foreach ($record in $desk.Records) {
        foreach ($slot in $record.Slots) {
            if ($slot.Drawn -or -not $slot.Name) { continue }
            $sixel = $desk.Loader.Get($slot.Name)
            if (-not $sixel) { continue }
            if ($slot.Rows -lt $slot.AllRows) {
                $sixel = $desk.Paint::Clip($sixel, $slot.Rows * $desk.Cell.CellHeight)
            }
            $desk.Console::Write("$e[?2026h$e[$($slot.Y);$($slot.X)H")
            $desk.Console::Write($sixel)
            Show-JfDeskBadge -Slot $slot
            $desk.Console::Write("$($desk.Out)$e[?2026l")
            $null = $desk.Out.Clear()
            $slot.Drawn = $true
            $any = $true
            if ($clock.ElapsedMilliseconds -ge $Milliseconds) { return $true }
        }
    }
    $any
}

function Show-JfDeskDialog {
    <#
    .SYNOPSIS
        Asks a question in a small window on top of the page. Returns the number of the answer, or
        -1 for Esc. With -Seconds the first answer is chosen by itself after that time.
    #>
    param([string]$Title, [string[]]$Option, [int]$Index = 0, [int]$Seconds = 0)
    $desk = $script:Desk
    $longest = (@($Option) + $Title | ForEach-Object { Get-JfTextWidth $_ } | Measure-Object -Maximum).Maximum
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $offset = 0
    $drawn = ''
    $desk.ByItself = $false
    try {
        while ($true) {
            $left = if ($Seconds -gt 0) { [math]::Max(0, $Seconds - [int][math]::Floor($clock.Elapsed.TotalSeconds)) } else { -1 }
            if ($left -eq 0) {
                $desk.ByItself = $true
                return 0
            }
            if ((Sync-JfDeskWindow) -and $desk.Page) {
                Show-JfDeskPage -Page $desk.Page
                $drawn = ''
            }
            $width = [int][math]::Max(12, [math]::Min($desk.Width - 8, [math]::Max(36, $longest + 8)))
            $rows = [math]::Max(1, [math]::Min($Option.Count, $desk.Height - 10))
            $x = [math]::Max(1, [int][math]::Floor(($desk.Width - $width) / 2))
            $y = [math]::Max(2, [int][math]::Floor(($desk.Height - $rows - 5) / 2))
            $offset = Get-JfDeskOffset -Index $Index -Offset $offset -Visible $rows -Count $Option.Count
            if ($drawn -ne "$Index|$left") {
                $drawn = "$Index|$left"
                $note = if ($left -gt 0) { "starts in $left$($desk.Sign.Ellipsis)" } else { '' }
                $blank = ' ' * $width
                Add-JfDeskText -X $x -Y $y -Text $blank -Style Box
                Add-JfDeskText -X $x -Y ($y + 1) -Text ('   ' + (Format-JfDeskText -Text $Title -Width ($width - 6)) + '   ') -Style BoxBold
                Add-JfDeskText -X $x -Y ($y + 2) -Text ('   ' + (Format-JfDeskText -Text $note -Width ($width - 6)) + '   ') -Style Box
                for ($i = 0; $i -lt $rows; $i++) {
                    $on = $i + $offset -eq $Index
                    Add-JfDeskText -X $x -Y ($y + 3 + $i) -Text '  ' -Style Box
                    Add-JfDeskText -X ($x + 2) -Y ($y + 3 + $i) -Text (' ' + (Format-JfDeskText -Text $Option[$i + $offset] -Width ($width - 6)) + ' ') -Style $(if ($on) { 'Selected' } else { 'Box' })
                    Add-JfDeskText -X ($x + $width - 2) -Y ($y + 3 + $i) -Text '  ' -Style Box
                }
                Add-JfDeskText -X $x -Y ($y + 3 + $rows) -Text $blank -Style Box
                Show-JfDeskBottom -Choosing
                Write-JfDeskOutput
            }
            $key = $desk.Console::Read()
            if ($null -eq $key) {
                [System.Threading.Thread]::Sleep(20)
                continue
            }
            $Seconds = 0   # any key stops the countdown
            if ($key.Kind -eq 'Click') {
                $row = $key.Y - $y - 3
                if ($row -ge 0 -and $row -lt $rows -and $key.X -ge $x -and $key.X -lt $x + $width) { return $row + $offset }
                if ($row -lt -3 -or $row -gt $rows -or $key.X -lt $x -or $key.X -ge $x + $width) { return -1 }
            }
            elseif ($key.Kind -eq 'Up' -or $key.Key -eq 'UpArrow') { $Index = [math]::Max(0, $Index - 1) }
            elseif ($key.Kind -eq 'Down' -or $key.Key -eq 'DownArrow') { $Index = [math]::Min($Option.Count - 1, $Index + 1) }
            elseif ($key.Key -in 'Enter', 'Spacebar') { return $Index }
            elseif ($key.Control -and $key.Key -eq 'Q') {
                $desk.Quit = $true
                return -1
            }
            elseif ($key.Key -in 'Escape', 'Backspace' -or ($key.Control -and $key.Key -eq 'C')) { return -1 }
        }
    }
    finally { $desk.Dirty = 'Clear' }
}

function Show-JfDeskPrompt {
    <#
    .SYNOPSIS
        Asks for a text in a small window on top of the page. Returns it, or $null for Esc.
    #>
    param([string]$Title, [AllowEmptyString()][string]$Text, [string]$Note, [switch]$Warning)
    $desk = $script:Desk
    $isNew = $true
    try {
        while ($true) {
            if ((Sync-JfDeskWindow) -and $desk.Page) {
                Show-JfDeskPage -Page $desk.Page
                $isNew = $true
            }
            if ($isNew) {
                $isNew = $false
                $width = [math]::Max(20, [math]::Min($desk.Width - 8, 84))
                $x = [math]::Max(1, [int][math]::Floor(($desk.Width - $width) / 2))
                $y = [math]::Max(2, [int][math]::Floor(($desk.Height - 7) / 2))
                $shown = $Text
                while ((Get-JfTextWidth $shown) -gt $width - 9) { $shown = $shown.Substring(1) }   # show the end of long texts
                foreach ($row in 0, 2, 5) { Add-JfDeskText -X $x -Y ($y + $row) -Text (' ' * $width) -Style Box }
                Add-JfDeskText -X $x -Y ($y + 1) -Text ('   ' + (Format-JfDeskText -Text $Title -Width ($width - 6)) + '   ') -Style BoxBold
                Add-JfDeskText -X $x -Y ($y + 3) -Text '   ' -Style Box
                Add-JfDeskText -X ($x + 3) -Y ($y + 3) -Text (Format-JfDeskText -Text " $shown$($desk.Sign.Cursor)" -Width ($width - 6)) -Style Hole
                Add-JfDeskText -X ($x + $width - 3) -Y ($y + 3) -Text '   ' -Style Box
                Add-JfDeskText -X $x -Y ($y + 4) -Text ('   ' + (Format-JfDeskText -Text $Note -Width ($width - 6)) + '   ') -Style $(if ($Warning) { 'BoxBold' } else { 'Box' })
                Show-JfDeskBottom -Choosing
                Write-JfDeskOutput
            }
            $key = $desk.Console::Read()
            if ($null -eq $key) {
                [System.Threading.Thread]::Sleep(15)
                continue
            }
            if ($key.Kind -ne 'Key') { continue }
            if ($key.Control) {
                if ($key.Key -eq 'Q') { $desk.Quit = $true }
                if ($key.Key -in 'C', 'Q') { return $null }
                if ($key.Key -ne 'Backspace') { continue }
                $Text = ''
            }
            elseif ($key.Key -eq 'Enter') { return $Text }
            elseif ($key.Key -eq 'Escape') { return $null }
            elseif ($key.Key -eq 'Backspace') { if ($Text) { $Text = $Text.Substring(0, $Text.Length - 1) } }
            elseif (-not $key.Alt -and -not [char]::IsControl($key.Char)) { $Text += $key.Char }
            else { continue }
            $isNew = $true
        }
    }
    finally { $desk.Dirty = 'Clear' }
}

#endregion

#region Pages ------------------------------------------------------------------------------------

function Get-JfDeskPage {
    <#
    .SYNOPSIS
        Creates a page. Load holds the steps that still have to fetch something; the page is drawn
        between them.
    #>
    param([Parameter(Mandatory)][string]$Kind, [string]$Id = [guid]::NewGuid().ToString('N'), [AllowEmptyCollection()][hashtable[]]$Part = @(), [AllowNull()][object]$Item)
    @{
        Kind = $Kind; Id = $Id; Parts = $Part; At = 0; Top = 0; Item = $Item; Next = $null; Note = ''; Due = $null; Stale = $false; Later = $false; Fresh = @(); Found = 0
        Load = [System.Collections.Generic.Queue[scriptblock]]::new()
    }
}

function Get-JfDeskPartByName {
    <#
    .SYNOPSIS
        Returns a part of a page.
    #>
    param([Parameter(Mandatory)][hashtable]$Page, [Parameter(Mandatory)][string]$Name)
    $Page.Parts | Where-Object { $_.Name -eq $Name } | Select-Object -First 1
}

function Sync-JfDeskPart {
    <#
    .SYNOPSIS
        Gives a part new items, keeping the focus on the same item where possible.
    #>
    param([Parameter(Mandatory)][hashtable]$Page, [Parameter(Mandatory)][string]$Name, [AllowNull()][AllowEmptyCollection()][object[]]$Items)
    $part = Get-JfDeskPartByName -Page $Page -Name $Name
    $id = if ($part.Items.Count -gt 0) { Get-JfProp $part.Items[$part.Index] 'Id' } else { $null }
    $part.Items = @($Items | Where-Object { $_ })
    $part.Index = [math]::Max(0, [math]::Min($part.Index, $part.Items.Count - 1))
    if ($id) { for ($i = 0; $i -lt $part.Items.Count; $i++) { if ((Get-JfProp $part.Items[$i] 'Id') -eq $id) { $part.Index = $i; break } } }
    # The focus cannot stay on a part that is now empty.
    if ($Page.At -ge 0 -and -not (Test-JfDeskPart $Page.Parts[$Page.At])) {
        $near = Get-JfDeskNearPart -Page $Page -From $Page.At -Step 1
        if ($near -lt 0) { $near = Get-JfDeskNearPart -Page $Page -From $Page.At -Step -1 }
        $Page.At = [math]::Max(0, $near)
    }
    $script:Desk.Stamp++
    $script:Desk.Dirty = if ($script:Desk.Dirty -eq 'Clear') { 'Clear' } else { 'Draw' }
}

function Get-JfDeskHomePage {
    <#
    .SYNOPSIS
        The home page: libraries, continue watching, next up, and what is new in each library.
    #>
    $parts = @(
        Get-JfDeskPart -Name 'Media' -Kind Row -Title 'My Media' -Picture Wide -Items $script:Desk.Libraries
        Get-JfDeskPart -Name 'Continue' -Kind Row -Title 'Continue Watching' -Picture Wide
        Get-JfDeskPart -Name 'NextUp' -Kind Row -Title 'Next Up' -Picture Wide
        foreach ($library in $script:Desk.Libraries) {
            Get-JfDeskPart -Name "Latest-$($library.Id)" -Kind Row -Title "Recently Added in $(ConvertTo-JfPlainText $library.Name)"
        }
    )
    $page = Get-JfDeskPage -Kind 'Home' -Id 'Home' -Part $parts
    Add-JfDeskHomeLoad -Page $page
    $page
}

function Add-JfDeskHomeLoad {
    <#
    .SYNOPSIS
        Has the lists on the home page loaded (again).
    #>
    param([Parameter(Mandatory)][hashtable]$Page)
    $Page.Load.Clear()
    $Page.Load.Enqueue({ param($Page) Sync-JfDeskPart -Page $Page -Name 'Continue' -Items @(Get-JfFeed -Kind Continue) })
    $Page.Load.Enqueue({ param($Page) Sync-JfDeskPart -Page $Page -Name 'NextUp' -Items @(Get-JfFeed -Kind NextUp) })
    foreach ($library in $script:Desk.Libraries) {
        $Page.Load.Enqueue({
                param($Page)
                # One step per library: the first whose list was not loaded in this round.
                $library = $script:Desk.Libraries | Where-Object { $_.Id -notin $Page.Fresh } | Select-Object -First 1
                $Page.Fresh += $library.Id
                Sync-JfDeskPart -Page $Page -Name "Latest-$($library.Id)" -Items @(Get-JfDeskLatest -Library $library)
            })
    }
    $Page.Fresh = @()
}

function Get-JfDeskLibraryPage {
    <#
    .SYNOPSIS
        A wall with everything in one library.
    #>
    param([Parameter(Mandatory)][object]$Library)
    $page = Get-JfDeskPage -Kind 'Library' -Id "Library-$($Library.Id)" -Item $Library -Part @(
        Get-JfDeskPart -Name 'All' -Kind Grid -Title (ConvertTo-JfPlainText $Library.Name)
    )
    $page.Load.Enqueue({
            param($Page)
            $items = @(Get-JfLibraryItem -Library $Page.Item)
            $Page.Parts[0].Title = "$(ConvertTo-JfPlainText $Page.Item.Name)  $($script:Desk.Sign.Dot)  $($items.Count)"
            Sync-JfDeskPart -Page $Page -Name 'All' -Items $items
            Show-JfStatus
        })
    $page
}

function Get-JfDeskSearchPage {
    <#
    .SYNOPSIS
        The search page: results appear while typing.
    #>
    Get-JfDeskPage -Kind 'Search' -Id 'Search' -Part @(
        Get-JfDeskPart -Name 'Input' -Kind Input
        Get-JfDeskPart -Name 'Movies' -Kind Row -Title 'Movies'
        Get-JfDeskPart -Name 'Shows' -Kind Row -Title 'Shows'
        Get-JfDeskPart -Name 'Episodes' -Kind Row -Title 'Episodes' -Picture Still
    )
}

function Get-JfDeskSettingPage {
    <#
    .SYNOPSIS
        The settings, in groups.
    #>
    $settings = @(Get-JfSettingList -For Desktop)
    Get-JfDeskPage -Kind 'Settings' -Id 'Settings' -Part @(
        # Not Group-Object, which would sort the groups by name.
        foreach ($group in $settings.Group | Select-Object -Unique) {
            Get-JfDeskPart -Name $group -Kind Settings -Title $group -Items @($settings | Where-Object { $_.Group -eq $group })
        }
    )
}

function Add-JfDeskSearchLoad {
    <#
    .SYNOPSIS
        Has the results for the current search text loaded.
    #>
    param([Parameter(Mandatory)][hashtable]$Page)
    $Page.Due = $null
    $Page.Load.Clear()
    $Page.Load.Enqueue({
            param($Page)
            $term = $Page.Parts[0].Text.Trim()
            $found = @(if ($term) { Get-JfSearchResult -Term $term })
            Sync-JfDeskPart -Page $Page -Name 'Movies' -Items @($found | Where-Object { (Get-JfProp $_ 'Type') -eq 'Movie' })
            Sync-JfDeskPart -Page $Page -Name 'Shows' -Items @($found | Where-Object { (Get-JfProp $_ 'Type') -eq 'Series' })
            $Page.Found = $found.Count
        })
    $Page.Load.Enqueue({
            param($Page)
            $term = $Page.Parts[0].Text.Trim()
            $query = @{ userId = $script:Jf.UserId; includeItemTypes = 'Episode'; recursive = $true; limit = 20; searchTerm = $term; fields = 'Overview' } + (Get-JfImageQuery)
            $found = @(if ($term) { (Invoke-JfApi -Path '/Items' -Query $query).Items })
            Sync-JfDeskPart -Page $Page -Name 'Episodes' -Items $found
            $Page.Note = if ($term -and $Page.Found + @($found | Where-Object { $_ }).Count -eq 0) { "Nothing found for '$term'." } else { '' }
        })
}

function Get-JfDeskDetailPage {
    <#
    .SYNOPSIS
        The page of a movie, series, season or episode.
    #>
    param([Parameter(Mandatory)][object]$Item)
    $type = Get-JfProp $Item 'Type'
    $parts = @(
        Get-JfDeskPart -Name 'Hero' -Kind Hero
        if ($type -eq 'Series') { Get-JfDeskPart -Name 'Seasons' -Kind Row -Title 'Seasons' }
        if ($type -in 'Series', 'Season') { Get-JfDeskPart -Name 'Episodes' -Kind Episodes -Title 'Episodes' -Picture Still }
        if ($type -eq 'Episode') { Get-JfDeskPart -Name 'More' -Kind Row -Title 'More from this season' -Picture Still }
        if ($type -in 'Series', 'Movie') { Get-JfDeskPart -Name 'Similar' -Kind Row -Title 'More Like This' }
    )
    $page = Get-JfDeskPage -Kind 'Details' -Id "Details-$($Item.Id)" -Item $Item -Part $parts
    Add-JfDeskDetailLoad -Page $page
    $page
}

function Add-JfDeskDetailLoad {
    <#
    .SYNOPSIS
        Has the rest of a detail page loaded (again).
    #>
    param([Parameter(Mandatory)][hashtable]$Page)
    $Page.Load.Clear()
    $type = Get-JfProp $Page.Item 'Type'
    $Page.Load.Enqueue({
            param($Page)
            $full = Get-JfItem -Id $Page.Item.Id
            if (Get-JfProp $Page.Item 'Rewatching' -Default $false) { $full | Add-Member -NotePropertyName Rewatching -NotePropertyValue $true }
            $Page.Item = $full
            $script:Desk.Stamp++
        })
    if ($type -eq 'Series') {
        $Page.Load.Enqueue({
                param($Page)
                $seasons = @(Get-JfSeason -SeriesId $Page.Item.Id)
                if ($seasons.Count -gt 1) {
                    $part = Get-JfDeskPartByName -Page $Page -Name 'Seasons'
                    if ($part.Items.Count -eq 0) { $part.Index = Get-JfStartIndex $seasons }
                    Sync-JfDeskPart -Page $Page -Name 'Seasons' -Items $seasons
                }
                else { Sync-JfDeskPart -Page $Page -Name 'Episodes' -Items @(Get-JfEpisode -SeriesId $Page.Item.Id) }
            })
        $Page.Load.Enqueue({ param($Page) $Page.Next = Get-JfDeskNext -Item $Page.Item; $script:Desk.Stamp++ })
    }
    elseif ($type -eq 'Season') {
        $Page.Load.Enqueue({
                param($Page)
                $episodes = @(Get-JfEpisode -SeriesId $Page.Item.SeriesId -SeasonId $Page.Item.Id)
                $Page.Next = if ($episodes.Count -gt 0) { $episodes[(Get-JfStartIndex $episodes)] } else { $null }
                $part = Get-JfDeskPartByName -Page $Page -Name 'Episodes'
                if ($part.Items.Count -eq 0) { $part.Index = Get-JfStartIndex $episodes }
                Sync-JfDeskPart -Page $Page -Name 'Episodes' -Items $episodes
            })
    }
    elseif ($type -eq 'Episode') {
        $Page.Load.Enqueue({
                param($Page)
                $seasonId = Get-JfProp $Page.Item 'SeasonId' -Default ''
                if (-not $seasonId) { return }
                $episodes = @(Get-JfEpisode -SeriesId $Page.Item.SeriesId -SeasonId $seasonId)
                $part = Get-JfDeskPartByName -Page $Page -Name 'More'
                if ($part.Items.Count -eq 0) { for ($i = 0; $i -lt $episodes.Count; $i++) { if ($episodes[$i].Id -eq $Page.Item.Id) { $part.Index = $i } } }
                Sync-JfDeskPart -Page $Page -Name 'More' -Items $episodes
            })
    }
    if ($type -in 'Series', 'Movie') {
        $Page.Load.Enqueue({ param($Page) Sync-JfDeskPart -Page $Page -Name 'Similar' -Items @(Get-JfDeskSimilar -Item $Page.Item) })
    }
}

function Open-JfDeskTab {
    <#
    .SYNOPSIS
        Shows the page behind a tab: home, a library or search. It is still as it was left.
    #>
    param([int]$Index)
    $desk = $script:Desk
    $tab = $desk.Tabs[$Index]
    if (-not $desk.Roots.ContainsKey($tab.Id)) {
        $desk.Roots[$tab.Id] = switch ($tab.Kind) {
            'Home' { Get-JfDeskHomePage }
            'Search' { Get-JfDeskSearchPage }
            'Settings' { Get-JfDeskSettingPage }
            'Library' { Get-JfDeskLibraryPage -Library $tab.Library }
        }
    }
    $page = $desk.Roots[$tab.Id]
    if ($page.At -lt 0) { $page.At = [math]::Max(0, (Get-JfDeskNearPart -Page $page -From -1 -Step 1)) }
    $desk.Pages.Clear()
    $desk.Pages.Add($page)
    if ($page.Later) { $page.Stale = $true }
    $desk.Dirty = 'Draw'
}

function Get-JfDeskTabIndex {
    <#
    .SYNOPSIS
        Returns the number of the tab the shown page belongs to.
    #>
    $desk = $script:Desk
    if ($desk.Pages.Count -eq 0) { return 0 }
    for ($i = 0; $i -lt $desk.Tabs.Count; $i++) { if ($desk.Tabs[$i].Id -eq $desk.Pages[0].Id) { return $i } }
    0
}

function Open-JfDeskItem {
    <#
    .SYNOPSIS
        Opens what was chosen: a library, or the page of a movie, series, season or episode.
    #>
    param([Parameter(Mandatory)][object]$Item)
    $desk = $script:Desk
    for ($i = 0; $i -lt $desk.Tabs.Count; $i++) {
        if ($desk.Tabs[$i].Kind -eq 'Library' -and $desk.Tabs[$i].Library.Id -eq $Item.Id) {
            Open-JfDeskTab -Index $i
            return
        }
    }
    if ($desk.Pages[-1].Id -eq "Details-$($Item.Id)") { return }   # already there
    $desk.Pages.Add((Get-JfDeskDetailPage -Item $Item))
    $desk.Dirty = 'Draw'
}

function Close-JfDeskPage {
    <#
    .SYNOPSIS
        Goes back one page. From a library or search that is home, and from home it quits.
    #>
    $desk = $script:Desk
    if ($desk.Pages.Count -gt 1) {
        $desk.Pages.RemoveAt($desk.Pages.Count - 1)
        if ($desk.Pages[-1].Later) { $desk.Pages[-1].Stale = $true }
        $desk.Dirty = 'Draw'
    }
    elseif ($desk.Pages[0].Kind -ne 'Home') { Open-JfDeskTab -Index 0 }
    else { $desk.Quit = $true }
}

#endregion

#region Actions ----------------------------------------------------------------------------------

function Sync-JfDeskWatched {
    <#
    .SYNOPSIS
        Refreshes the watched state of an item, its season and series on every page.
    .DESCRIPTION
        The home page is loaded again, but with -Keep not while it is on the screen. Jellyfin leaves
        watched titles out of its lists, so the next title would move to the place of the focus, and
        pressing Ctrl+W again to undo the mark would mark that one instead.
    #>
    param([Parameter(Mandatory)][object]$Item, [switch]$Keep)
    $desk = $script:Desk
    $pages = @($desk.Pages) + @($desk.Roots.Values)
    $all = @(
        foreach ($page in $pages) {
            if ($page.Item) { $page.Item }
            if ($page.Next) { $page.Next }
            foreach ($part in $page.Parts) { if ($part.Kind -ne 'Hero') { $part.Items } }
        }
    )
    # jf refreshes the lists of its own menus, so hand it one with everything that is open here.
    $script:Jf.Nav.Clear()
    $script:Jf.Nav.Push(@{ Name = 'Desk'; Items = $all })
    try { Update-JfScreenItem -Item $Item }
    finally { $script:Jf.Nav.Clear() }
    foreach ($page in $pages) {
        if ($page.Kind -eq 'Home') {
            if ($Keep -and $page.Id -eq $desk.Pages[-1].Id) { $page.Later = $true } else { $page.Stale = $true }
        }
        if ($page.Kind -eq 'Details' -and (Get-JfProp $page.Item 'Type') -in 'Series', 'Season') { $page.Stale = $true }
    }
    $desk.Stamp++
    $desk.Dirty = if ($desk.Dirty -eq 'Clear') { 'Clear' } else { 'Draw' }
}

function Switch-JfDeskWatched {
    <#
    .SYNOPSIS
        Marks an item watched or unwatched. For a whole series or season it asks first.
    #>
    param([AllowNull()][object]$Item)
    if (-not $Item -or (Get-JfProp $Item 'Type') -notin 'Movie', 'Episode', 'Video', 'Series', 'Season') { return }
    if ($script:Jf.Run.NoSync) {
        Show-JfWarning 'Nothing was changed on the server, because of -NoSync.'
        return
    }
    $mark = if (Get-JfProp $Item 'UserData.Played' -Default $false) { 'unwatched' } else { 'watched' }
    if ((Get-JfProp $Item 'Type') -in 'Series', 'Season') {
        $answer = Show-JfDeskDialog -Title "Mark all of $(Get-JfItemTitle $Item) $mark`?" -Option "Yes, mark it $mark", 'Cancel' -Index 1
        if ($answer -ne 0) { return }
    }
    $method = if ($mark -eq 'watched') { 'POST' } else { 'DELETE' }
    $null = Invoke-JfApi -Method $method -Path "/UserPlayedItems/$($Item.Id)" -Query @{ userId = $script:Jf.UserId }
    Sync-JfDeskWatched -Item $Item -Keep
    Show-JfSuccess "$(Get-JfItemTitle $Item) is marked $mark."
}

function Invoke-JfDeskPlay {
    <#
    .SYNOPSIS
        Plays an item, or the next episode of a series or season, and what follows it.
    #>
    param([AllowNull()][object]$Item, [switch]$FromStart, [switch]$Resume)
    $desk = $script:Desk
    $inRow = 0
    if (-not $Item) { return }
    if ((Get-JfProp $Item 'Type') -in 'Series', 'Season') { $Item = Get-JfDeskNext -Item $Item }
    if (-not $Item -or (Get-JfProp $Item 'Type') -notin 'Movie', 'Episode', 'Video') { return }
    while ($Item) {
        Show-JfDeskMessage "Starting $(Get-JfShortTitle $Item)$($desk.Sign.Ellipsis)"
        $rewatching = Get-JfProp $Item 'Rewatching' -Default $false
        $full = Get-JfItem -Id $Item.Id
        if ($rewatching) { $full | Add-Member -NotePropertyName Rewatching -NotePropertyValue $true -Force }
        $watch = Get-JfWatchState $full
        $start = if ($Resume -and $watch.State -eq 'InProgress') { $watch.Position } else { Read-JfStartPosition -Item $full -FromStart:$FromStart }
        if ($null -eq $start) {
            Show-JfDeskMessage
            return
        }
        $playback = Get-JfPlaybackInfo -Item $full
        if (-not $playback) { return }
        $page = Get-JfDeskPage -Kind 'Playing' -Item $full -Part @(Get-JfDeskPart -Name 'Hero' -Kind Hero)
        Show-JfDeskPage -Page $page
        try { $result = Invoke-JfPlayer -Item $full -Playback $playback -StartTicks $start }
        finally {
            $desk.Console::Start()   # the player changed how keys are read
            $desk.Dirty = 'Clear'
        }
        if ($result.Played -and -not $desk.IsWarning) { Show-JfDeskMessage }
        if ($desk.Quit) { return }
        if ($result.Played -and -not $script:Jf.Run.NoSync) { Sync-JfDeskWatched -Item $full }
        $next = if ($result.Finished) { (Get-JfAround -Item $full).Next } else { $null }
        if (-not $next) { return }
        $inRow++
        $title = "Next: $(Get-JfShortTitle $next)"
        $autoplay = $script:Jf.Config.AutoplayNext
        if ($autoplay -and (Test-JfStillWatching -InRow $inRow)) {
            $autoplay = $false
            $title = "Are you still watching?  $title"
        }
        $seconds = if ($autoplay) { $script:Jf.Config.AutoplayCountdownSeconds } else { 0 }
        if (-not $autoplay -or $seconds -gt 0) {
            $answer = Show-JfDeskDialog -Title $title -Option "$($desk.Sign.Play) Play the next episode", 'Back to the page' -Seconds $seconds
            if ($answer -ne 0) { return }
            if (-not $desk.ByItself) { $inRow = 0 }
        }
        $Item = $next
        $FromStart = $false
        $Resume = $false
    }
}

function Edit-JfDeskSetting {
    <#
    .SYNOPSIS
        Changes a setting, in a small window on top of the page.
    #>
    param([Parameter(Mandatory)][object]$Setting)
    $desk = $script:Desk
    $key = $Setting.Key
    $now = if ($key) { $script:Jf.Config[$key] }
    switch ($Setting.Kind) {
        'Switch' { Save-JfSetting -Key $key -Value (-not $now) }
        { $_ -in 'Choice', 'Number' } {
            # A value typed into the config file may not be among the usual ones.
            $values = @(if ($_ -eq 'Choice') { $Setting.Option.Value } else { $Setting.Step })
            if ($now -notin $values) { $values = @($now) + $values }
            $index = @(for ($i = 0; $i -lt $values.Count; $i++) { if ($values[$i] -eq $now) { $i } })[0]
            $texts = @(foreach ($value in $values) { Get-JfSettingText -Setting $Setting -Value $value })
            $answer = Show-JfDeskDialog -Title $Setting.Text -Option $texts -Index $index
            if ($answer -lt 0) { return }
            Save-JfSetting -Key $key -Value $values[$answer]
            if ($key -eq 'AccentColor') { Sync-JfDeskColor }
            if ($key -eq 'Interface' -and $values[$answer] -eq 'Lists') {
                $desk.Switch = $true
                $desk.Quit = $true
            }
        }
        'List' { Edit-JfDeskList -Setting $Setting }
        'Server' { Switch-JfDeskServer }
        'SignOut' {
            if ((Show-JfDeskDialog -Title 'Sign out?' -Option 'Yes, sign out and close jf', 'No, go back' -Index 1) -ne 0) { return }
            Invoke-JfLogout
            $desk.Goodbye = 'Signed out. To sign in again, run: jf -Login'
            $desk.Quit = $true
        }
        default {
            $text = "$now"
            $problem = ''
            while ($true) {
                $text = Show-JfDeskPrompt -Title $Setting.Text -Text $text -Note $(if ($problem) { $problem } else { $Setting.Help }) -Warning:([bool]$problem)
                if ($null -eq $text) { return }
                if (-not $text.Trim()) { $text = '-' }   # empty means the default here
                $new = ConvertTo-JfSettingValue -Setting $Setting -Text $text
                $problem = $new.Problem
                if (-not $problem) { break }
            }
            Save-JfSetting -Key $key -Value $new.Value
        }
    }
    $desk.Stamp++
}

function Edit-JfDeskList {
    <#
    .SYNOPSIS
        Changes a setting that is a list of options: adds one, or removes the one chosen.
    #>
    param([Parameter(Mandatory)][object]$Setting)
    $index = 0
    while ($true) {
        $values = @($script:Jf.Config[$Setting.Key])
        $answer = Show-JfDeskDialog -Title $Setting.Text -Option (@('Add an option') + @($values | ForEach-Object { "Remove $_" }) + 'Done') -Index $index
        if ($answer -lt 0 -or $answer -gt $values.Count) { return }
        if ($script:Desk.Page) { Show-JfDeskPage -Page $script:Desk.Page }   # the next window may be smaller
        if ($answer -eq 0) {
            $text = Show-JfDeskPrompt -Title 'Add an option' -Text '' -Note $Setting.Help
            if ($script:Desk.Quit) { return }
            if ($script:Desk.Page) { Show-JfDeskPage -Page $script:Desk.Page }
            if (-not "$text".Trim()) { continue }
            $values += $text.Trim()
        }
        else { $values = @(for ($i = 0; $i -lt $values.Count; $i++) { if ($i -ne $answer - 1) { $values[$i] } }) }
        Save-JfSetting -Key $Setting.Key -Value ([string[]]$values)
        $index = $values.Count + 1
    }
}

function Switch-JfDeskServer {
    <#
    .SYNOPSIS
        Leaves the pages to sign in to another server, and comes back with what is there.
    #>
    $desk = $script:Desk
    Hide-JfDesk
    try {
        Switch-JfServer
        Initialize-JfDeskLibrary
    }
    finally { Show-JfDesk }
    Open-JfDeskTab -Index 0
}

function Invoke-JfDeskChoice {
    <#
    .SYNOPSIS
        Does what Enter or a click does on the item with the focus.
    #>
    param([Parameter(Mandatory)][hashtable]$Page)
    if ($Page.At -lt 0) {
        Open-JfDeskTab -Index $script:Desk.TabAt
        return
    }
    $part = $Page.Parts[$Page.At]
    if ($part.Kind -eq 'Input') { Move-JfDeskFocus -Page $Page -To Down }
    elseif ($part.Kind -eq 'Hero') {
        if ($part.Items.Count -eq 0) { return }
        switch ($part.Items[$part.Index].Do) {
            'Play' { if ($Page.Next) { Invoke-JfDeskPlay -Item $Page.Next } else { Invoke-JfDeskPlay -Item $Page.Item -Resume } }
            'Start' { Invoke-JfDeskPlay -Item $Page.Item -FromStart }
            'Watched' { Switch-JfDeskWatched -Item $Page.Item }
        }
    }
    elseif ($part.Kind -eq 'Settings') { Edit-JfDeskSetting -Setting $part.Items[$part.Index] }
    else { Open-JfDeskItem -Item $part.Items[$part.Index] }
}

function Invoke-JfDeskMouse {
    <#
    .SYNOPSIS
        Handles a click or a turn of the wheel.
    #>
    param([Parameter(Mandatory)][hashtable]$Page, [Parameter(Mandatory)][object]$Mouse)
    if ($Mouse.Kind -ne 'Click') {
        Move-JfDeskFocus -Page $Page -To $Mouse.Kind
        return
    }
    $hits = @($script:Desk.TabHits) + @(foreach ($record in $script:Desk.Records) { $record.Hits })
    $hit = $hits | Where-Object {
        $_ -and $Mouse.X -ge $_.X -and $Mouse.X -lt $_.X + $_.Width -and $Mouse.Y -ge $_.Y -and $Mouse.Y -lt $_.Y + $_.Height
    } | Select-Object -First 1
    if (-not $hit) { return }
    if ($hit.ContainsKey('Tab')) {
        Open-JfDeskTab -Index $hit.Tab
        return
    }
    $Page.At = $hit.Part
    $Page.Parts[$hit.Part].Index = $hit.Index
    if ($Page.Parts[$hit.Part].Kind -ne 'Input') { Invoke-JfDeskChoice -Page $Page }
}

function Invoke-JfDeskKey {
    <#
    .SYNOPSIS
        Handles one key press.
    #>
    param([Parameter(Mandatory)][hashtable]$Page, [Parameter(Mandatory)][object]$Key)
    $desk = $script:Desk
    $name = "$($Key.Key)"
    $typed = -not $Key.Control -and -not $Key.Alt -and -not [char]::IsControl($Key.Char)
    $inBox = $Page.At -ge 0 -and $Page.Parts[$Page.At].Kind -eq 'Input'
    if ($Key.Control) {
        switch ($name) {
            { $_ -in 'C', 'Q' } { $desk.Quit = $true }
            'F' { Open-JfDeskSearch }
            'R' { Sync-JfDeskPage -Page $Page }
            'W' { Switch-JfDeskWatched -Item (Get-JfDeskFocusItem $Page) }
        }
        return
    }
    if ($name -match '^(Up|Down|Left|Right)Arrow$|^(PageUp|PageDown|Home|End)$') {
        Move-JfDeskFocus -Page $Page -To ($name -replace 'Arrow$', '')
        return
    }
    switch ($name) {
        'Escape' { Close-JfDeskPage; return }
        'Enter' { Invoke-JfDeskChoice -Page $Page; return }
        'F5' { Sync-JfDeskPage -Page $Page; return }
        'Tab' {
            $count = $desk.Tabs.Count
            Open-JfDeskTab -Index (((Get-JfDeskTabIndex) + $(if ($Key.Shift) { $count - 1 } else { 1 })) % $count)
            return
        }
    }
    if ($Page.Kind -eq 'Search') {
        $box = $Page.Parts[0]
        if ($name -eq 'Backspace') {
            if ($box.Text) { $box.Text = $box.Text.Substring(0, $box.Text.Length - 1) }
        }
        elseif ($typed -and ($inBox -or $name -ne 'Spacebar')) { $box.Text += $Key.Char }
        else {
            if ($name -eq 'Spacebar') { Invoke-JfDeskPlay -Item (Get-JfDeskFocusItem $Page) }
            return
        }
        $Page.At = 0
        $Page.Due = [datetime]::UtcNow.AddMilliseconds(250)   # search when the typing pauses
        return
    }
    if ($name -eq 'Backspace') { Close-JfDeskPage }
    elseif ($name -eq 'Spacebar') {
        $item = Get-JfDeskFocusItem $Page
        if ($item -and (Get-JfProp $item 'Type') -in 'Movie', 'Episode', 'Video', 'Series', 'Season') { Invoke-JfDeskPlay -Item $item }
        elseif ($item) { Invoke-JfDeskChoice -Page $Page }
    }
    elseif ($typed -and $Key.Char -eq '/') { Open-JfDeskSearch }
    elseif ($typed -and $Page.Kind -eq 'Library' -and [char]::IsLetterOrDigit($Key.Char)) {
        $index = Get-JfDeskJump -Items $Page.Parts[0].Items -Letter $Key.Char
        if ($index -ge 0) {
            $Page.At = 0
            $Page.Parts[0].Index = $index
        }
    }
}

function Open-JfDeskSearch {
    <#
    .SYNOPSIS
        Opens the search page with the cursor in the box.
    #>
    Open-JfDeskTab -Index @($script:Desk.Tabs.Kind).IndexOf('Search')
    $script:Desk.Pages[-1].At = 0
}

function Sync-JfDeskPage {
    <#
    .SYNOPSIS
        Loads the contents of a page again.
    #>
    param([Parameter(Mandatory)][hashtable]$Page)
    $Page.Stale = $false
    $Page.Later = $false
    switch ($Page.Kind) {
        'Home' { Add-JfDeskHomeLoad -Page $Page }
        'Search' { Add-JfDeskSearchLoad -Page $Page }
        'Details' { Add-JfDeskDetailLoad -Page $Page }
        'Library' { $Page.Load.Clear(); (Get-JfDeskLibraryPage -Library $Page.Item).Load.ToArray() | ForEach-Object { $Page.Load.Enqueue($_) } }
    }
}

#endregion

#region Main -------------------------------------------------------------------------------------

function Sync-JfDeskWindow {
    <#
    .SYNOPSIS
        Notices a new window size. Returns $true when the page must be drawn again because of it.
    #>
    $desk = $script:Desk
    $width, $height = Get-JfDeskWindow
    if ($width -eq $desk.Width -and $height -eq $desk.Height) { return $false }
    $desk.Width = $width
    $desk.Height = $height
    $desk.Bottom = $height - 1
    $desk.Size = Get-JfDeskSize -Width $width -Height $height -Cell $desk.Cell
    $desk.Dirty = 'Clear'
    $true
}

function Get-JfDeskWindow {
    <#
    .SYNOPSIS
        Returns the width and height of the window, in characters.
    #>
    [Console]::WindowWidth
    [Console]::WindowHeight
}

function Invoke-JfDeskStep {
    <#
    .SYNOPSIS
        One round of the main loop: keys, then drawing, then pictures, then loading.
    #>
    $desk = $script:Desk
    $null = Sync-JfDeskWindow
    $busy = $false
    # Everything that is waiting, so that holding a key down does not draw every step.
    while (-not $desk.Quit -and $null -ne ($key = $desk.Console::Read())) {
        $busy = $true
        $page = $desk.Pages[-1]
        if ($key.Kind -eq 'Key') { Invoke-JfDeskKey -Page $page -Key $key }
        else { Invoke-JfDeskMouse -Page $page -Mouse $key }
        if (-not $desk.Dirty) { $desk.Dirty = 'Draw' }
    }
    if ($desk.Quit) { return }
    $page = $desk.Pages[-1]
    if ($page.Stale) { Sync-JfDeskPage -Page $page }
    if ($desk.Dirty) { Show-JfDeskPage -Page $page }
    if (Sync-JfDeskImage -Milliseconds 40) { return }
    if ($busy) { return }
    if ($desk.Message -and [datetime]::UtcNow -gt $desk.MessageEnds) { Show-JfDeskMessage }
    if ($page.Due -and [datetime]::UtcNow -ge $page.Due) { Add-JfDeskSearchLoad -Page $page }
    if ($page.Load.Count -gt 0) {
        $step = $page.Load.Dequeue()
        if (-not $desk.Dirty) { $desk.Dirty = 'Draw' }
        & $step $page
        return
    }
    [System.Threading.Thread]::Sleep(15)
}

function Initialize-JfDeskLibrary {
    <#
    .SYNOPSIS
        Asks the server for the libraries, and makes a tab for each.
    #>
    $desk = $script:Desk
    $desk.Libraries = @(Get-JfLibrary)
    $desk.Roots = @{}
    $desk.Tabs = @(
        @{ Id = 'Home'; Kind = 'Home'; Title = 'Home' }
        foreach ($library in $desk.Libraries) { @{ Id = "Library-$($library.Id)"; Kind = 'Library'; Title = ConvertTo-JfPlainText $library.Name; Library = $library } }
        @{ Id = 'Search'; Kind = 'Search'; Title = 'Search' }
        @{ Id = 'Settings'; Kind = 'Settings'; Title = 'Settings' }
    )
}

function Show-JfDesk {
    <#
    .SYNOPSIS
        Puts the pages on the screen: one of its own, without a cursor.
    #>
    $e = [char]27
    $script:Desk.Console::Start()
    $script:Desk.Console::Write("$e[?1049h$e[?25l")
    $script:Desk.Active = $true
    $script:Desk.Dirty = 'Clear'
}

function Hide-JfDesk {
    <#
    .SYNOPSIS
        Gives the terminal back as it was.
    #>
    $e = [char]27
    $script:Desk.Active = $false
    $script:Desk.Console::Write("$e[0m$e[2J$e[?25h$e[?1049l")
    $script:Desk.Console::Stop()
}

function Invoke-JfDeskMain {
    <#
    .SYNOPSIS
        Entry point: signs in if needed, then shows the pages until the user quits.
    #>
    param([string]$Query, [string]$Quality, [string]$Resume, [switch]$NoSync, [switch]$Insecure)
    Initialize-JfDesk
    $desk = $script:Desk
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $originalOut = [Console]::OutputEncoding
    $originalIn = [Console]::InputEncoding
    try {
        [Console]::OutputEncoding = $utf8
        [Console]::InputEncoding = $utf8
        $script:OutputEncoding = $utf8
        Initialize-JfSession -Insecure:$Insecure
        $script:Jf.Run = @{
            Bitrate    = ConvertFrom-JfQuality $(if ($Quality) { $Quality } else { $script:Jf.Config.Quality })
            NoSync     = [bool]$NoSync
            ResumeMode = if ($Resume) { $Resume } else { $script:Jf.Config.ResumeMode }
            Download   = $false
        }
        $desk.Cell = Get-JfTerminalInfo
        if (-not $desk.Cell.Sixel) {
            throw [JfException]::new('The desktop interface needs a terminal that can show images, such as the Terminal app 1.22 or newer. To use the lists, run: jf -Interface Lists')
        }
        # Compiling takes a few tenths of a second, so it runs while the server is asked.
        $shell = [powershell]::Create().AddScript('param($Source) Add-Type -TypeDefinition $Source -PassThru').AddArgument((Get-JfDeskSource))
        $compiling = $shell.BeginInvoke()
        if (-not $script:Jf.ServerUrl -or -not $script:Jf.Token) { Invoke-JfLogin }
        $null = Confirm-JfSession
        Initialize-JfDeskLibrary
        $types = @($shell.EndInvoke($compiling))
        if ($shell.HadErrors) { throw "The image code did not compile: $($shell.Streams.Error[0])" }
        $shell.Dispose()
        $desk.Console = $types | Where-Object Name -EQ 'JfDeskConsole'
        $desk.Paint = $types | Where-Object Name -EQ 'JfDeskPaint'
        $loader = $types | Where-Object Name -EQ 'JfDeskLoader'
        $desk.Loader = $loader::new((Get-JfHttpClient), 6, 400)
        Sync-JfDeskColor
        Open-JfDeskTab -Index 0
        if ($Query) {
            Open-JfDeskSearch
            $desk.Pages[-1].Parts[0].Text = $Query
            $desk.Pages[-1].Due = [datetime]::UtcNow
        }
        Show-JfDesk
        while (-not $desk.Quit) {
            try { Invoke-JfDeskStep }
            catch [JfException] { Show-JfWarning $_.Exception.Message }
        }
    }
    finally {
        if ($desk.Loader) { $desk.Loader.Dispose() }
        if ($desk.Active) { Hide-JfDesk }
        [Console]::OutputEncoding = $originalOut
        [Console]::InputEncoding = $originalIn
        foreach ($folder in $script:Jf.TempDirs) { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue }
    }
    if ($desk.Goodbye) { Show-JfLine $desk.Goodbye }
}

#endregion

Initialize-JfDesk

# Run the app unless this file is being dot-sourced by the tests.
if ($script:DeskIsMain) {
    try {
        $option = $script:DeskOption
        Invoke-JfDeskMain @option
        if ($script:Desk.Switch) {
            $option = Get-JfInterfaceOption -Bound $script:DeskOption
            & (Join-Path $PSScriptRoot 'jf.ps1') -Interface Lists @option
            exit $LASTEXITCODE
        }
        exit 0
    }
    catch {
        Show-JfFatal -ErrorRecord $_
        exit 1
    }
}
