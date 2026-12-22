#Requires -Version 7.4

<#
.SYNOPSIS
    jf - a terminal player for your own Jellyfin server: search, pick with fzf, play in mpv.

.DESCRIPTION
    jf searches and browses a Jellyfin server from the terminal, lets you pick a show,
    season and episode (or a movie) with fzf, plays it in mpv, and reports playback
    progress and watched state back to Jellyfin so your other clients stay in sync.

    Requires PowerShell 7.4+, mpv and fzf (fzf is optional; without it jf falls back to
    numbered menus). Requires Jellyfin 10.9 or newer.

    Configuration lives in %APPDATA%\jf-cli\config.json on Windows and in
    $XDG_CONFIG_HOME/jf-cli/config.json (or ~/.config/jf-cli/config.json) elsewhere.
    On Windows the access token is encrypted with DPAPI for your Windows user.

    Environment overrides (never saved to the config):
      JF_SERVER   server URL to use for this run
      JF_TOKEN    access token to use for this run
      JF_CONFIG   full path of an alternative config file

.PARAMETER Query
    Search for this text immediately and skip the main menu. Several words may be given
    without quotes: jf one piece

.PARAMETER Continue
    Open the Continue Watching list. Alias: -c

.PARAMETER NextUp
    Open the Next Up list. Alias: -n

.PARAMETER Latest
    Open Recently Added. Alias: -r

.PARAMETER Browse
    Pick a library, then browse it. Alias: -b

.PARAMETER Season
    With a query: jump straight to this season number (0 = Specials). Alias: -s

.PARAMETER Episode
    With a query: play one episode (5), a range in order (5-8), or from an episode to the
    end of the season (5-). Alias: -e

.PARAMETER Download
    Download the chosen item(s) instead of playing them. Alias: -d

.PARAMETER Interface
    Lists (menus with fzf) or Desktop (full-screen pages with posters, like Jellyfin's desktop
    app): overrides the look chosen in Settings for this run. Desktop can be combined with a
    query; the options that open a list, and -Trace, always use the lists. Alias: -i

.PARAMETER Quality
    'original' plays the file directly. A bitrate such as 4M or 1500k asks the server for a
    transcoded stream at that bitrate. Without it, the quality chosen in Settings is used.
    Alias: -q

.PARAMETER Resume
    Ask, Always or Never: overrides the configured resume behaviour for this run. Alias: -rm

.PARAMETER NoSync
    Do not report playback progress or watched state to the server. Alias: -ns

.PARAMETER Login
    Run the sign-in flow even if a token is saved. Alias: -li

.PARAMETER Logout
    Revoke the saved token on the server and remove it from the config. Alias: -lo

.PARAMETER Server
    Use this server URL and save it to the config (signs you out of the previous one).
    Any base path is kept, e.g. https://host:8920/jellyfin. Alias: -sv

.PARAMETER Insecure
    Skip TLS certificate checks, for servers with self-signed certificates. Alias: -k

.PARAMETER Trace
    Print every API call (method and URL, token redacted), show full error details and
    keep mpv's log. Alias: -t

.PARAMETER Version
    Print the version and exit. Alias: -v

.EXAMPLE
    jf -Login
    Signs in with Quick Connect or a username and password, and saves the token.

.EXAMPLE
    jf
    Opens the main menu: Continue watching, Next up, Search, Browse, Recently added, Settings.

.EXAMPLE
    jf -i Desktop
    Opens the home page with rows of posters. To always start there, change Interface in Settings.

.EXAMPLE
    jf "show name" -s 2 -e 5-8
    Finds the show, goes to season 2 and plays episodes 5 to 8 in order.

.EXAMPLE
    jf -c
    Opens Continue Watching.

.EXAMPLE
    jf "movie name" -q 4M
    Plays the movie as a 4 Mbit/s transcoded stream.

.EXAMPLE
    jf "show name" -s 1 -e 1-12 -d
    Downloads season 1, episodes 1 to 12.

.EXAMPLE
    jf -Server https://jellyfin.example.com/jellyfin -Login
    Switches to another server and signs in.

.NOTES
    Version 0.1.0. See README.md for setup, keybindings and troubleshooting.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Position = 0, ValueFromRemainingArguments)]
    [Alias('f')]
    [string[]]$Query,

    [Alias('c')][switch]$Continue,
    [Alias('n')][switch]$NextUp,
    [Alias('r')][switch]$Latest,
    [Alias('b')][switch]$Browse,
    [Alias('s')][int]$Season,
    [Alias('e')][string]$Episode,
    [Alias('d')][switch]$Download,
    [Alias('i')][ValidateSet('Lists', 'Desktop')][string]$Interface,
    [Alias('q')][ValidatePattern('^(?i)(original|\d+(\.\d+)?[km]?)$')][string]$Quality = 'original',
    [Alias('rm')][ValidateSet('Ask', 'Always', 'Never')][string]$Resume,
    [Alias('ns')][switch]$NoSync,
    [Alias('li')][switch]$Login,
    [Alias('lo')][switch]$Logout,
    [Alias('sv')][string]$Server,
    [Alias('k')][switch]$Insecure,
    [Alias('t')][switch]$Trace,
    [Alias('v')][switch]$Version
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Note: this file is kept pure ASCII on purpose. Windows PowerShell 5.1 reads BOM-less files
# as ANSI, and some UTF-8 byte sequences decode to "smart quotes" that break its parser before
# the #Requires check can print its clear message. Symbols are built from code points instead.

$script:JfVersion = '0.1.0'
$script:JfClient = 'jf-cli'
$script:TicksPerSecond = 10000000L
$script:HiddenStory = 'The description is hidden until you have watched this episode.'
$script:MinServerVersion = [version]'10.9.0'

#region Errors and state ------------------------------------------------------------------

class JfException : System.Exception {
    # A user-facing error: the top level prints only the message (no stack trace).
    [int]$StatusCode = 0
    JfException([string]$Message) : base($Message) { }
    JfException([string]$Message, [int]$StatusCode) : base($Message) { $this.StatusCode = $StatusCode }
}

class JfQuitException : System.Exception {
    # Thrown to leave all menus at once ('q' in the numbered lists). Not an error.
}

function Initialize-JfState {
    <#
    .SYNOPSIS
        Resets the script-scoped state ($script:Jf) to a clean default.
    #>
    $script:Jf = @{
        Config        = Get-JfDefaultConfig
        ConfigPath    = ''
        ServerUrl     = ''
        Token         = ''
        UserId        = ''
        UserName      = ''
        DeviceId      = ''
        ServerFromEnv = $false
        TokenFromEnv  = $false
        Trace         = $false
        Insecure      = $false
        Style         = Get-JfStyle -Enabled $false
        Sym           = Get-JfSymbolSet -Ascii $false
        Run           = @{}
        TempDirs      = [System.Collections.Generic.List[string]]::new()
        Nav           = [System.Collections.Generic.Stack[hashtable]]::new()
        MpvPath       = $null
        CaFile        = ''
        FzfPath       = $null
        FzfVersion    = $null
        Poster        = $null
        NextInterface = ''      # 'Desktop': jf-desktop.ps1 takes over when jf is done here
    }
}

#endregion

#region Small helpers ----------------------------------------------------------------------

function Get-JfProp {
    <#
    .SYNOPSIS
        Safely reads a (dotted) property path from an object or dictionary under StrictMode.
    .DESCRIPTION
        Jellyfin omits optional fields entirely, and StrictMode -Version Latest throws when a
        missing property is read. This walks 'A.B.C' through PSObject.Properties (or dictionary
        keys) and returns -Default when any step is missing or null.
    .EXAMPLE
        Get-JfProp $item 'UserData.PlaybackPositionTicks' -Default 0
    #>
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Path,
        [AllowNull()][object]$Default = $null
    )
    $current = $InputObject
    foreach ($part in $Path.Split('.')) {
        if ($null -eq $current) { return $Default }
        if ($current -is [System.Collections.IDictionary]) {
            if (-not $current.Contains($part)) { return $Default }
            $current = $current[$part]
        }
        else {
            $prop = $current.PSObject.Properties[$part]
            if ($null -eq $prop) { return $Default }
            $current = $prop.Value
        }
    }
    if ($null -eq $current) { return $Default }
    # Keep arrays intact (a one-element array must not unroll to a scalar). Write-Output
    # -NoEnumerate is not used: in PowerShell 7 it wraps scalars in a one-element array.
    if ($current -is [System.Collections.IList]) { return , $current }
    $current
}

function ConvertTo-JfInvariant {
    <#
    .SYNOPSIS
        Formats a value for the API or mpv with the invariant culture (always '.' decimals).
    #>
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString('o', [cultureinfo]::InvariantCulture) }
    if ($Value -is [System.IFormattable]) { return $Value.ToString($null, [cultureinfo]::InvariantCulture) }
    [string]$Value
}

function Get-JfStyle {
    <#
    .SYNOPSIS
        Returns ANSI style codes, or empty strings when colour is off (NO_COLOR, PlainText).
    #>
    param([bool]$Enabled = $true)
    $names = 'Reset', 'Bold', 'Dim', 'Red', 'Green', 'Yellow', 'Cyan', 'Magenta'
    $style = @{}
    if (-not $Enabled) {
        foreach ($n in $names) { $style[$n] = '' }
        return $style
    }
    $esc = [char]27
    $style.Reset = $PSStyle.Reset
    $style.Bold = $PSStyle.Bold
    $style.Dim = "$esc[2m"
    $style.Red = $PSStyle.Foreground.Red
    $style.Green = $PSStyle.Foreground.Green
    $style.Yellow = $PSStyle.Foreground.Yellow
    $style.Cyan = $PSStyle.Foreground.Cyan
    $style.Magenta = $PSStyle.Foreground.Magenta
    $style
}

function Test-JfColorEnabled {
    <#
    .SYNOPSIS
        True when ANSI colour output is wanted (honours NO_COLOR and $PSStyle.OutputRendering).
    #>
    if ($env:NO_COLOR) { return $false }
    if ($PSStyle.OutputRendering -eq 'PlainText') { return $false }
    $true
}

function Get-JfSymbolSet {
    <#
    .SYNOPSIS
        Returns the display symbols (check mark, play, middle dot...), or ASCII stand-ins.
    #>
    param([bool]$Ascii)
    if ($Ascii) {
        return @{ Check = '+'; Play = '>'; Dot = '-'; Arrow = '->'; Dash = '-'; Ellipsis = '...'; Block = '#' }
    }
    @{
        Check    = [string][char]0x2713
        Play     = [string][char]0x25B6
        Dot      = [string][char]0x00B7
        Arrow    = [string][char]0x2192
        Dash     = [string][char]0x2014
        Ellipsis = [string][char]0x2026
        Block    = [string][char]0x2588
    }
}

function Hide-JfSecret {
    <#
    .SYNOPSIS
        Redacts the access token, Quick Connect secrets and passwords from text.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $out = $Text
    $known = @()
    if ((Test-Path variable:script:Jf) -and $script:Jf) { $known = @($script:Jf.Token) }
    if ($env:JF_TOKEN) { $known += $env:JF_TOKEN }
    foreach ($secret in $known) {
        if ($secret -and $secret.Length -ge 4) { $out = $out.Replace($secret, '***') }
    }
    $patterns = @(
        '(?i)(\btoken\s*=\s*"?)[^",\s&]+'                              # Token="..." in auth headers
        '(?i)(\b(?:api_key|apikey|secret)=)[^&\s"]+'                   # query strings
        '(?i)((?:x-emby-token|x-mediabrowser-token)\s*:\s*)\S+'        # legacy token headers
        '(?i)("(?:accesstoken|pw|password|secret)"\s*:\s*")[^"]*'     # JSON bodies
    )
    foreach ($pattern in $patterns) { $out = [regex]::Replace($out, $pattern, '$1***') }
    $out
}

function Show-JfLine {
    <#
    .SYNOPSIS
        Writes a line to the terminal (all UI output goes through the Show-* functions).
    #>
    param([AllowEmptyString()][string]$Text = '', [switch]$NoNewline)
    Write-Host $Text -NoNewline:$NoNewline
}

function Show-JfSuccess {
    <#
    .SYNOPSIS
        Writes a green status line.
    #>
    param([string]$Text)
    $s = $script:Jf.Style
    Write-Host "$($s.Green)$Text$($s.Reset)"
}

function Show-JfWarning {
    <#
    .SYNOPSIS
        Writes a yellow warning line.
    #>
    param([string]$Text)
    $s = $script:Jf.Style
    Write-Host "$($s.Yellow)$Text$($s.Reset)"
}

function Show-JfTrace {
    <#
    .SYNOPSIS
        Writes a dim diagnostic line, only under -Trace, with secrets redacted.
    #>
    param([string]$Text)
    if (-not $script:Jf.Trace) { return }
    $s = $script:Jf.Style
    Write-Host "$($s.Dim)$(Hide-JfSecret $Text)$($s.Reset)"
}

function Show-JfFatal {
    <#
    .SYNOPSIS
        Prints a top-level error: one friendly line, or the full error record under -Trace.
    #>
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)
    $traceOn = (Test-Path variable:script:Jf) -and $script:Jf -and $script:Jf.Trace
    $ex = $ErrorRecord.Exception
    if ($ex -is [JfException]) { $msg = $ex.Message }
    elseif ($ex -is [System.Management.Automation.PipelineStoppedException]) { return }
    else {
        $msg = "Unexpected error: $($ex.Message)"
        if (-not $traceOn) { $msg += ' (run with -Trace for details)' }
    }
    $Host.UI.WriteErrorLine("jf: $(Hide-JfSecret $msg)")
    if ($traceOn) {
        $details = ($ErrorRecord | Format-List * -Force | Out-String) + $ErrorRecord.ScriptStackTrace
        $Host.UI.WriteErrorLine((Hide-JfSecret $details))
    }
}

function Wait-JfKey {
    <#
    .SYNOPSIS
        Waits up to -Milliseconds for a key press; returns the ConsoleKeyInfo or $null.
    #>
    param([int]$Milliseconds)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($watch.ElapsedMilliseconds -lt $Milliseconds) {
        if (-not [Console]::IsInputRedirected -and [Console]::KeyAvailable) {
            return [Console]::ReadKey($true)
        }
        Start-Sleep -Milliseconds 100
    }
    $null
}

function Read-JfChoice {
    <#
    .SYNOPSIS
        Simple numbered prompt (used before fzf is involved). Returns the index, or -1 to cancel.
    #>
    param([string]$Title, [string[]]$Option, [int]$Default = 0)
    Show-JfLine $Title
    for ($i = 0; $i -lt $Option.Count; $i++) {
        Show-JfLine ('  {0}) {1}' -f ($i + 1), $Option[$i])
    }
    while ($true) {
        $answer = Read-Host -Prompt ("Choose 1-{0} [{1}], q to cancel" -f $Option.Count, ($Default + 1))
        if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
        if ($answer.Trim() -in 'q', 'Q') { return -1 }
        $n = 0
        if ([int]::TryParse($answer.Trim(), [ref]$n) -and $n -ge 1 -and $n -le $Option.Count) { return $n - 1 }
    }
}

function ConvertFrom-JfEpisodeRange {
    <#
    .SYNOPSIS
        Parses -Episode: '5', '5-8' or '5-' (to the end). Returns @{ Start; End }.
    #>
    param([AllowEmptyString()][string]$Text)
    $t = "$Text".Trim()
    if ($t -match '^\d+$') {
        return [pscustomobject]@{ Start = [int]$t; End = [int]$t }
    }
    if ($t -match '^(\d+)\s*-\s*(\d*)$') {
        $start = [int]$Matches[1]
        $end = if ($Matches[2]) { [int]$Matches[2] } else { [int]::MaxValue }
        if ($end -ge $start) { return [pscustomobject]@{ Start = $start; End = $end } }
    }
    throw [JfException]::new("Invalid -Episode '$Text'. Use a number (5), a range (5-8) or an open range (5-).")
}

#endregion

#region Config -----------------------------------------------------------------------------

function ConvertFrom-JfQuality {
    <#
    .SYNOPSIS
        Parses -Quality into bits per second: '4M', '1500k' or '4000000'; 0 means the original.
    #>
    param([AllowEmptyString()][string]$Text)
    $t = "$Text".Trim()
    if (-not $t -or $t -eq 'original') { return 0L }
    if ($t -notmatch '^(\d{1,12}(?:\.\d{1,3})?)([km]?)$') {
        throw [JfException]::new("Invalid -Quality '$Text'. Use original, or a bitrate such as 4M or 1500k.")
    }
    $factor = @{ '' = 1; 'k' = 1000; 'm' = 1000000 }[$Matches[2].ToLowerInvariant()]
    $bits = [long]([double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) * $factor)
    if ($bits -lt 100000) { throw [JfException]::new("-Quality $Text is too low to play. Did you mean $($Matches[1])M?") }
    $bits
}

function Format-JfBitrate {
    <#
    .SYNOPSIS
        Formats bits per second for display: '4 Mbit/s' or '900 kbit/s'.
    #>
    param([long]$Bitrate)
    $culture = [cultureinfo]::InvariantCulture
    if ($Bitrate -ge 1000000) { return ($Bitrate / 1000000.0).ToString('0.##', $culture) + ' Mbit/s' }
    ($Bitrate / 1000.0).ToString('0', $culture) + ' kbit/s'
}

function Get-JfConfigPath {
    <#
    .SYNOPSIS
        Returns the config file path (JF_CONFIG, %APPDATA%\jf-cli, or XDG/~/.config/jf-cli).
    #>
    if ($env:JF_CONFIG) { return $env:JF_CONFIG }
    if ($IsWindows) {
        $dir = Join-Path $env:APPDATA 'jf-cli'
    }
    else {
        $base = $env:XDG_CONFIG_HOME
        if (-not $base) { $base = Join-Path $HOME '.config' }
        $dir = Join-Path $base 'jf-cli'
    }
    Join-Path $dir 'config.json'
}

function Get-JfDefaultConfig {
    <#
    .SYNOPSIS
        Returns the default config as an ordered dictionary (also the list of known keys).
    #>
    [ordered]@{
        ServerUrl                = ''
        UserId                   = ''
        UserName                 = ''
        DeviceId                 = ''
        AccessToken              = ''
        TokenProtection          = ''
        AudioLanguages           = ''
        SubtitleLanguages        = ''
        ShowSubtitles            = $true
        SubtitleSize             = 100
        Interface                = 'Lists'
        ResumeMode               = 'Ask'
        SkipIntro                = 'Ask'
        SkipRecap                = 'Ask'
        SkipCredits              = 'Ask'
        AutoplayNext             = $false
        AutoplayCountdownSeconds = 5
        StillWatchingAfter       = 0
        Quality                  = 'original'
        Fullscreen               = $false
        RememberVolume           = $true
        Volume                   = -1         # the last volume used in mpv, -1 for none yet
        SyncIntervalSeconds      = 10
        MpvPath                  = ''
        MpvExtraArgs             = @()
        FzfExtraArgs             = @()
        DownloadDir              = '~/Videos/jf-cli'
        AsciiOnly                = $false
        ShowSpecials             = $true
        ShowPosters              = $true
        HideSpoilers             = $false
        AccentColor              = 'Blue'
    }
}

function ConvertTo-JfConfigValue {
    <#
    .SYNOPSIS
        Coerces a value read from JSON to the type of the default (string, bool, int, string[]).
    #>
    param([AllowNull()][object]$Default, [AllowNull()][object]$Value)
    if ($null -eq $Value) { return $Default }
    if ($Default -is [array]) { return , [string[]]@($Value | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ }) }
    if ($Default -is [bool]) {
        if ($Value -is [bool]) { return $Value }
        return "$Value" -in 'true', '1', 'yes', 'on'
    }
    if ($Default -is [int]) {
        $n = 0
        if ([int]::TryParse("$Value", [System.Globalization.NumberStyles]::Integer, [cultureinfo]::InvariantCulture, [ref]$n)) { return $n }
        return $Default
    }
    [string]$Value
}

function Read-JfConfig {
    <#
    .SYNOPSIS
        Loads the config file and fills in missing keys from the defaults.
    #>
    param([string]$Path = (Get-JfConfigPath))
    $config = Get-JfDefaultConfig
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $config }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable
    }
    catch {
        throw [JfException]::new("The config file is not valid JSON: $Path. Fix it, or delete it to start over.")
    }
    if ($raw -isnot [System.Collections.IDictionary]) { return $config }
    foreach ($key in $raw.Keys) {
        if ($config.Contains($key)) {
            $config[$key] = ConvertTo-JfConfigValue -Default $config[$key] -Value $raw[$key]
        }
        else {
            $config[$key] = $raw[$key]   # keep keys from newer versions untouched
        }
    }
    $config
}

function Save-JfConfig {
    <#
    .SYNOPSIS
        Writes the config atomically: temp file in the same folder, then Move-Item -Force.
    #>
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Config,
        [string]$Path = (Get-JfConfigPath)
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        $null = New-Item -ItemType Directory -Path $dir -Force
    }
    $json = ConvertTo-Json -InputObject $Config -Depth 5
    $tmp = Join-Path $dir ('.config-{0}.tmp' -f [guid]::NewGuid().ToString('N'))
    try {
        [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
        if (-not $IsWindows) {
            # The token is stored as plain text outside Windows, so keep the file private.
            [System.IO.File]::SetUnixFileMode($tmp, [System.IO.UnixFileMode]'UserRead, UserWrite')
        }
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    }
    finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Protect-JfToken {
    <#
    .SYNOPSIS
        Encrypts the token for storage: DPAPI (current Windows user) on Windows, plain elsewhere.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingConvertToSecureStringWithPlainText', '',
        Justification = 'The token arrives from the server as plain text. It is turned into a SecureString only so ConvertFrom-SecureString can encrypt it with DPAPI before it is written to disk.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowEmptyString()][string]$Token)
    if ([string]::IsNullOrEmpty($Token)) { return @{ Value = ''; Protection = '' } }
    if ($IsWindows) {
        $encrypted = ConvertTo-SecureString -String $Token -AsPlainText -Force | ConvertFrom-SecureString
        return @{ Value = $encrypted; Protection = 'DPAPI' }
    }
    @{ Value = $Token; Protection = 'None' }
}

function Unprotect-JfToken {
    <#
    .SYNOPSIS
        Decrypts a stored token. Returns '' when it cannot be decrypted (other user or PC).
    #>
    param([AllowEmptyString()][string]$Value, [AllowEmptyString()][string]$Protection)
    if ([string]::IsNullOrEmpty($Value)) { return '' }
    $isDpapi = $Protection -eq 'DPAPI' -or (-not $Protection -and $Value -match '^01000000d08c9ddf')
    if (-not $isDpapi) { return $Value }
    if (-not $IsWindows) { return '' }
    try {
        return ConvertTo-SecureString -String $Value | ConvertFrom-SecureString -AsPlainText
    }
    catch {
        Show-JfTrace "Token decryption failed: $($_.Exception.Message)"
        return ''
    }
}

#endregion

#region Server URL, headers and the API wrapper -------------------------------------------

function ConvertTo-JfServerUrl {
    <#
    .SYNOPSIS
        Normalizes a server URL: adds https:// if missing, keeps port and base path, drops
        query, fragment, trailing slashes and a pasted '/web' (web UI) suffix.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Url)
    $u = "$Url".Trim()
    if (-not $u) { throw [JfException]::new('The server URL is empty.') }
    if ($u -notmatch '^[a-zA-Z][a-zA-Z0-9+.-]*://') { $u = "https://$u" }
    $uri = $null
    if (-not [uri]::TryCreate($u, [System.UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -notin 'http', 'https' -or -not $uri.Host) {
        throw [JfException]::new("'$Url' is not a valid http(s) server URL.")
    }
    $path = $uri.AbsolutePath -replace '(?i)/web(/index\.html)?/?$', ''
    $path = $path.TrimEnd('/')
    $port = if ($uri.IsDefaultPort) { '' } else { ":$($uri.Port)" }
    '{0}://{1}{2}{3}' -f $uri.Scheme, $uri.Host, $port, $path
}

function Test-JfLocalAddress {
    <#
    .SYNOPSIS
        True for localhost, private/LAN IP ranges, link-local, .local/.lan/.home.arpa and
        single-label host names (used to decide whether to warn about plain http://).
    #>
    param([Parameter(Mandatory)][string]$HostName)
    $h = $HostName.Trim('[', ']').ToLowerInvariant()
    if ($h -eq 'localhost' -or $h.EndsWith('.localhost')) { return $true }
    if ($h -match '\.(local|lan|home\.arpa|internal)$') { return $true }
    $ip = $null
    if ([System.Net.IPAddress]::TryParse($h, [ref]$ip)) {
        if ([System.Net.IPAddress]::IsLoopback($ip)) { return $true }
        if ($ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
            return $ip.IsIPv6LinkLocal -or $ip.IsIPv6SiteLocal -or $ip.IsIPv6UniqueLocal
        }
        $b = $ip.GetAddressBytes()
        return ($b[0] -eq 10) -or ($b[0] -eq 172 -and $b[1] -ge 16 -and $b[1] -le 31) -or
               ($b[0] -eq 192 -and $b[1] -eq 168) -or ($b[0] -eq 169 -and $b[1] -eq 254) -or
               ($b[0] -eq 100 -and $b[1] -ge 64 -and $b[1] -le 127)
    }
    return -not $h.Contains('.')
}

function Get-JfAuthHeader {
    <#
    .SYNOPSIS
        Builds the 'MediaBrowser Client=..., Device=..., DeviceId=..., Version=..., Token=...' header.
    .DESCRIPTION
        Every value is quoted and URL-encoded: Jellyfin URL-decodes header values (verified on
        12.1), so quotes, commas and non-ASCII characters in the host name survive intact.
        Token is left out when empty (before login).
    #>
    param(
        [AllowEmptyString()][string]$Token,
        [AllowEmptyString()][string]$DeviceId,
        [string]$DeviceName = [Environment]::MachineName,
        [string]$ClientVersion = $script:JfVersion
    )
    $pairs = [ordered]@{
        Client   = $script:JfClient
        Device   = $DeviceName
        DeviceId = $DeviceId
        Version  = $ClientVersion
    }
    if ($Token) { $pairs.Token = $Token }
    $parts = foreach ($key in $pairs.Keys) {
        '{0}="{1}"' -f $key, [uri]::EscapeDataString([string]$pairs[$key])
    }
    'MediaBrowser ' + ($parts -join ', ')
}

function Get-JfQueryString {
    <#
    .SYNOPSIS
        Builds '?a=1&b=x%20y' from a dictionary. Null/empty values are left out, booleans become
        true/false, arrays are joined with commas, numbers use the invariant culture.
    #>
    param([AllowNull()][System.Collections.IDictionary]$Query)
    if ($null -eq $Query -or $Query.Count -eq 0) { return '' }
    $parts = foreach ($key in $Query.Keys) {
        $value = $Query[$key]
        if ($null -eq $value) { continue }
        if ($value -is [switch]) { $value = $value.IsPresent }
        if ($value -is [System.Collections.IEnumerable] -and $value -isnot [string]) {
            $items = foreach ($v in $value) { if ($null -ne $v -and "$v" -ne '') { ConvertTo-JfInvariant $v } }
            $text = @($items) -join ','
        }
        else {
            $text = ConvertTo-JfInvariant $value
        }
        if ($text -eq '') { continue }
        '{0}={1}' -f [uri]::EscapeDataString([string]$key), [uri]::EscapeDataString($text)
    }
    if (-not $parts) { return '' }
    '?' + (@($parts) -join '&')
}

function Get-JfUrl {
    <#
    .SYNOPSIS
        Joins the server URL (with any base path), an API path and a query dictionary.
    #>
    param(
        [Parameter(Mandatory)][string]$BaseUrl,
        [Parameter(Mandatory)][string]$Path,
        [AllowNull()][System.Collections.IDictionary]$Query
    )
    $p = if ($Path.StartsWith('/')) { $Path } else { "/$Path" }
    $BaseUrl.TrimEnd('/') + $p + (Get-JfQueryString -Query $Query)
}

function Get-JfExceptionChain {
    <#
    .SYNOPSIS
        Returns an exception and all its inner exceptions, outermost first.
    #>
    param([AllowNull()][System.Exception]$Exception)
    $e = $Exception
    while ($null -ne $e) {
        $e
        $e = $e.InnerException
    }
}

function Get-JfHttpStatus {
    <#
    .SYNOPSIS
        Returns the HTTP status code of a failed web request, or 0 for network-level failures.
    #>
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)
    $response = Get-JfProp $ErrorRecord.Exception 'Response'
    if ($null -ne $response) {
        $code = Get-JfProp $response 'StatusCode'
        if ($null -ne $code) { return [int]$code }
    }
    0
}

function Test-JfTlsError {
    <#
    .SYNOPSIS
        True when a failure was caused by TLS/certificate validation.
    #>
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)
    foreach ($e in Get-JfExceptionChain $ErrorRecord.Exception) {
        if ($e -is [System.Security.Authentication.AuthenticationException]) { return $true }
        if ($e.Message -match '(?i)\bSSL\b|certificate') { return $true }
    }
    $false
}

function Get-JfServerMessage {
    <#
    .SYNOPSIS
        Extracts a short server-provided error text (ProblemDetails title/detail or raw body).
    #>
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)
    $body = Get-JfProp $ErrorRecord 'ErrorDetails.Message' -Default ''
    if (-not $body) { return '' }
    try {
        $j = $body | ConvertFrom-Json -ErrorAction Stop
        $text = (@((Get-JfProp $j 'title' -Default ''), (Get-JfProp $j 'detail' -Default '')) | Where-Object { $_ }) -join ': '
        if ($text) { return $text }
    }
    catch {
        Show-JfTrace 'Error body is not JSON.'
    }
    $plain = ($body -replace '<[^>]+>', ' ' -replace '\s+', ' ').Trim()
    if ($plain.Length -gt 160) { $plain = $plain.Substring(0, 160) + '...' }
    $plain
}

function ConvertTo-JfApiError {
    <#
    .SYNOPSIS
        Maps a failed request to a JfException with a short, friendly, redacted message.
    #>
    param(
        [Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord,
        [string]$Method = 'GET',
        [string]$Url = '',
        # The server the request went to; defaults to the configured one.
        [string]$ServerUrl = $script:Jf.ServerUrl,
        [switch]$Anonymous
    )
    $status = Get-JfHttpStatus $ErrorRecord
    $path = $Url
    $uri = $null
    if ([uri]::TryCreate($Url, [System.UriKind]::Absolute, [ref]$uri)) { $path = $uri.AbsolutePath }
    $server = $ServerUrl
    if (-not $server -and $uri) { $server = '{0}://{1}' -f $uri.Scheme, $uri.Authority }
    $detail = Get-JfServerMessage $ErrorRecord
    $suffix = if ($detail) { " Server says: $detail" } else { '' }

    $msg = switch ($status) {
        0 {
            if (Test-JfTlsError $ErrorRecord) {
                "TLS certificate check failed for $server. If the server uses a self-signed certificate, run jf with -Insecure."
            }
            else {
                $inner = @(Get-JfExceptionChain $ErrorRecord.Exception)[-1].Message
                "Can't reach the Jellyfin server at $server ($inner). Check the URL and your connection."
            }
        }
        400 { "The server rejected the request (400 Bad Request) for $Method $path.$suffix" }
        401 {
            if ($Anonymous) { "The server refused the request (401 Unauthorized).$suffix" }
            else { 'Your session is no longer valid (401). Sign in again with: jf -Login' }
        }
        403 { "Permission denied (403) for $Method $path. Your Jellyfin user is missing a permission for this.$suffix" }
        404 { "Not found (404): $path. The item may have been removed, or the server URL or base path is wrong." }
        503 { 'The server is unavailable (503). It may still be starting up; try again in a moment.' }
        default {
            if ($status -ge 500) { "Jellyfin server error ($status) for $Method $path. Check Dashboard > Logs on the server.$suffix" }
            else { "Request failed ($status) for $Method $path.$suffix" }
        }
    }
    if ($script:Jf.Trace) { $msg += [Environment]::NewLine + '  ' + $ErrorRecord.Exception.Message }
    [JfException]::new((Hide-JfSecret ([string]$msg)), $status)
}

function Invoke-JfApi {
    <#
    .SYNOPSIS
        Calls the Jellyfin API and returns the parsed response.
    .DESCRIPTION
        Builds the URL (base path kept, query values encoded, empty values left out), sends the
        MediaBrowser auth header and JSON bodies, retries once on network errors, and maps
        failures to friendly JfException messages. A 401 on an authenticated call clears the
        token, runs the sign-in flow and retries the call once.
        Collections can come back unwrapped when they have one element: wrap results in @().
    .EXAMPLE
        $r = Invoke-JfApi -Path '/Items' -Query @{ userId = $id; searchTerm = 'abc' }
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('GET', 'POST', 'DELETE')][string]$Method = 'GET',
        [Parameter(Mandatory)][string]$Path,
        [AllowNull()][System.Collections.IDictionary]$Query,
        [AllowNull()][object]$Body,
        # Send no token (sign-in endpoints) and do not try to re-login on 401.
        [switch]$Anonymous,
        # Do not run the sign-in flow on 401 (used by logout and session checks).
        [switch]$NoReauth,
        [int]$TimeoutSec = 30
    )
    if (-not $script:Jf.ServerUrl) { throw [JfException]::new('No server is configured. Run: jf -Login') }
    $sendBody = $PSBoundParameters.ContainsKey('Body')
    $reauthDone = $false
    $networkRetries = 0
    while ($true) {
        $url = Get-JfUrl -BaseUrl $script:Jf.ServerUrl -Path $Path -Query $Query
        $token = if ($Anonymous) { '' } else { $script:Jf.Token }
        $request = @{
            Uri                  = $url
            Method               = $Method
            Headers              = @{
                Authorization = Get-JfAuthHeader -Token $token -DeviceId $script:Jf.DeviceId
                Accept        = 'application/json'
            }
            UserAgent            = "jf-cli/$($script:JfVersion)"
            TimeoutSec           = $TimeoutSec
            SkipCertificateCheck = [bool]$script:Jf.Insecure
        }
        if ($sendBody) {
            $request.Body = ConvertTo-Json -InputObject $Body -Depth 10 -Compress
            $request.ContentType = 'application/json; charset=utf-8'
        }
        Show-JfTrace "$($script:Jf.Sym.Arrow) $Method $url"
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $result = Invoke-RestMethod @request
            Show-JfTrace "  ok ($($watch.ElapsedMilliseconds) ms)"
            return $result
        }
        catch {
            $failure = $_
            $status = Get-JfHttpStatus $failure
            Show-JfTrace "  failed: status $status after $($watch.ElapsedMilliseconds) ms"
            if ($status -eq 401 -and -not $Anonymous -and -not $NoReauth -and -not $reauthDone) {
                $reauthDone = $true
                Show-JfWarning 'Your Jellyfin session has expired or was revoked. Please sign in again.'
                Clear-JfToken
                Invoke-JfLogin
                continue
            }
            if ($status -eq 0 -and $networkRetries -lt 1 -and -not (Test-JfTlsError $failure)) {
                $networkRetries++
                Show-JfTrace '  network error, retrying once'
                Start-Sleep -Milliseconds 500
                continue
            }
            throw (ConvertTo-JfApiError -ErrorRecord $failure -Method $Method -Url $url -Anonymous:$Anonymous)
        }
    }
}

function Test-JfServer {
    <#
    .SYNOPSIS
        Checks that a URL is a reachable Jellyfin 10.9+ server via /System/Info/Public.
        Follows redirects (e.g. http -> https) and returns @{ Url; Name; Version }.
    #>
    param([Parameter(Mandatory)][string]$Url)
    $target = "$Url/System/Info/Public"
    Show-JfTrace "$($script:Jf.Sym.Arrow) GET $target"
    try {
        $response = Invoke-WebRequest -Uri $target -TimeoutSec 15 -SkipCertificateCheck:([bool]$script:Jf.Insecure) `
            -Headers @{ Accept = 'application/json' } -UserAgent "jf-cli/$($script:JfVersion)"
    }
    catch {
        if ((Get-JfHttpStatus $_) -eq 404) {
            throw [JfException]::new("No Jellyfin server answered at $Url (404). Check the address and any base path, e.g. https://host/jellyfin.", 404)
        }
        throw (ConvertTo-JfApiError -ErrorRecord $_ -Url $target -ServerUrl $Url -Anonymous)
    }
    $finalUrl = $Url
    $finalUri = Get-JfProp $response 'BaseResponse.RequestMessage.RequestUri'
    if ($finalUri -and $finalUri.AbsoluteUri -match '(?i)^(.*)/System/Info/Public$') {
        $redirected = ConvertTo-JfServerUrl $Matches[1]
        if ($redirected -ne $Url) {
            Show-JfLine "The server redirected to $redirected; using that address."
            $finalUrl = $redirected
        }
    }
    try { $info = $response.Content | ConvertFrom-Json -ErrorAction Stop }
    catch { $info = $null }
    if ((Get-JfProp $info 'ProductName' -Default '') -notmatch 'Jellyfin') {
        throw [JfException]::new("$Url does not look like a Jellyfin server (no Jellyfin answer at /System/Info/Public). Check the URL and base path.")
    }
    $versionText = Get-JfProp $info 'Version' -Default '0.0.0'
    $parsed = $null
    if ([version]::TryParse($versionText, [ref]$parsed) -and $parsed -lt $script:MinServerVersion) {
        throw [JfException]::new("This server runs Jellyfin $versionText. jf needs Jellyfin $($script:MinServerVersion.ToString(2)) or newer.")
    }
    [pscustomobject]@{
        Url     = $finalUrl
        Name    = Get-JfProp $info 'ServerName' -Default 'Jellyfin'
        Version = $versionText
    }
}

#endregion

#region Sign-in, sign-out ------------------------------------------------------------------

function Clear-JfToken {
    <#
    .SYNOPSIS
        Forgets the current token (in memory, and in the config unless it came from JF_TOKEN).
    #>
    $script:Jf.Token = ''
    if ($script:Jf.TokenFromEnv) {
        $script:Jf.TokenFromEnv = $false
        Show-JfWarning 'The token from JF_TOKEN was rejected; it is ignored for the rest of this run.'
        return
    }
    if ($script:Jf.ServerFromEnv) { return }
    $config = $script:Jf.Config
    if ($config.AccessToken) {
        $config.AccessToken = ''
        $config.TokenProtection = ''
        Save-JfConfig -Config $config -Path $script:Jf.ConfigPath
    }
}

function Show-JfBigCode {
    <#
    .SYNOPSIS
        Prints a Quick Connect code in large block digits, plus the plain code underneath.
    #>
    param([Parameter(Mandatory)][string]$Code)
    $font = @{
        '0' = '###', '# #', '# #', '# #', '###'
        '1' = ' # ', '## ', ' # ', ' # ', '###'
        '2' = '###', '  #', '###', '#  ', '###'
        '3' = '###', '  #', '###', '  #', '###'
        '4' = '# #', '# #', '###', '  #', '  #'
        '5' = '###', '#  ', '###', '  #', '###'
        '6' = '###', '#  ', '###', '# #', '###'
        '7' = '###', '  #', '  #', '  #', '  #'
        '8' = '###', '# #', '###', '# #', '###'
        '9' = '###', '# #', '###', '  #', '###'
    }
    $s = $script:Jf.Style
    $block = $script:Jf.Sym.Block * 2
    Show-JfLine
    for ($row = 0; $row -lt 5; $row++) {
        $cells = foreach ($ch in $Code.ToCharArray()) {
            $glyph = $font["$ch"]
            if (-not $glyph) { $glyph = '   ', '   ', " $ch ", '   ', '   ' }
            ($glyph[$row] -replace ' ', '  ') -replace '#', $block
        }
        Show-JfLine ('    ' + $s.Bold + $s.Cyan + ($cells -join '  ') + $s.Reset)
    }
    Show-JfLine
    Show-JfLine ('    Quick Connect code: {0}{1}{2}' -f $s.Bold, ($Code.ToCharArray() -join ' '), $s.Reset)
    Show-JfLine
}

function Invoke-JfQuickConnect {
    <#
    .SYNOPSIS
        Quick Connect sign-in: shows a code to approve from another signed-in client, polls
        until it is approved (about 5 minutes max), then exchanges the secret for a token.
        Returns the AuthenticationResult, or $null if cancelled or expired.
    #>
    $init = Invoke-JfApi -Method POST -Path '/QuickConnect/Initiate' -Anonymous
    $code = [string](Get-JfProp $init 'Code' -Default '')
    $secret = [string](Get-JfProp $init 'Secret' -Default '')
    if (-not $code -or -not $secret) { throw [JfException]::new('The server did not return a Quick Connect code.') }

    Show-JfBigCode -Code $code
    Show-JfLine 'Approve it from a Jellyfin client that is already signed in:'
    Show-JfLine '  open your user menu (profile icon) > Quick Connect, enter the code, and authorize.'
    Show-JfLine 'Waiting for approval. Press Esc or q to cancel.'

    $deadline = [DateTime]::UtcNow.AddMinutes(5)
    $approved = $false
    $outcome = 'Timed out waiting for Quick Connect approval.'
    try {
        while ([DateTime]::UtcNow -lt $deadline) {
            $left = $deadline - [DateTime]::UtcNow
            Show-JfLine ("`r  waiting {0}:{1:00} left " -f [int][math]::Floor($left.TotalMinutes), $left.Seconds) -NoNewline
            $key = Wait-JfKey -Milliseconds 3000
            if ($key -and ($key.Key -eq [ConsoleKey]::Escape -or $key.KeyChar -in 'q', 'Q')) {
                $outcome = 'Quick Connect cancelled.'
                break
            }
            try {
                $state = Invoke-JfApi -Path '/QuickConnect/Connect' -Query @{ secret = $secret } -Anonymous
            }
            catch [JfException] {
                if ($_.Exception.StatusCode -ne 404) { throw }
                $outcome = 'The Quick Connect code expired. Start again with: jf -Login'
                break
            }
            if (Get-JfProp $state 'Authenticated' -Default $false) { $approved = $true; break }
        }
    }
    finally {
        Show-JfLine   # end the "waiting..." status line
    }
    if (-not $approved) {
        Show-JfWarning $outcome
        return $null
    }
    Invoke-JfApi -Method POST -Path '/Users/AuthenticateWithQuickConnect' -Body @{ Secret = $secret } -Anonymous
}

function Invoke-JfPasswordLogin {
    <#
    .SYNOPSIS
        Username and password sign-in. The password is read as a SecureString and turned into
        plain text only in memory, right before the request; it is never logged or stored.
        Returns the AuthenticationResult, or $null if no username was given.
    #>
    $default = $script:Jf.Config.UserName
    $prompt = if ($default) { "Username [$default]" } else { 'Username' }
    $user = Read-Host -Prompt $prompt
    if ([string]::IsNullOrWhiteSpace($user)) { $user = $default }
    if ([string]::IsNullOrWhiteSpace($user)) { return $null }

    $uri = [uri]$script:Jf.ServerUrl
    if ($uri.Scheme -eq 'http' -and -not (Test-JfLocalAddress -HostName $uri.Host)) {
        Show-JfWarning "Warning: $($uri.Host) is reached over plain http://, so your password travels unencrypted."
        Show-JfWarning 'Prefer https://, or use Quick Connect instead.'
    }
    $secure = Read-Host -Prompt 'Password' -AsSecureString
    try {
        $body = @{ Username = $user.Trim(); Pw = [System.Net.NetworkCredential]::new('', $secure).Password }
        return Invoke-JfApi -Method POST -Path '/Users/AuthenticateByName' -Body $body -Anonymous
    }
    finally {
        $body = $null
        $secure.Dispose()
    }
}

function Save-JfLogin {
    <#
    .SYNOPSIS
        Stores the result of a successful sign-in in memory and (encrypted) in the config.
    #>
    param([Parameter(Mandatory)][object]$Auth)
    $token = [string](Get-JfProp $Auth 'AccessToken' -Default '')
    if (-not $token) { throw [JfException]::new('The server did not return an access token.') }
    $script:Jf.Token = $token
    $script:Jf.TokenFromEnv = $false
    $script:Jf.UserId = [string](Get-JfProp $Auth 'User.Id' -Default '')
    $script:Jf.UserName = [string](Get-JfProp $Auth 'User.Name' -Default '')
    if ($script:Jf.ServerFromEnv) {
        Show-JfWarning 'JF_SERVER is set, so this token is kept for this run only (not saved).'
        return
    }
    $config = $script:Jf.Config
    $protected = Protect-JfToken -Token $token
    $config.ServerUrl = $script:Jf.ServerUrl
    $config.AccessToken = $protected.Value
    $config.TokenProtection = $protected.Protection
    $config.UserId = $script:Jf.UserId
    $config.UserName = $script:Jf.UserName
    Save-JfConfig -Config $config -Path $script:Jf.ConfigPath
}

function Request-JfServerUrl {
    <#
    .SYNOPSIS
        Asks for the server URL until a reachable Jellyfin server answers, then saves it.
    #>
    while ($true) {
        $answer = Read-Host -Prompt 'Jellyfin server URL (for example https://jellyfin.example.com)'
        if ([string]::IsNullOrWhiteSpace($answer)) { throw [JfException]::new('No server URL given.') }
        try {
            $url = ConvertTo-JfServerUrl $answer
            $info = Test-JfServer -Url $url
            $script:Jf.ServerUrl = $info.Url
            if (-not $script:Jf.ServerFromEnv) {
                $script:Jf.Config.ServerUrl = $info.Url
                Save-JfConfig -Config $script:Jf.Config -Path $script:Jf.ConfigPath
            }
            return $info
        }
        catch [JfException] {
            Show-JfWarning $_.Exception.Message
        }
    }
}

function Invoke-JfLogin {
    <#
    .SYNOPSIS
        Interactive sign-in: asks for the server if needed, offers Quick Connect (when the
        server has it enabled) or username and password, then saves the token.
    #>
    if ([Console]::IsInputRedirected) {
        throw [JfException]::new('Signing in needs an interactive terminal. Run: jf -Login')
    }
    if ($script:Jf.ServerUrl) {
        $info = Test-JfServer -Url $script:Jf.ServerUrl
        if ($info.Url -ne $script:Jf.ServerUrl) {
            $script:Jf.ServerUrl = $info.Url
            if (-not $script:Jf.ServerFromEnv) { $script:Jf.Config.ServerUrl = $info.Url }
        }
    }
    else {
        $info = Request-JfServerUrl
    }
    $s = $script:Jf.Style
    Show-JfLine ("Signing in to {0}{1}{2} (Jellyfin {3}) at {4}" -f $s.Bold, $info.Name, $s.Reset, $info.Version, $script:Jf.ServerUrl)

    $quickConnect = $false
    try { $quickConnect = [bool](Invoke-JfApi -Path '/QuickConnect/Enabled' -Anonymous) }
    catch [JfException] { Show-JfTrace "Quick Connect check failed: $($_.Exception.Message)" }

    $methods = [System.Collections.Generic.List[string]]::new()
    if ($quickConnect) { $methods.Add('Quick Connect: approve from another signed-in device (no password typed)') }
    $methods.Add('Username and password')

    $retryPassword = $false
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        if ($retryPassword) {
            $useQuickConnect = $false
        }
        else {
            $pick = Read-JfChoice -Title 'How do you want to sign in?' -Option $methods.ToArray() -Default 0
            if ($pick -lt 0) { throw [JfException]::new('Sign-in cancelled.') }
            $useQuickConnect = $quickConnect -and $pick -eq 0
        }
        $retryPassword = $false
        try {
            $auth = if ($useQuickConnect) { Invoke-JfQuickConnect } else { Invoke-JfPasswordLogin }
        }
        catch [JfException] {
            if (-not $useQuickConnect -and $_.Exception.StatusCode -in 401, 403) {
                Show-JfWarning 'Sign-in failed: wrong username or password.'
                $retryPassword = $true
                continue
            }
            throw
        }
        if ($auth) {
            Save-JfLogin -Auth $auth
            Show-JfSuccess ("Signed in as {0} on {1}." -f $script:Jf.UserName, $info.Name)
            return
        }
    }
    throw [JfException]::new('Sign-in failed.')
}

function Invoke-JfLogout {
    <#
    .SYNOPSIS
        Revokes the token on the server (POST /Sessions/Logout) and removes it from the config.
    #>
    $revoked = $false
    if ($script:Jf.Token -and $script:Jf.ServerUrl) {
        try {
            $null = Invoke-JfApi -Method POST -Path '/Sessions/Logout' -NoReauth
            $revoked = $true
        }
        catch [JfException] {
            if ($_.Exception.StatusCode -eq 401) { $revoked = $true }   # already invalid
            else { Show-JfWarning "Could not revoke the token on the server: $($_.Exception.Message)" }
        }
    }
    else {
        Show-JfLine 'You are not signed in.'
    }
    $hadEnvToken = $script:Jf.TokenFromEnv
    $script:Jf.Token = ''
    $config = $script:Jf.Config
    if ($config.AccessToken) {
        $config.AccessToken = ''
        $config.TokenProtection = ''
        Save-JfConfig -Config $config -Path $script:Jf.ConfigPath
    }
    if ($revoked) { Show-JfSuccess 'Signed out: the token was revoked on the server and removed from the config.' }
    if ($hadEnvToken) { Show-JfWarning 'JF_TOKEN is still set in your environment; remove it to stay signed out.' }
}

function Confirm-JfSession {
    <#
    .SYNOPSIS
        Checks the token with GET /Users/Me (a 401 triggers the sign-in flow) and records the
        user id and name.
    #>
    try {
        $me = Invoke-JfApi -Path '/Users/Me'
    }
    catch [JfException] {
        if ($script:Jf.TokenFromEnv -and $_.Exception.StatusCode -in 400, 404) {
            throw [JfException]::new('JF_TOKEN must be a user access token (from jf -Login), not a server API key.')
        }
        throw
    }
    $script:Jf.UserId = [string](Get-JfProp $me 'Id' -Default '')
    $script:Jf.UserName = [string](Get-JfProp $me 'Name' -Default '')
    $config = $script:Jf.Config
    $persist = -not $script:Jf.ServerFromEnv -and -not $script:Jf.TokenFromEnv
    if ($persist -and ($config.UserId -ne $script:Jf.UserId -or $config.UserName -ne $script:Jf.UserName)) {
        $config.UserId = $script:Jf.UserId
        $config.UserName = $script:Jf.UserName
        Save-JfConfig -Config $config -Path $script:Jf.ConfigPath
    }
    $me
}

#endregion

#region External tools (mpv, fzf) ----------------------------------------------------------

function Resolve-JfToolPath {
    <#
    .SYNOPSIS
        Follows symlinks (winget Links) and scoop shims (shims\<app>.exe + <app>.shim) to the
        real executable, so jf starts the real program instead of a launcher.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $resolved = $Path
    try {
        $target = [System.IO.File]::ResolveLinkTarget($resolved, $true)
        if ($target -and $target.Exists) { $resolved = $target.FullName }
    }
    catch {
        Show-JfTrace "Could not resolve link $resolved"
    }
    $shim = [System.IO.Path]::ChangeExtension($resolved, '.shim')
    if ((Split-Path -Leaf (Split-Path -Parent $resolved)) -eq 'shims' -and (Test-Path -LiteralPath $shim -PathType Leaf)) {
        foreach ($line in [System.IO.File]::ReadAllLines($shim)) {
            if ($line -match '^\s*path\s*=\s*"?(.+?)"?\s*$') {
                if (Test-Path -LiteralPath $Matches[1] -PathType Leaf) { $resolved = $Matches[1] }
                break
            }
        }
    }
    $resolved
}

function Get-JfToolCandidate {
    <#
    .SYNOPSIS
        Lists places where mpv or fzf may already be installed: PATH, scoop (user and global,
        even when not on PATH), winget, Program Files, Chocolatey, Homebrew and system dirs.
    #>
    param([Parameter(Mandatory)][ValidateSet('mpv', 'fzf')][string]$Name)
    foreach ($cmd in @(Get-Command -Name $Name -CommandType Application -All -ErrorAction SilentlyContinue)) {
        $cmd.Source
    }
    if ($IsWindows) {
        $scoopRoots = @($env:SCOOP, (Join-Path $HOME 'scoop'), $env:SCOOP_GLOBAL, (Join-Path $env:ProgramData 'scoop')) |
            Where-Object { $_ } | Select-Object -Unique
        foreach ($root in $scoopRoots) { Join-Path $root "apps\$Name\current\$Name.exe" }
        Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Links\$Name.exe"
        if ($Name -eq 'mpv') {
            Join-Path $env:ProgramFiles 'mpv\mpv.exe'
            Join-Path $env:LOCALAPPDATA 'Programs\mpv\mpv.exe'
        }
        foreach ($dir in @((Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'), (Join-Path $env:ProgramData 'chocolatey\lib'))) {
            if (Test-Path -LiteralPath $dir) {
                Get-ChildItem -LiteralPath $dir -Directory -Filter "*$Name*" -ErrorAction SilentlyContinue |
                    Get-ChildItem -Recurse -Filter "$Name.exe" -File -ErrorAction SilentlyContinue |
                    Select-Object -ExpandProperty FullName
            }
        }
    }
    else {
        foreach ($dir in '/opt/homebrew/bin', '/usr/local/bin', '/usr/bin', '/snap/bin') { Join-Path $dir $Name }
        if ($Name -eq 'mpv') { '/Applications/mpv.app/Contents/MacOS/mpv' }
    }
}

function Find-JfTool {
    <#
    .SYNOPSIS
        Finds an existing mpv or fzf. Returns the real executable path, or $null.
    .DESCRIPTION
        -Override (MpvPath from the config) wins. Otherwise the first existing candidate is
        used. On Windows mpv.exe is preferred over mpv.com: the .com console wrapper shares the
        terminal and would fight jf for key presses.
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('mpv', 'fzf')][string]$Name,
        [AllowEmptyString()][string]$Override
    )
    $candidates = @()
    if ($Override) {
        $expanded = [Environment]::ExpandEnvironmentVariables($Override)
        if (Test-Path -LiteralPath $expanded -PathType Leaf) { $candidates = @($expanded) }
        else { Show-JfWarning "The configured path for $Name does not exist: $Override. Looking for $Name elsewhere." }
    }
    if ($candidates.Count -eq 0) { $candidates = @(Get-JfToolCandidate -Name $Name) }
    foreach ($candidate in $candidates) {
        if (-not $candidate -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
        $real = Resolve-JfToolPath $candidate
        if ($IsWindows -and $Name -eq 'mpv' -and $real -notlike '*.exe') {
            $exe = Join-Path (Split-Path -Parent $real) 'mpv.exe'
            if (Test-Path -LiteralPath $exe -PathType Leaf) { $real = $exe }
            else { continue }   # a lone mpv.com would share the terminal with jf
        }
        return $real
    }
    $null
}

function Get-JfInstallHint {
    <#
    .SYNOPSIS
        Returns install command(s) for a missing tool, using the package manager already present
        (scoop first on Windows, then winget; Homebrew on macOS).
    #>
    param([Parameter(Mandatory)][ValidateSet('mpv', 'fzf')][string]$Name)
    if ($IsWindows) {
        if (Get-Command -Name scoop -ErrorAction SilentlyContinue) {
            if ($Name -eq 'mpv') { return 'scoop bucket add extras', 'scoop install mpv' }
            return "scoop install $Name"
        }
        if (Get-Command -Name winget -ErrorAction SilentlyContinue) {
            $id = if ($Name -eq 'mpv') { 'shinchiro.mpv' } else { 'junegunn.fzf' }
            return "winget install --id $id --exact"
        }
        return "Install $Name and put it on PATH."
    }
    if ($IsMacOS) { return "brew install $Name" }
    "Install $Name with your package manager, for example: sudo apt install $Name"
}

function Get-JfFzfVersion {
    <#
    .SYNOPSIS
        Returns fzf's version as [version], or $null if it cannot be read.
    #>
    param([Parameter(Mandatory)][string]$Path)
    try {
        $text = (& $Path --version 2>$null | Select-Object -First 1)
        if ("$text" -match '^(\d+\.\d+(\.\d+)?)') { return [version]$Matches[1] }
    }
    catch {
        Show-JfTrace "fzf --version failed: $($_.Exception.Message)"
    }
    $null
}

#endregion

#region Display formats --------------------------------------------------------------------

function ConvertTo-JfPlainText {
    <#
    .SYNOPSIS
        Makes server text safe for one terminal line: control characters (tabs, newlines, escape
        codes) become spaces, so a title can neither break the fzf line format nor the terminal.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Text)
    [regex]::Replace("$Text", '[\x00-\x1f\x7f-\x9f]+', ' ').Trim()
}

function Format-JfDuration {
    <#
    .SYNOPSIS
        Formats ticks as a rounded duration: '24m' or '1h 52m'. Returns '' when unknown.
    #>
    param([long]$Ticks)
    if ($Ticks -le 0) { return '' }
    $minutes = [int][math]::Round($Ticks / ($script:TicksPerSecond * 60), [MidpointRounding]::AwayFromZero)
    if ($minutes -lt 1) { $minutes = 1 }
    if ($minutes -lt 60) { return "${minutes}m" }
    '{0}h {1}m' -f [int][math]::Floor($minutes / 60), ($minutes % 60)
}

function Format-JfPosition {
    <#
    .SYNOPSIS
        Formats ticks as a position: 'mm:ss' or 'h:mm:ss'.
    #>
    param([long]$Ticks)
    $total = [long][math]::Floor([math]::Max(0L, $Ticks) / $script:TicksPerSecond)
    $hours = [long][math]::Floor($total / 3600)
    $minutes = [long][math]::Floor(($total % 3600) / 60)
    $seconds = $total % 60
    if ($hours -gt 0) { return '{0}:{1:00}:{2:00}' -f $hours, $minutes, $seconds }
    '{0:00}:{1:00}' -f $minutes, $seconds
}

function Get-JfWatchState {
    <#
    .SYNOPSIS
        Summarizes UserData: State (Watched, InProgress, Unwatched), Position, RunTime, Percent.
        Works for episodes and movies, and for series and seasons (partly watched = InProgress).
    #>
    param([Parameter(Mandatory)][object]$Item)
    $position = [long](Get-JfProp $Item 'UserData.PlaybackPositionTicks' -Default 0)
    $runTime = [long](Get-JfProp $Item 'RunTimeTicks' -Default 0)
    $percent = [double](Get-JfProp $Item 'UserData.PlayedPercentage' -Default 0)
    if ($percent -le 0 -and $position -gt 0 -and $runTime -gt 0) { $percent = 100.0 * $position / $runTime }
    $state = 'Unwatched'
    # Rewatching is set by Get-JfFeed: watched before, and now partly watched again.
    if ((Get-JfProp $Item 'UserData.Played' -Default $false) -and -not (Get-JfProp $Item 'Rewatching' -Default $false)) { $state = 'Watched' }
    elseif ($position -gt 0 -or $percent -gt 0) { $state = 'InProgress' }
    [pscustomobject]@{
        State    = $state
        Position = $position
        RunTime  = $runTime
        Percent  = [int][math]::Floor([math]::Min(100.0, $percent))   # 100.0: an int would round first
    }
}

function Get-JfEpisodeCode {
    <#
    .SYNOPSIS
        Returns 'S01E03', 'S01E03-E04' (double episode) or 'S01E??' (unknown number). Without a
        season number (seasons that only have a name) it is just 'E03'.
    #>
    param([Parameter(Mandatory)][object]$Item, [int]$Width = 2)
    $season = Get-JfProp $Item 'ParentIndexNumber'
    $number = Get-JfProp $Item 'IndexNumber'
    $last = Get-JfProp $Item 'IndexNumberEnd'
    $code = if ($null -eq $season) { '' } else { 'S{0:00}' -f [int]$season }
    if ($null -eq $number) {
        if (-not $code) { return '' }
        return $code + 'E' + ('?' * $Width)
    }
    $code += 'E' + "$number".PadLeft($Width, '0')
    if ($null -ne $last -and [int]$last -gt [int]$number) { $code += '-E' + "$last".PadLeft($Width, '0') }
    $code
}

function Get-JfEpisodeWidth {
    <#
    .SYNOPSIS
        Digits to pad episode numbers to: 2, or more when a season goes past episode 99.
    #>
    param([AllowEmptyCollection()][object[]]$Items)
    $max = 0
    foreach ($item in $Items) {
        foreach ($field in 'IndexNumber', 'IndexNumberEnd') {
            $max = [math]::Max($max, [int](Get-JfProp $item $field -Default 0))
        }
    }
    [math]::Max(2, "$max".Length)
}

function Get-JfItemTitle {
    <#
    .SYNOPSIS
        Returns the plain title: 'Name (2023)' for series and movies, the season name ('Specials'
        for season 0), or the episode title ('Episode 3' when it has none).
    #>
    param([Parameter(Mandatory)][object]$Item)
    $name = ConvertTo-JfPlainText (Get-JfProp $Item 'Name' -Default '')
    $number = Get-JfProp $Item 'IndexNumber'
    switch (Get-JfProp $Item 'Type' -Default '') {
        'Episode' {
            if ($name) { return $name }
            return "Episode $number".Trim()
        }
        'Season' {
            if ($number -eq 0 -and $null -ne $number) { return 'Specials' }
            if ($name) { return $name }
            return "Season $number".Trim()
        }
    }
    if (-not $name) { $name = 'Untitled' }
    $year = Get-JfProp $Item 'ProductionYear'
    if ($year -and -not $name.EndsWith("($year)")) { return "$name ($year)" }
    $name
}

function Format-JfCount {
    <#
    .SYNOPSIS
        Returns '1 season' or '3 seasons'.
    #>
    param([int]$Count, [string]$Singular, [string]$Plural)
    if ($Count -eq 1) { "1 $Singular" } else { "$Count $Plural" }
}

function Format-JfItemLabel {
    <#
    .SYNOPSIS
        Builds the coloured one-line label for a series, season, episode or movie.
    .DESCRIPTION
        Watched items are dim, items in progress green, unwatched titles bold.
        -WithSeries is for mixed lists: 'Show Name - S01E04 Episode Title | > 45%'.
    #>
    param(
        [Parameter(Mandatory)][object]$Item,
        [int]$EpisodeWidth = 2,
        [switch]$WithSeries
    )
    $sym = $script:Jf.Sym
    $dot = " $($sym.Dot) "
    $watch = Get-JfWatchState $Item
    $type = Get-JfProp $Item 'Type' -Default ''
    $title = Get-JfItemTitle $Item
    $duration = Format-JfDuration $watch.RunTime
    $percent = "$($sym.Play) $([math]::Max(1, $watch.Percent))%"
    $detail = ''

    if ($type -in 'Series', 'Season') {
        $children = [int](Get-JfProp $Item 'ChildCount' -Default 0)
        $unwatched = [int](Get-JfProp $Item 'UserData.UnplayedItemCount' -Default 0)
        $bits = @(
            if ($children -gt 0) {
                if ($type -eq 'Series') { Format-JfCount -Count $children -Singular 'season' -Plural 'seasons' }
                else { Format-JfCount -Count $children -Singular 'ep' -Plural 'eps' }
            }
            $new = [int](Get-JfProp $Item 'NewEpisodeCount' -Default 0)
            if ($new -gt 0) { Format-JfCount -Count $new -Singular 'new episode' -Plural 'new episodes' }
            if ($watch.State -eq 'Watched') { $sym.Check }
            elseif ($unwatched -gt 0) { "$unwatched unwatched" }
        )
        if ($bits) { $detail = $dot + ($bits -join $dot) }
    }
    elseif ($type -eq 'Episode') {
        $code = Get-JfEpisodeCode $Item -Width $EpisodeWidth
        if ($WithSeries) {
            $series = ConvertTo-JfPlainText (Get-JfProp $Item 'SeriesName' -Default '')
            $title = (@($code, $title) | Where-Object { $_ }) -join ' '
            if ($series) { $title = "$series $($sym.Dash) $title" }
            if ($watch.State -eq 'InProgress') { $detail = $dot + $percent }
            elseif ($watch.State -eq 'Watched') { $detail = $dot + $sym.Check }
        }
        else {
            $title = (@($code, $title) | Where-Object { $_ }) -join '  '
            if ($watch.State -eq 'InProgress') {
                $detail = " $dot$($sym.Play) $(Format-JfPosition $watch.Position)"
                if ($watch.RunTime -gt 0) { $detail += " / $(Format-JfPosition $watch.RunTime)" }
            }
            else {
                if ($duration) { $detail = " $dot$duration" }
                if ($watch.State -eq 'Watched') { $detail += "  $($sym.Check)" }
            }
        }
    }
    else {
        $bits = @(
            if ($duration -and -not $WithSeries) { $duration }
            if ($watch.State -eq 'InProgress') { $percent }
            elseif ($watch.State -eq 'Watched') { $sym.Check }
        )
        if ($bits) { $detail = $dot + ($bits -join $dot) }
    }

    $s = $script:Jf.Style
    switch ($watch.State) {
        'Watched' { return "$($s.Dim)$title$detail$($s.Reset)" }
        'InProgress' { return "$($s.Green)$title$detail$($s.Reset)" }
    }
    "$($s.Bold)$title$($s.Reset)$detail"
}

function Test-JfSpoiler {
    <#
    .SYNOPSIS
        True for an episode that was not watched yet, when HideSpoilers is on. Its description
        and its picture are hidden then.
    #>
    param([Parameter(Mandatory)][object]$Item)
    $script:Jf.Config.HideSpoilers -and (Get-JfProp $Item 'Type') -eq 'Episode' -and (Get-JfWatchState $Item).State -eq 'Unwatched'
}

function Get-JfPreviewText {
    <#
    .SYNOPSIS
        Builds the preview pane text: title, year, runtime, rating, genres, state, overview.
    #>
    param([Parameter(Mandatory)][object]$Item)
    $s = $script:Jf.Style
    $sym = $script:Jf.Sym
    $dot = " $($sym.Dot) "
    $type = Get-JfProp $Item 'Type' -Default ''
    $watch = Get-JfWatchState $Item
    $lines = [System.Collections.Generic.List[string]]::new()

    $title = Get-JfItemTitle $Item
    if ($type -eq 'Episode') {
        $series = ConvertTo-JfPlainText (Get-JfProp $Item 'SeriesName' -Default '')
        if ($series) { $lines.Add("$($s.Dim)$series$($s.Reset)") }
        $title = (@((Get-JfEpisodeCode $Item), $title) | Where-Object { $_ }) -join '  '
    }
    $lines.Add("$($s.Bold)$title$($s.Reset)")

    $facts = @(
        $year = Get-JfProp $Item 'ProductionYear'
        if ($year -and $type -eq 'Episode') { "$year" }   # other titles already include it
        Format-JfDuration $watch.RunTime
        $rating = Get-JfProp $Item 'CommunityRating'
        if ($rating) { 'rated ' + ([double]$rating).ToString('0.0', [cultureinfo]::InvariantCulture) }
        ConvertTo-JfPlainText (Get-JfProp $Item 'OfficialRating' -Default '')
    ) | Where-Object { $_ }
    if ($facts) { $lines.Add($facts -join $dot) }
    # No @() around Get-JfProp: it returns an array as one object, which @() would nest.
    $genres = (Get-JfProp $Item 'Genres' -Default @()) | ForEach-Object { ConvertTo-JfPlainText $_ } | Where-Object { $_ }
    if ($genres) { $lines.Add($genres -join ', ') }

    if ($type -in 'Series', 'Season') {
        $unwatched = [int](Get-JfProp $Item 'UserData.UnplayedItemCount' -Default 0)
        $total = [int](Get-JfProp $Item 'RecursiveItemCount' -Default (Get-JfProp $Item 'ChildCount' -Default 0))
        if ($watch.State -eq 'Watched') { $lines.Add("$($s.Green)$($sym.Check) all watched$($s.Reset)") }
        elseif ($total -gt 0) { $lines.Add("$unwatched of $(Format-JfCount -Count $total -Singular 'episode' -Plural 'episodes') unwatched") }
    }
    elseif ($watch.State -eq 'Watched') { $lines.Add("$($s.Green)$($sym.Check) watched$($s.Reset)") }
    elseif ($watch.State -eq 'InProgress') {
        $text = "$($sym.Play) $(Format-JfPosition $watch.Position)"
        if ($watch.RunTime -gt 0) { $text += " / $(Format-JfPosition $watch.RunTime) ($($watch.Percent)%)" }
        $lines.Add("$($s.Green)$text$($s.Reset)")
    }
    else { $lines.Add('not watched') }

    $overview = [string](Get-JfProp $Item 'Overview' -Default '')
    if ($overview -and (Test-JfSpoiler $Item)) { $overview = $script:HiddenStory }
    $overview = $overview -replace '\r\n?', "`n" -replace '(?i)<br\s*/?>', "`n" -replace '<[^>]+>', ''
    $paragraphs = $overview.Split("`n") | ForEach-Object { ConvertTo-JfPlainText $_ } | Where-Object { $_ }
    foreach ($paragraph in $paragraphs) {
        $lines.Add('')
        $lines.Add($paragraph)
    }
    $lines -join "`n"
}

#endregion

#region Posters (sixel images in the preview pane) ------------------------------------------

function Get-JfPosterSource {
    <#
    .SYNOPSIS
        Returns the C# code that turns posters into sixel and loads them in the background.
    .DESCRIPTION
        C#, because PowerShell needs seconds per picture, and because the posters have to load
        while fzf runs.
    #>
    @'
using System;
using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Net.Http;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

public static class JfSixel
{
    // Turns a PNG into sixel, the image format terminals understand.
    public static string Encode(byte[] png)
    {
        int width, height;
        int[] pixels = ReadPng(png, out width, out height);
        var palette = GetPalette(pixels, 255);
        return Write(ToPalette(pixels, width, height, palette), width, height, palette);
    }

    // Reads the kind of PNG Jellyfin sends (8 bits per channel, not interlaced) without needing
    // a graphics library. Transparent parts become black.
    private static int[] ReadPng(byte[] png, out int width, out int height)
    {
        width = BinaryPrimitives.ReadInt32BigEndian(png.AsSpan(16));
        height = BinaryPrimitives.ReadInt32BigEndian(png.AsSpan(20));
        int channels = png[25] == 6 ? 4 : png[25] == 2 ? 3 : png[25] == 4 ? 2 : png[25] == 0 ? 1 : 0;
        if (png[24] != 8 || channels == 0 || png[28] != 0 || width < 1 || height < 1 || width > 2000 || height > 2000)
            throw new InvalidDataException("Unsupported PNG");
        var packed = new MemoryStream();
        for (int at = 8; at + 12 <= png.Length;)
        {
            int length = BinaryPrimitives.ReadInt32BigEndian(png.AsSpan(at));
            if (png[at + 4] == 'I' && png[at + 5] == 'D') packed.Write(png, at + 8, length);
            at += 12 + length;
        }
        packed.Position = 0;
        int stride = width * channels;
        byte[] row = new byte[stride], above = new byte[stride];
        var pixels = new int[width * height];
        using (var data = new ZLibStream(packed, CompressionMode.Decompress))
            for (int y = 0; y < height; y++)
            {
                int filter = data.ReadByte();
                data.ReadExactly(row, 0, stride);
                for (int i = 0; i < stride; i++)
                {
                    int left = i >= channels ? row[i - channels] : 0, up = above[i], corner = i >= channels ? above[i - channels] : 0;
                    int add = filter == 1 ? left : filter == 2 ? up : filter == 3 ? (left + up) / 2 : 0;
                    if (filter == 4)
                    {
                        int dl = Math.Abs(up - corner), du = Math.Abs(left - corner), dc = Math.Abs(left + up - 2 * corner);
                        add = dl <= du && dl <= dc ? left : du <= dc ? up : corner;
                    }
                    row[i] += (byte)add;
                }
                for (int x = 0; x < width; x++)
                {
                    int i = x * channels, alpha = channels % 2 == 0 ? row[i + channels - 1] : 255;
                    int r = row[i], g = channels > 2 ? row[i + 1] : r, b = channels > 2 ? row[i + 2] : r;
                    pixels[y * width + x] = r * alpha / 255 << 16 | g * alpha / 255 << 8 | b * alpha / 255;
                }
                var swap = above; above = row; row = swap;
            }
        return pixels;
    }

    // Median cut: keep splitting the group of colours that matters most, then average each group.
    private static List<int[]> GetPalette(int[] pixels, int size)
    {
        var count = new int[32768];
        foreach (int p in pixels) count[Index(p >> 16 & 255, p >> 8 & 255, p & 255)]++;
        var all = new List<int>();
        for (int i = 0; i < count.Length; i++) if (count[i] > 0) all.Add(i);
        var groups = new List<List<int>> { all };
        while (groups.Count < size)
        {
            int best = -1, bestShift = 0;
            double bestScore = 0;
            for (int g = 0; g < groups.Count; g++)
            {
                if (groups[g].Count < 2) continue;
                long total = 0;
                foreach (int c in groups[g]) total += count[c];
                for (int shift = 0; shift <= 10; shift += 5)
                {
                    int low = 31, high = 0;
                    foreach (int c in groups[g]) { int v = c >> shift & 31; low = Math.Min(low, v); high = Math.Max(high, v); }
                    double score = (high - low) * Math.Sqrt(total);
                    if (score > bestScore) { bestScore = score; best = g; bestShift = shift; }
                }
            }
            if (best < 0) break;
            var group = groups[best];
            group.Sort((a, b) => (a >> bestShift & 31).CompareTo(b >> bestShift & 31));
            long half = 0, sum = 0;
            foreach (int c in group) half += count[c];
            half /= 2;
            int cut = 0;
            while (cut < group.Count - 1 && sum + count[group[cut]] <= half) sum += count[group[cut++]];
            cut = Math.Max(1, cut);
            groups.Add(group.GetRange(cut, group.Count - cut));
            group.RemoveRange(cut, group.Count - cut);
        }
        var palette = new List<int[]>();
        foreach (var group in groups)
        {
            long r = 0, g = 0, b = 0, n = 0;
            foreach (int c in group) { long k = count[c]; n += k; r += k * (c >> 10); g += k * (c >> 5 & 31); b += k * (c & 31); }
            palette.Add(new[] { (int)(r * 255 / (n * 31)), (int)(g * 255 / (n * 31)), (int)(b * 255 / (n * 31)) });
        }
        return palette;
    }

    private static int Index(int r, int g, int b) { return r >> 3 << 10 | g >> 3 << 5 | b >> 3; }

    // Floyd-Steinberg: spreads each pixel's rounding error, which hides the limited colours.
    private static byte[] ToPalette(int[] pixels, int width, int height, List<int[]> palette)
    {
        var result = new byte[pixels.Length];
        var nearest = new int[32768];
        Array.Fill(nearest, -1);
        var error = new int[(width + 2) * 3];
        for (int y = 0; y < height; y++)
        {
            var next = new int[error.Length];
            var right = new int[3];
            for (int x = 0; x < width; x++)
            {
                int p = pixels[y * width + x], at = (x + 1) * 3;
                var want = new int[3];
                for (int c = 0; c < 3; c++) want[c] = Math.Clamp((p >> (16 - 8 * c) & 255) + (error[at + c] + right[c]) / 16, 0, 255);
                int key = Index(want[0], want[1], want[2]);
                if (nearest[key] < 0)
                {
                    int bestDistance = int.MaxValue;
                    for (int i = 0; i < palette.Count; i++)
                    {
                        int dr = want[0] - palette[i][0], dg = want[1] - palette[i][1], db = want[2] - palette[i][2];
                        int distance = 2 * dr * dr + 4 * dg * dg + 3 * db * db;
                        if (distance < bestDistance) { bestDistance = distance; nearest[key] = i; }
                    }
                }
                int chosen = nearest[key];
                result[y * width + x] = (byte)chosen;
                for (int c = 0; c < 3; c++)
                {
                    int e = want[c] - palette[chosen][c];
                    right[c] = e * 7;
                    next[at - 3 + c] += e * 3;
                    next[at + c] += e * 5;
                    next[at + 3 + c] += e;
                }
            }
            error = next;
        }
        return result;
    }

    private static string Write(byte[] image, int width, int height, List<int[]> palette)
    {
        var text = new StringBuilder("\x1bP0;1;q\"1;1;" + width + ";" + height);
        for (int i = 0; i < palette.Count; i++)
            text.Append('#').Append(i).Append(";2;").Append((palette[i][0] * 100 + 127) / 255).Append(';')
                .Append((palette[i][1] * 100 + 127) / 255).Append(';').Append((palette[i][2] * 100 + 127) / 255);
        for (int top = 0; top < height; top += 6)
        {
            // One row of characters holds six rows of pixels, and is written once per colour.
            var bands = new SortedDictionary<int, byte[]>();
            for (int y = top; y < Math.Min(top + 6, height); y++)
                for (int x = 0; x < width; x++)
                {
                    int colour = image[y * width + x];
                    byte[] band;
                    if (!bands.TryGetValue(colour, out band)) bands[colour] = band = new byte[width];
                    band[x] |= (byte)(1 << y - top);
                }
            foreach (var band in bands)
            {
                text.Append('#').Append(band.Key);
                for (int x = 0; x < width;)
                {
                    int run = 1;
                    while (x + run < width && band.Value[x + run] == band.Value[x]) run++;
                    char c = (char)(63 + band.Value[x]);
                    if (x + run < width || c != '?')   // empty space at the end needs no writing
                    {
                        if (run > 3) text.Append('!').Append(run).Append(c); else text.Append(c, run);
                    }
                    x += run;
                }
                text.Append('$');
            }
            text.Append('-');
        }
        return text.Append("\x1b\\").ToString();
    }
}

// Loads the posters around the cursor of one fzf menu in the background. Each finished poster
// goes into that item's preview file, and fzf is told to show the file again.
public sealed class JfPosterLoader : IDisposable
{
    private static readonly ConcurrentDictionary<string, string> Done = new ConcurrentDictionary<string, string>();
    private static readonly int[] Order = { 0, 1, 2, 3, -1, 4, 5, 6, -2, 7, 8 };
    private readonly CancellationTokenSource stop = new CancellationTokenSource();
    private readonly List<Task> loads = new List<Task>();
    private readonly HttpClient client;
    private readonly string folder;
    private readonly string[] urls;
    private readonly bool[] asked;
    private readonly int line;
    private readonly Task watcher;
    private int current, busy;

    // line: the line in the preview text that takes the poster, which is drawn above it.
    public JfPosterLoader(HttpClient client, string folder, string[] urls, int line, int first)
    {
        this.client = client;
        this.folder = folder;
        this.urls = urls;
        this.line = line;
        asked = new bool[urls.Length];
        current = first;
        foreach (int offset in Order)
        {
            string sixel;
            int i = first + offset;
            if (!Wanted(i) || !Done.TryGetValue(urls[i], out sixel)) continue;
            asked[i] = true;
            Put(i, sixel);
        }
        watcher = Task.Run(Watch);
    }

    private bool Wanted(int i) { return i >= 0 && i < urls.Length && !asked[i] && !string.IsNullOrEmpty(urls[i]); }

    private async Task Watch()
    {
        try
        {
            while (true)
            {
                current = GetCurrent();
                foreach (int offset in Order)
                {
                    int i = current + offset;
                    if (!Wanted(i) || offset != 0 && Volatile.Read(ref busy) >= 4) continue;
                    asked[i] = true;
                    Interlocked.Increment(ref busy);
                    loads.Add(Task.Run(() => Load(i)));
                }
                await Task.Delay(30, stop.Token).ConfigureAwait(false);
            }
        }
        catch (OperationCanceledException) { }
    }

    private async Task Load(int i)
    {
        try
        {
            string sixel;
            if (!Done.TryGetValue(urls[i], out sixel))
            {
                using (var limit = CancellationTokenSource.CreateLinkedTokenSource(stop.Token))
                {
                    limit.CancelAfter(15000);
                    sixel = JfSixel.Encode(await client.GetByteArrayAsync(urls[i], limit.Token).ConfigureAwait(false));
                }
                if (Done.Count >= 200) Done.Clear();
                Done[urls[i]] = sixel;
            }
            stop.Token.ThrowIfCancellationRequested();
            Put(i, sixel);
            if (i == GetCurrent()) Refresh();
        }
        catch (Exception) { }   // no poster, then: the text is already there
        finally { Interlocked.Decrement(ref busy); }
    }

    // The preview command writes the row it shows to the file 'now'.
    private int GetCurrent()
    {
        string path = Path.Combine(folder, "now");
        for (int i = 0; i < 10 && File.Exists(path); i++)
        {
            int row;
            try { if (int.TryParse(File.ReadAllText(path), out row)) return row; }
            catch (IOException) { }
            Thread.Sleep(5);
        }
        return current;
    }

    // fzf passes images on to the terminal, but on Windows it thinks every image fills the
    // whole preview, and hides the text. Starting with ESC _G, an empty Kitty image, avoids
    // that: fzf passes the sequence on without looking inside, and terminals drop the empty
    // part. The cursor goes up first, because the lines above were just cleared for the poster.
    private void Put(int i, string sixel)
    {
        string path = Path.Combine(folder, i + ".txt");
        var lines = File.ReadAllText(path).Split('\n');
        lines[line] = "\x1b_G\x1b[" + line + "A" + sixel + " ";
        File.WriteAllText(path + ".new", string.Join("\n", lines));
        for (int tries = 0; ; tries++)
        {
            try { File.Move(path + ".new", path, true); return; }
            catch (Exception e) when (tries < 20 && (e is IOException || e is UnauthorizedAccessException)) { Thread.Sleep(10); }
        }
    }

    private void Refresh()
    {
        using (var socket = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified))
        {
            socket.SendTimeout = socket.ReceiveTimeout = 2000;
            socket.Connect(new UnixDomainSocketEndPoint(Path.Combine(folder, "fzf.sock")));
            socket.Send(Encoding.ASCII.GetBytes("POST / HTTP/1.1\r\nContent-Length: 15\r\n\r\nrefresh-preview"));
            socket.Receive(new byte[256]);
        }
    }

    public void Dispose()
    {
        stop.Cancel();
        try { if (watcher.Wait(2000)) Task.WaitAll(loads.ToArray(), 2000); }
        catch (AggregateException) { }
    }
}
'@
}

function Get-JfTerminalInfo {
    <#
    .SYNOPSIS
        Asks the terminal whether it can show sixel images, and for the size of a character.
    .DESCRIPTION
        Terminals answer as if the reply was typed: ESC [6;<height>;<width>t for the size, and
        ESC [?<features>c, where feature 4 is sixel. Practically every terminal sends the second.
    #>
    $info = [pscustomobject]@{ Sixel = $false; CellWidth = 10; CellHeight = 20 }
    if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) { return $info }
    $esc = [char]27
    $Host.UI.Write("$esc[16t$esc[c")
    $reply = ''
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    while ($clock.ElapsedMilliseconds -lt 400 -and $reply -notmatch '\[\?[\d;]+c') {
        if ([Console]::KeyAvailable) { $reply += [Console]::ReadKey($true).KeyChar }
        else { Start-Sleep -Milliseconds 5 }
    }
    ConvertFrom-JfTerminalReply $reply
}

function ConvertFrom-JfTerminalReply {
    <#
    .SYNOPSIS
        Reads the terminal's answer to Get-JfTerminalInfo.
    #>
    param([AllowEmptyString()][string]$Reply)
    $info = [pscustomobject]@{ Sixel = $Reply -match '\[\?[\d;]*;4[;c]'; CellWidth = 10; CellHeight = 20 }
    if ($Reply -match '\[6;(\d{1,3});(\d{1,3})t' -and [int]$Matches[1] -gt 0 -and [int]$Matches[2] -gt 0) {
        $info.CellHeight = [int]$Matches[1]
        $info.CellWidth = [int]$Matches[2]
    }
    $info
}

function Initialize-JfPoster {
    <#
    .SYNOPSIS
        Finds out, once per run, whether posters can be shown, and starts compiling their code.
    #>
    $script:Jf.Poster = @{ Terminal = $null; Shell = $null; Compiling = $null; Type = $null; Client = $null }
    # fzf 0.66 can listen on a socket file. Such a file's path may only be about 100 characters.
    if ($script:Jf.FzfVersion -lt [version]'0.66' -or [System.IO.Path]::GetTempPath().Length -gt 55) { return }
    $terminal = Get-JfTerminalInfo
    if (-not $terminal.Sixel) { return }
    $script:Jf.Poster.Terminal = $terminal
    # In the background, because it takes a few tenths of a second.
    $shell = [powershell]::Create().AddScript('param($Source) Add-Type -TypeDefinition $Source -PassThru').AddArgument((Get-JfPosterSource))
    $script:Jf.Poster.Shell = $shell
    $script:Jf.Poster.Compiling = $shell.BeginInvoke()
}

function Test-JfPoster {
    <#
    .SYNOPSIS
        Tells whether posters are turned on and possible, waiting for the code to compile.
    #>
    if (-not $script:Jf.Config.ShowPosters) { return $false }
    if ($null -eq $script:Jf.Poster) { Initialize-JfPoster }
    $poster = $script:Jf.Poster
    if ($poster.Compiling) {
        try {
            $poster.Type = @($poster.Shell.EndInvoke($poster.Compiling)) | Where-Object { $_.Name -eq 'JfPosterLoader' }
            $poster.Client = Get-JfHttpClient
        }
        catch { Show-JfTrace "Posters are off: $($_.Exception.Message)" }
        finally {
            $poster.Shell.Dispose()
            $poster.Compiling = $null
        }
    }
    [bool]$poster.Type
}

function Get-JfWindowSize {
    <#
    .SYNOPSIS
        Returns the size of the terminal window in characters.
    #>
    [pscustomobject]@{ Width = [Console]::WindowWidth; Height = [Console]::WindowHeight }
}

function Get-JfPosterLayout {
    <#
    .SYNOPSIS
        Decides how large images are in the preview pane. Returns nothing if there is no room.
    .DESCRIPTION
        Poster: upright, with the title and facts beside it. Still: wide, with all text below.
        fzf only tells the preview command how large the pane is, which is too late here, so
        this repeats its arithmetic: a height of 80%, a pane of 45%, borders and padding.
    #>
    param([Parameter(Mandatory)][ValidateSet('Poster', 'Still')][string]$Kind)
    if (-not (Test-JfPoster)) { return }
    $window = Get-JfWindowSize
    $paneWidth = [int][math]::Floor(($window.Width - 5) * 0.45) - 4
    $paneHeight = [int][math]::Floor(($window.Height - 1) * 0.8) - 4
    if ($paneWidth -lt 38 -or $paneHeight -lt 13) { return }

    $cell = $script:Jf.Poster.Terminal
    if ($Kind -eq 'Poster') {
        $ratio = 2 / 3
        $rows = [math]::Min($paneHeight - 5, 24)   # leaves room for some of the overview
        $most = [math]::Floor($paneWidth * 0.45)
    }
    else {
        $ratio = 16 / 9
        $rows = [math]::Min([math]::Floor($paneHeight / 2), 14)
        $most = $paneWidth
    }
    $columns = [math]::Ceiling($rows * $cell.CellHeight * $ratio / $cell.CellWidth)
    if ($columns -gt $most) {
        $columns = $most
        $rows = [math]::Ceiling($columns * $cell.CellWidth / $ratio / $cell.CellHeight)
    }
    [pscustomobject]@{
        Kind      = $Kind
        Rows      = [int]$rows
        Columns   = [int]$columns
        TextWidth = [int]($paneWidth - $columns - 2)
        MaxWidth  = [int]($columns * $cell.CellWidth)
        MaxHeight = [int]($rows * $cell.CellHeight)
    }
}

function Get-JfPosterUrl {
    <#
    .SYNOPSIS
        Returns the address of an item's image in the right size, or '' if it has none.
    .DESCRIPTION
        An episode's own image is a scene from it. That suits a list of episodes, but in mixed
        lists the poster of the series is easier to recognize.
    #>
    param([Parameter(Mandatory)][object]$Item, [Parameter(Mandatory)][object]$Layout)
    $own = @{ Id = Get-JfProp $Item 'Id'; Tag = Get-JfProp $Item 'ImageTags.Primary' }
    $series = @{ Id = Get-JfProp $Item 'SeriesId'; Tag = Get-JfProp $Item 'SeriesPrimaryImageTag' }
    $choices = @(
        if (Test-JfSpoiler $Item) { $series }
        elseif ($Layout.Kind -eq 'Still') { $own }
        elseif ((Get-JfProp $Item 'Type') -eq 'Episode') { $series; $own }
        else { $own; $series }
    )
    foreach ($choice in $choices) {
        if (-not $choice.Id -or -not $choice.Tag) { continue }
        return Get-JfUrl -BaseUrl $script:Jf.ServerUrl -Path "/Items/$($choice.Id)/Images/Primary" -Query @{
            maxWidth = $Layout.MaxWidth; maxHeight = $Layout.MaxHeight; format = 'Png'; tag = $choice.Tag
        }
    }
    ''
}

function Get-JfTextWidth {
    <#
    .SYNOPSIS
        Returns how many columns a text takes: Japanese characters and emoji take two.
    #>
    param([AllowEmptyString()][string]$Text)
    try { $Host.UI.RawUI.LengthInBufferCells($Text) }
    catch { $Text.Length }   # hosts without a console
}

function Split-JfText {
    <#
    .SYNOPSIS
        Wraps a line at spaces, so that no part is wider than -Width columns.
    #>
    param([AllowEmptyString()][string]$Text, [Parameter(Mandatory)][int]$Width)
    $line = ''
    foreach ($word in $Text.Split(' ')) {
        $longer = if ($line) { "$line $word" } else { $word }
        if ((Get-JfTextWidth $longer) -le $Width) {
            $line = $longer
            continue
        }
        if ($line) { $line }
        while ((Get-JfTextWidth $word) -gt $Width) {
            $take = [math]::Min($word.Length, $Width)
            while ($take -gt 1 -and (Get-JfTextWidth $word.Substring(0, $take)) -gt $Width) { $take-- }
            if ($take -gt 1 -and [char]::IsHighSurrogate($word[$take - 1])) { $take-- }
            $word.Substring(0, $take)
            $word = $word.Substring($take)
        }
        $line = $word
    }
    $line
}

function Format-JfPosterText {
    <#
    .SYNOPSIS
        Rearranges a preview text around the space for an image.
    .DESCRIPTION
        Line number Rows is left blank: JfPosterLoader puts the image there, and it is drawn on
        the lines above. Those lines do not scroll (see Get-JfFzfArgument).
    #>
    param([AllowEmptyString()][string]$Text, [Parameter(Mandatory)][object]$Layout)
    if ($Layout.Kind -eq 'Still') { return ("`n" * $Layout.Rows) + " `n" + $Text }
    $header, $overview = $Text -split "`n`n", 2
    $margin = ' ' * ($Layout.Columns + 2)
    $lines = @(
        foreach ($line in $header.Split("`n")) {
            $null = $line -match '^((?:\e\[[\d;]*m)*)(.*?)((?:\e\[[\d;]*m)*)$'
            $start, $middle, $end = $Matches[1], $Matches[2], $Matches[3]
            foreach ($part in @(Split-JfText -Text $middle -Width $Layout.TextWidth)) { "$margin$start$part$end" }
        }
    ) | Select-Object -First $Layout.Rows
    $lines = @($lines) + @('') * ($Layout.Rows - @($lines).Count)
    ($lines + ' ' + $overview) -join "`n"
}

function Open-JfPosterLoader {
    <#
    .SYNOPSIS
        Starts loading the images of one menu. Dispose the result when the menu closes.
    #>
    param(
        [Parameter(Mandatory)][string]$Folder,
        [Parameter(Mandatory)][AllowEmptyString()][string[]]$Url,
        [Parameter(Mandatory)][object]$Layout,
        [int]$First
    )
    $type = $script:Jf.Poster.Type
    $type::new($script:Jf.Poster.Client, $Folder, $Url, $Layout.Rows, $First)
}

#endregion

#region Picker (fzf, or numbered lists without it) -----------------------------------------

function Initialize-JfPicker {
    <#
    .SYNOPSIS
        Finds fzf once per run and shows an install hint when it is missing.
    #>
    $script:Jf.FzfPath = Find-JfTool -Name fzf
    $script:Jf.FzfVersion = $null
    if ($script:Jf.FzfPath) {
        $script:Jf.FzfVersion = Get-JfFzfVersion -Path $script:Jf.FzfPath
        if ($script:Jf.Config.ShowPosters) { Initialize-JfPoster }
        return
    }
    Show-JfWarning 'fzf was not found, so jf uses numbered lists. For the full experience, install it with:'
    foreach ($line in @(Get-JfInstallHint -Name fzf)) { Show-JfLine "  $line" }
}

function Get-JfFzfArgument {
    <#
    .SYNOPSIS
        Builds the fzf command line for one menu, leaving out options the installed version lacks.
    .DESCRIPTION
        Input lines are '<index><TAB><label>'; --with-nth hides the index. The preview command
        only prints a prepared file, so no PowerShell starts per preview. --with-shell pins the
        shell: otherwise fzf would use $SHELL when it is set (Git Bash) and cmd when it is not.
        The command must not contain quotes, because fzf escapes them in a way cmd cannot read.
        So fzf runs inside the preview folder (no path to quote), and the file name uses {n},
        the row's input index, which fzf inserts without quotes, unlike {1}.
        With -PosterRows, the lines with the image do not scroll, the preview command also notes
        which row it shows, and fzf listens for the message that a poster has arrived.
    #>
    param(
        [string]$Prompt,
        [string]$Header,
        [switch]$Multi,
        [AllowNull()][string[]]$Expect,
        [switch]$Preview,
        [int]$PosterRows = 0,
        [int]$StartIndex = 0,
        [switch]$NoSort,
        [switch]$Small,
        [AllowNull()][version]$Version
    )
    if ($null -eq $Version) { $Version = [version]'0.0' }
    '--ansi', '--reverse', '--border', '--cycle', '--delimiter=\t', '--with-nth=2..'
    # '~' shrinks the menu to its contents.
    if ($Small -and $Version -ge [version]'0.34') { '--height=~80%' } else { '--height=80%' }
    "--prompt=$Prompt$(if ($Prompt.EndsWith('?')) { ' ' } else { '> ' })"
    if ($Header) { "--header=$Header" }
    if ($Multi) { '--multi' } else { '--no-multi' }
    if ($NoSort) { '--no-sort' }
    if ($script:Jf.Config.AsciiOnly) { '--no-unicode' }
    if ($Expect) { '--expect=' + ($Expect -join ',') }
    if ($StartIndex -gt 0 -and $Version -ge [version]'0.36') { "--bind=load:pos($($StartIndex + 1))" }
    if ($Preview) {
        $wrap = if ($Version -ge [version]'0.73') { 'wrap-word' } else { 'wrap' }
        $fixed = ''
        $note = ''
        if ($PosterRows -gt 0) {
            $fixed = ",noinfo,~$($PosterRows + 1)"
            $note = if ($IsWindows) { '>now echo {n}&' } else { 'echo {n} >now; ' }
            '--listen=fzf.sock'
        }
        if ($IsWindows) { '--with-shell=cmd /s /c', "--preview=$($note)type {n}.txt" }
        else { '--with-shell=sh -c', "--preview=$($note)cat {n}.txt" }
        # Beside the list, or below it when that would leave the preview under 40 columns.
        "--preview-window=right,45%,$wrap$fixed,<40(down,45%,$wrap)"
        '--bind=?:toggle-preview'
    }
    foreach ($extra in $script:Jf.Config.FzfExtraArgs) { $extra }
}

function ConvertFrom-JfFzfOutput {
    <#
    .SYNOPSIS
        Decodes fzf's output into @{ Key; Index[] }. With --expect the first line is the key that
        was pressed ('' for Enter); every other line starts with the hidden item index.
    #>
    param([AllowNull()][AllowEmptyCollection()][AllowEmptyString()][string[]]$Line, [switch]$HasExpect)
    $rest = @($Line)
    $key = ''
    if ($HasExpect -and $rest.Count -gt 0) {
        $key = $rest[0]
        $rest = @($rest | Select-Object -Skip 1)
    }
    $index = @(foreach ($text in $rest) { if ($text -match '^(\d+)\t') { [int]$Matches[1] } })
    [pscustomobject]@{ Key = $key; Index = $index }
}

function Invoke-JfFzf {
    <#
    .SYNOPSIS
        Runs fzf on the given lines, inside -Folder if given; returns @{ ExitCode; Line }.
    #>
    param(
        [Parameter(Mandatory)][string[]]$Line,
        [Parameter(Mandatory)][string[]]$Argument,
        [AllowEmptyString()][string]$Folder
    )
    if ($Folder) { Push-Location -LiteralPath $Folder }
    try {
        $output = @($Line | & $script:Jf.FzfPath @Argument)
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Line = $output }
    }
    finally {
        if ($Folder) { Pop-Location }
    }
}

function New-JfTempFolder {
    <#
    .SYNOPSIS
        Creates a private temp folder that is deleted when jf ends; returns its path.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Internal helper for temp files that jf removes itself.')]
    param()
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) "jf-cli-$([guid]::NewGuid().ToString('N'))"
    if ($IsWindows) { $null = [System.IO.Directory]::CreateDirectory($dir) }
    else { $null = [System.IO.Directory]::CreateDirectory($dir, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute') }
    $script:Jf.TempDirs.Add($dir)
    $dir
}

function Save-JfPreview {
    <#
    .SYNOPSIS
        Writes each item's preview text to '<index>.txt' in a new temp folder; returns the folder.
        Items with an image in -Url leave room for it.
    #>
    param(
        [Parameter(Mandatory)][object[]]$Items,
        [Parameter(Mandatory)][scriptblock]$Preview,
        [AllowNull()][object]$Layout,
        [AllowNull()][AllowEmptyString()][string[]]$Url
    )
    $dir = New-JfTempFolder
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $text = & $Preview $Items[$i]
        if ($Layout -and $Url[$i]) { $text = Format-JfPosterText -Text $text -Layout $Layout }
        [System.IO.File]::WriteAllText([System.IO.Path]::Combine($dir, "$i.txt"), $text)
    }
    $dir
}

function Select-JfItem {
    <#
    .SYNOPSIS
        The one menu used everywhere: shows items in fzf (or a numbered list) and returns the pick.
    .DESCRIPTION
        Returns @{ Key; Index; Items }: the action key ('' for Enter), the index of the first
        chosen item, and the chosen items. Returns $null for "back" (Esc, Ctrl+C or no match).
        Picks are matched by a hidden index, never by text, because titles can repeat.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Items,
        [Parameter(Mandatory)][scriptblock]$Label,
        [string]$Prompt = 'jf',
        [string]$Header = '',
        [switch]$Multi,
        [AllowNull()][string[]]$Expect,
        [AllowNull()][scriptblock]$Preview,
        # The kind of image in the preview, where the terminal can show images.
        [ValidateSet('', 'Poster', 'Still')][string]$Image = '',
        [int]$StartIndex = 0,
        [switch]$NoSort,
        # Only as tall as its contents, for short questions.
        [switch]$Small
    )
    if ($Items.Count -eq 0) { return $null }
    if (-not $script:Jf.FzfPath) {
        return Select-JfItemByNumber -Items $Items -Label $Label -Prompt $Prompt -Multi:$Multi -StartIndex $StartIndex
    }
    $lines = for ($i = 0; $i -lt $Items.Count; $i++) { "$i`t$(& $Label $Items[$i])" }
    $previewDir = ''
    $layout = $null
    $loader = $null
    try {
        # --with-shell (fzf 0.51) is needed to know which shell runs the preview command.
        if ($Preview -and $script:Jf.FzfVersion -ge [version]'0.51') {
            $urls = @()
            if ($Image) { $layout = Get-JfPosterLayout -Kind $Image }
            if ($layout) { $urls = @(foreach ($item in $Items) { Get-JfPosterUrl -Item $item -Layout $layout }) }
            if (-not (@($urls) -ne '')) { $layout = $null }
            $previewDir = Save-JfPreview -Items $Items -Preview $Preview -Layout $layout -Url $urls
            if ($layout) { $loader = Open-JfPosterLoader -Folder $previewDir -Url $urls -Layout $layout -First $StartIndex }
        }
        $fzfArgs = @(Get-JfFzfArgument -Prompt $Prompt -Header $Header -Multi:$Multi -Expect $Expect `
                -Preview:([bool]$previewDir) -PosterRows ([int](Get-JfProp $layout 'Rows' -Default 0)) `
                -StartIndex $StartIndex -NoSort:$NoSort -Small:$Small -Version $script:Jf.FzfVersion)
        $result = Invoke-JfFzf -Line $lines -Argument $fzfArgs -Folder $previewDir
    }
    finally {
        if ($loader) { $loader.Dispose() }
        if ($previewDir) { Remove-Item -LiteralPath $previewDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
    if ($result.ExitCode -in 1, 130) { return $null }
    if ($result.ExitCode -ne 0) {
        throw [JfException]::new("fzf stopped with an error (exit code $($result.ExitCode)). If you changed FzfExtraArgs in the config or FZF_DEFAULT_OPTS, check those first.")
    }
    $picked = ConvertFrom-JfFzfOutput -Line $result.Line -HasExpect:([bool]$Expect)
    if ($picked.Index.Count -eq 0) { return $null }
    # fzf returns several picks in the order they were marked; list order is what people expect.
    $order = @($picked.Index | Sort-Object)
    [pscustomobject]@{
        Key   = $picked.Key
        Index = $order[0]
        Items = @(foreach ($i in $order) { $Items[$i] })
    }
}

function Confirm-JfChoice {
    <#
    .SYNOPSIS
        Asks a two-way question in a small menu. The first option is the default; Esc means no.
    #>
    param(
        [Parameter(Mandatory)][string]$Question,
        [Parameter(Mandatory)][string]$Yes,
        [Parameter(Mandatory)][string]$No,
        [switch]$DefaultNo
    )
    $options = @([pscustomobject]@{ Text = $Yes; Answer = $true }, [pscustomobject]@{ Text = $No; Answer = $false })
    if ($DefaultNo) { [array]::Reverse($options) }
    $pick = Select-JfItem -Items $options -Label { param($option) $option.Text } -Prompt $Question -NoSort -Small
    [bool]($pick -and $pick.Items[0].Answer)
}

function ConvertFrom-JfNumberList {
    <#
    .SYNOPSIS
        Parses '3' or '1,4-6' into zero-based indexes. Returns nothing if any part is invalid.
    #>
    param([AllowEmptyString()][string]$Text, [int]$Count)
    $picked = [System.Collections.Generic.List[int]]::new()
    foreach ($part in "$Text".Split(',')) {
        if ($part.Trim() -notmatch '^(\d{1,6})(?:\s*-\s*(\d{1,6}))?$') { return }
        $first = [int]$Matches[1]
        $last = if ($Matches.ContainsKey(2)) { [int]$Matches[2] } else { $first }
        if ($first -lt 1 -or $last -gt $Count -or $last -lt $first) { return }
        foreach ($n in $first..$last) { if (-not $picked.Contains($n - 1)) { $picked.Add($n - 1) } }
    }
    $picked
}

function Select-JfItemByNumber {
    <#
    .SYNOPSIS
        Fallback picker without fzf: a numbered list, 20 per page. Same result as Select-JfItem.
    #>
    param(
        [Parameter(Mandatory)][object[]]$Items,
        [Parameter(Mandatory)][scriptblock]$Label,
        [string]$Prompt = 'jf',
        [switch]$Multi,
        [int]$StartIndex = 0
    )
    $pageSize = 20
    $pages = [int][math]::Ceiling($Items.Count / $pageSize)
    $page = [int][math]::Floor($StartIndex / $pageSize)
    $s = $script:Jf.Style
    while ($true) {
        Show-JfLine
        $where = if ($pages -gt 1) { " (page $($page + 1) of $pages)" } else { '' }
        Show-JfLine "$($s.Cyan)$Prompt$where$($s.Reset)"
        $from = $page * $pageSize
        $to = [math]::Min($from + $pageSize, $Items.Count) - 1
        foreach ($i in $from..$to) {
            $mark = if ($i -eq $StartIndex) { '>' } else { ' ' }
            Show-JfLine ('{0}{1,4}) {2}' -f $mark, ($i + 1), (& $Label $Items[$i]))
        }
        $keys = @(
            if ($Multi) { 'number(s), e.g. 1,4-6' } else { 'number' }
            if ($pages -gt 1) { 'n/p page' }
            'b back'
            'q quit'
        ) -join ', '
        $answer = "$(Read-Host -Prompt "$keys [$($StartIndex + 1)]")".Trim()
        if ($answer -eq 'b') { return $null }
        if ($answer -eq 'q') { throw [JfQuitException]::new() }
        if ($answer -in 'n', 'p') {
            $step = if ($answer -eq 'n') { 1 } else { -1 }
            $page = [math]::Clamp($page + $step, 0, $pages - 1)
            continue
        }
        # @() goes around the whole 'if': assigning from an 'if' unwraps one-element arrays.
        $picked = @(if ($answer) { ConvertFrom-JfNumberList -Text $answer -Count $Items.Count } else { $StartIndex })
        if ($picked.Count -eq 0 -or ($picked.Count -gt 1 -and -not $Multi)) {
            Show-JfWarning "'$answer' is not in the list."
            continue
        }
        return [pscustomobject]@{
            Key   = ''
            Index = $picked[0]
            Items = @(foreach ($i in $picked) { $Items[$i] })
        }
    }
}

#endregion

#region Library queries --------------------------------------------------------------------

function Get-JfLibrary {
    <#
    .SYNOPSIS
        Returns the user's libraries that can hold series or movies (no music, books, photos...).
    #>
    $hidden = 'music', 'musicvideos', 'books', 'photos', 'homevideos', 'livetv', 'playlists', 'trailers'
    $views = @((Invoke-JfApi -Path '/UserViews' -Query @{ userId = $script:Jf.UserId }).Items)
    $views | Where-Object { (Get-JfProp $_ 'CollectionType' -Default 'mixed') -notin $hidden }
}

function Get-JfImageQuery {
    <#
    .SYNOPSIS
        The part of an item query that asks for poster information, only when posters are on.
    #>
    if (-not $script:Jf.Config.ShowPosters) { return @{ enableImages = $false } }
    @{ enableImages = $true; enableImageTypes = 'Primary'; imageTypeLimit = 1 }
}

function Get-JfItemQuery {
    <#
    .SYNOPSIS
        Common GET /Items query for series and movies. collapseBoxSetItems is off because the
        server otherwise replaces movies with the collection (box set) they belong to.
    #>
    @{
        userId              = $script:Jf.UserId
        includeItemTypes    = 'Series', 'Movie'
        recursive           = $true
        collapseBoxSetItems = $false
        fields              = 'Overview', 'Genres', 'ChildCount', 'RecursiveItemCount'
    } + (Get-JfImageQuery)
}

function Get-JfSearchResult {
    <#
    .SYNOPSIS
        Searches series and movies by name.
    #>
    param([Parameter(Mandatory)][string]$Term)
    $query = Get-JfItemQuery
    $query.searchTerm = $Term
    $query.limit = 50
    @((Invoke-JfApi -Path '/Items' -Query $query).Items)
}

function Get-JfLibraryItem {
    <#
    .SYNOPSIS
        Returns every series and movie in a library, 500 at a time, showing progress.
    #>
    param([Parameter(Mandatory)][object]$Library)
    $name = ConvertTo-JfPlainText (Get-JfProp $Library 'Name' -Default 'library')
    $query = Get-JfItemQuery
    $query.parentId = $Library.Id
    $query.sortBy = 'SortName'
    $query.sortOrder = 'Ascending'
    $query.limit = 500
    $loaded = 0
    do {
        $query.startIndex = $loaded
        $page = Invoke-JfApi -Path '/Items' -Query $query
        $items = @($page.Items)
        $items
        $loaded += $items.Count
        $total = [int](Get-JfProp $page 'TotalRecordCount' -Default 0)
        if ($loaded -lt $total) { Show-JfStatus "Loading $name$($script:Jf.Sym.Ellipsis) $loaded of $total" }
    } while ($items.Count -gt 0 -and $loaded -lt $total)
}

function ConvertTo-JfSeasonOrder {
    <#
    .SYNOPSIS
        Orders seasons: numbered ones as the server sent them, then seasons that only have a name
        by its leading number. The server sorts those as text ('10 - ...' before '2 - ...').
    #>
    param([AllowEmptyCollection()][object[]]$Items)
    $position = 0
    $keyed = foreach ($item in $Items) {
        $group = 0
        $number = 0
        if ($null -eq (Get-JfProp $item 'IndexNumber')) {
            $group = 2
            if ("$(Get-JfProp $item 'Name')" -match '^\s*(\d{1,6})\b') {
                $group = 1
                $number = [int]$Matches[1]
            }
        }
        [pscustomobject]@{ Group = $group; Number = $number; Position = $position++; Item = $item }
    }
    $keyed | Sort-Object -Property Group, Number, Position | ForEach-Object { $_.Item }
}

function Get-JfSeason {
    <#
    .SYNOPSIS
        Returns a series' seasons in viewing order. Specials are included when ShowSpecials is
        on, or always with -All.
    #>
    param([Parameter(Mandatory)][string]$SeriesId, [switch]$All)
    $query = @{ userId = $script:Jf.UserId; isMissing = $false; fields = 'Overview', 'ChildCount', 'RecursiveItemCount' }
    $seasons = @((Invoke-JfApi -Path "/Shows/$SeriesId/Seasons" -Query ($query + (Get-JfImageQuery))).Items)
    if (-not $All -and -not $script:Jf.Config.ShowSpecials) {
        $seasons = @($seasons | Where-Object { (Get-JfProp $_ 'IndexNumber' -Default -1) -ne 0 })
    }
    ConvertTo-JfSeasonOrder $seasons
}

function Get-JfEpisode {
    <#
    .SYNOPSIS
        Returns the episodes of one season, or of the whole series in order without -SeasonId.
    #>
    param([Parameter(Mandatory)][string]$SeriesId, [AllowEmptyString()][string]$SeasonId)
    $query = @{ userId = $script:Jf.UserId; seasonId = $SeasonId; isMissing = $false; fields = 'Overview' }
    $episodes = @((Invoke-JfApi -Path "/Shows/$SeriesId/Episodes" -Query ($query + (Get-JfImageQuery))).Items)
    if ($SeasonId) { return $episodes }
    ConvertTo-JfEpisodeOrder $episodes
}

function ConvertTo-JfEpisodeOrder {
    <#
    .SYNOPSIS
        Puts a whole-series list in viewing order when its seasons only have names. The server
        sorts those as text, so the next episode after season '12 - ...' would be in '1 - ...'.
    #>
    param([AllowEmptyCollection()][object[]]$Items)
    $unnumbered = @($Items | Where-Object { $null -eq (Get-JfProp $_ 'ParentIndexNumber') })
    if ($unnumbered.Count -eq 0) { return $Items }
    $groups = [ordered]@{}
    foreach ($item in $Items) {
        $key = [string](Get-JfProp $item 'SeasonId' -Default '')
        if (-not $groups.Contains($key)) {
            $groups[$key] = [pscustomobject]@{
                Name        = Get-JfProp $item 'SeasonName' -Default ''
                IndexNumber = Get-JfProp $item 'ParentIndexNumber'
                Episodes    = [System.Collections.Generic.List[object]]::new()
            }
        }
        $groups[$key].Episodes.Add($item)
    }
    foreach ($season in (ConvertTo-JfSeasonOrder @($groups.Values))) { $season.Episodes }
}

function Get-JfFeed {
    <#
    .SYNOPSIS
        Returns one of the home lists: Continue (watching), NextUp or Latest (recently added).
    #>
    param([Parameter(Mandatory)][ValidateSet('Continue', 'NextUp', 'Latest')][string]$Kind)
    $query = @{ userId = $script:Jf.UserId; limit = 30; fields = 'Overview', 'Genres', 'RecursiveItemCount' } + (Get-JfImageQuery)
    if ($Kind -eq 'NextUp') { return @((Invoke-JfApi -Path '/Shows/NextUp' -Query $query).Items) }
    if ($Kind -eq 'Continue') {
        $query.mediaTypes = 'Video'
        foreach ($item in @((Invoke-JfApi -Path '/UserItems/Resume' -Query $query).Items)) {
            # Something watched before keeps its watched mark while it is watched again. In this
            # list what matters is where the user left off, so it is shown and resumed from there.
            if ((Get-JfProp $item 'UserData.Played' -Default $false) -and (Get-JfProp $item 'UserData.PlaybackPositionTicks' -Default 0) -gt 0) {
                $item | Add-Member -NotePropertyName Rewatching -NotePropertyValue $true
            }
            $item
        }
        return
    }
    # Without the types, newly added music albums can fill the whole list.
    $query.includeItemTypes = 'Movie', 'Episode'
    $query.groupItems = $true
    foreach ($item in @(Invoke-JfApi -Path '/Items/Latest' -Query $query)) {
        if (-not $item) { continue }
        if ((Get-JfProp $item 'Type') -eq 'Series') {
            # Here ChildCount is the number of new episodes, not of seasons.
            $item | Add-Member -NotePropertyName NewEpisodeCount -NotePropertyValue ([int](Get-JfProp $item 'ChildCount' -Default 0)) -Force
            $item | Add-Member -NotePropertyName ChildCount -NotePropertyValue 0 -Force
        }
        $item
    }
}

function Select-JfEpisodeRange {
    <#
    .SYNOPSIS
        Returns the episodes whose number falls in a range; a double episode counts for both.
    #>
    param([AllowEmptyCollection()][object[]]$Items, [Parameter(Mandatory)][object]$Range)
    foreach ($item in $Items) {
        $first = Get-JfProp $item 'IndexNumber'
        if ($null -eq $first) { continue }
        $last = [math]::Max([int]$first, [int](Get-JfProp $item 'IndexNumberEnd' -Default 0))
        if ($last -ge $Range.Start -and [int]$first -le $Range.End) { $item }
    }
}

function Get-JfNeighbour {
    <#
    .SYNOPSIS
        Finds the episodes before and after one in a whole-series list: @{ Previous; Next }.
    .DESCRIPTION
        Specials are skipped, unless the current episode is one, or ShowSpecials is on and the
        server placed them between regular episodes.
    #>
    param([AllowEmptyCollection()][object[]]$Items, [Parameter(Mandatory)][string]$Id, [bool]$ShowSpecials = $true)
    $result = [pscustomobject]@{ Previous = $null; Next = $null }
    $regular = @(for ($i = 0; $i -lt $Items.Count; $i++) { if ((Get-JfProp $Items[$i] 'ParentIndexNumber' -Default -1) -ne 0) { $i } })
    $current = -1
    for ($i = 0; $i -lt $Items.Count; $i++) { if ($Items[$i].Id -eq $Id) { $current = $i } }
    if ($current -lt 0) { return $result }
    $onSpecial = $current -notin $regular
    $allowed = @(for ($i = 0; $i -lt $Items.Count; $i++) {
            $inline = $regular.Count -gt 0 -and $i -gt $regular[0] -and $i -lt $regular[-1]
            if ($onSpecial -or $i -in $regular -or ($ShowSpecials -and $inline)) { $i }
        })
    $at = $allowed.IndexOf($current)
    if ($at -gt 0) { $result.Previous = $Items[$allowed[$at - 1]] }
    if ($at -lt $allowed.Count - 1) { $result.Next = $Items[$allowed[$at + 1]] }
    $result
}

#endregion

#region Playback ---------------------------------------------------------------------------

function Get-JfItem {
    <#
    .SYNOPSIS
        Returns one item with up-to-date UserData (it may have been watched on another device).
    #>
    param([Parameter(Mandatory)][string]$Id)
    Invoke-JfApi -Path "/Items/$Id" -Query @{ userId = $script:Jf.UserId }
}

function Get-JfResumeDecision {
    <#
    .SYNOPSIS
        Decides how to start: 'Start' (from 0), 'Resume' or 'Ask'.
    #>
    param(
        [long]$Position,
        [bool]$Played,
        [ValidateSet('Ask', 'Always', 'Never')][string]$Mode = 'Ask',
        [switch]$FromStart
    )
    if ($FromStart -or $Played -or $Position -le 0 -or $Mode -eq 'Never') { return 'Start' }
    if ($Mode -eq 'Always') { return 'Resume' }
    'Ask'
}

function Read-JfStartPosition {
    <#
    .SYNOPSIS
        Returns the position (ticks) to start an item from, asking when ResumeMode is Ask.
        Returns $null when the user cancels.
    #>
    param([Parameter(Mandatory)][object]$Item, [switch]$FromStart)
    $position = [long](Get-JfProp $Item 'UserData.PlaybackPositionTicks' -Default 0)
    $played = (Get-JfWatchState $Item).State -eq 'Watched'
    switch (Get-JfResumeDecision -Position $position -Played $played -Mode $script:Jf.Run.ResumeMode -FromStart:$FromStart) {
        'Start' { return 0L }
        'Resume' { return $position }
    }
    $options = @(
        [pscustomobject]@{ Text = "Resume from $(Format-JfPosition $position)"; Ticks = $position }
        [pscustomobject]@{ Text = 'Start from the beginning'; Ticks = 0L }
    )
    $pick = Select-JfItem -Items $options -Label { param($option) $option.Text } -Prompt (Get-JfItemTitle $Item) `
        -Header "enter play $($script:Jf.Sym.Dot) esc cancel" -NoSort -Small
    if (-not $pick) { return $null }
    $pick.Items[0].Ticks
}

function Format-JfSize {
    <#
    .SYNOPSIS
        Formats a file size: '4.2 GB', '350 MB' or '12 KB'. Returns '' when unknown.
    #>
    param([long]$Bytes)
    if ($Bytes -le 0) { return '' }
    $culture = [cultureinfo]::InvariantCulture
    if ($Bytes -ge 1GB) { return ($Bytes / 1GB).ToString('0.0', $culture) + ' GB' }
    if ($Bytes -ge 1MB) { return ($Bytes / 1MB).ToString('0', $culture) + ' MB' }
    [math]::Ceiling($Bytes / 1KB).ToString('0', $culture) + ' KB'
}

function Get-JfResolution {
    <#
    .SYNOPSIS
        Names a video resolution ('1080p', '4K'). Uses width too: wide films have fewer lines.
    #>
    param([int]$Width, [int]$Height)
    if ($Width -ge 3200 -or $Height -ge 1800) { return '4K' }
    if ($Width -ge 2400 -or $Height -ge 1300) { return '1440p' }
    if ($Width -ge 1800 -or $Height -ge 1000) { return '1080p' }
    if ($Width -ge 1200 -or $Height -ge 700) { return '720p' }
    if ($Height -gt 0) { return "${Height}p" }
    ''
}

function Format-JfSourceLabel {
    <#
    .SYNOPSIS
        Labels one version of an item: 'Name | 1080p | mkv | 4.2 GB'.
    #>
    param([Parameter(Mandatory)][object]$Source)
    $video = @(Get-JfStream -Source $Source -Type 'Video') | Select-Object -First 1
    $bits = @(
        ConvertTo-JfPlainText (Get-JfProp $Source 'Name' -Default 'Version')
        Get-JfResolution -Width (Get-JfProp $video 'Width' -Default 0) -Height (Get-JfProp $video 'Height' -Default 0)
        ConvertTo-JfPlainText (Get-JfProp $Source 'Container' -Default '')
        Format-JfSize (Get-JfProp $Source 'Size' -Default 0)
    ) | Where-Object { $_ }
    $bits -join " $($script:Jf.Sym.Dot) "
}

function Get-JfStream {
    <#
    .SYNOPSIS
        Returns the media streams of one type (Video, Audio, Subtitle) in file order.
    #>
    param([AllowNull()][object]$Source, [Parameter(Mandatory)][string]$Type)
    (Get-JfProp $Source 'MediaStreams' -Default @()) |
        Where-Object { (Get-JfProp $_ 'Type') -eq $Type } |
        Sort-Object -Property { [int](Get-JfProp $_ 'Index' -Default 0) }
}

function Get-JfPlaybackInfo {
    <#
    .SYNOPSIS
        Asks the server how to play an item. Returns @{ Source; PlaySessionId }, letting the user
        choose when there are several versions; $null when they cancel.
    #>
    param([Parameter(Mandatory)][object]$Item)
    $info = Invoke-JfApi -Method POST -Path "/Items/$($Item.Id)/PlaybackInfo" -Query @{ userId = $script:Jf.UserId } -Body @{}
    $problem = Get-JfProp $info 'ErrorCode'
    if ($problem) { throw [JfException]::new("The server cannot play '$(Get-JfItemTitle $Item)': $problem.") }
    $sources = @((Get-JfProp $info 'MediaSources' -Default @()) | Where-Object { $_ })
    if ($sources.Count -eq 0) { throw [JfException]::new("'$(Get-JfItemTitle $Item)' has no playable file on the server.") }
    $source = $sources[0]
    if ($sources.Count -gt 1) {
        $pick = Select-JfItem -Items $sources -Label { param($version) Format-JfSourceLabel $version } `
            -Prompt 'Version' -Header "enter play $($script:Jf.Sym.Dot) esc cancel" -NoSort -Small
        if (-not $pick) { return $null }
        $source = $pick.Items[0]
    }
    $bitrate = [long](Get-JfProp $script:Jf.Run 'Bitrate' -Default 0)
    if ($bitrate -gt 0) { return Get-JfTranscode -Item $Item -Source $source -Bitrate $bitrate }
    [pscustomobject]@{
        Source        = $source
        PlaySessionId = [string](Get-JfProp $info 'PlaySessionId' -Default '')
        PlayMethod    = 'DirectPlay'
        Url           = Get-JfStreamUrl -ItemId $Item.Id -Source $source
        Subtitles     = @(Get-JfSubtitleArgument -ItemId $Item.Id -Source $source)
    }
}

function Get-JfTranscode {
    <#
    .SYNOPSIS
        Asks the server for a stream limited to a bitrate (HLS, H.264 and AAC).
    .DESCRIPTION
        Such a stream has one audio track, so the language is chosen here instead of in mpv. Text
        subtitles are loaded as separate files. Picture subtitles cannot be, so the chosen one is
        drawn into the video by the server.
    #>
    param([Parameter(Mandatory)][object]$Item, [Parameter(Mandatory)][object]$Source, [Parameter(Mandatory)][long]$Bitrate)
    $audio = @(Get-JfStream -Source $Source -Type 'Audio')
    $at = Get-JfLanguageMatch -Track $audio -Language $script:Jf.Config.AudioLanguages
    $audioIndex = if ($at -ge 0) { $audio[$at].Index } else { Get-JfProp $Source 'DefaultAudioStreamIndex' }

    $subtitles = @(Get-JfStream -Source $Source -Type 'Subtitle')
    $wanted = $null
    if (-not $script:Jf.Config.ShowSubtitles) { $wanted = $null }
    elseif ("$($script:Jf.Config.SubtitleLanguages)".Trim()) {
        $at = Get-JfLanguageMatch -Track $subtitles -Language $script:Jf.Config.SubtitleLanguages
        if ($at -ge 0) { $wanted = $subtitles[$at] }
    }
    else {
        $default = Get-JfProp $Source 'DefaultSubtitleStreamIndex' -Default -1
        $wanted = $subtitles | Where-Object { $_.Index -eq $default } | Select-Object -First 1
    }
    $burnIn = $wanted -and -not (Get-JfProp $wanted 'IsTextSubtitleStream' -Default $true)

    $formats = @('srt', 'ass', 'ssa', 'vtt' | ForEach-Object { @{ Format = $_; Method = 'External' } })
    $body = @{
        UserId              = $script:Jf.UserId
        MediaSourceId       = $Source.Id
        MaxStreamingBitrate = $Bitrate
        SubtitleStreamIndex = if ($burnIn) { $wanted.Index } else { -1 }
        EnableDirectPlay    = $false
        EnableDirectStream  = $false
        DeviceProfile       = @{
            TranscodingProfiles = @(@{ Type = 'Video'; Context = 'Streaming'; Protocol = 'hls'; Container = 'ts'; VideoCodec = 'h264'; AudioCodec = 'aac' })
            SubtitleProfiles    = $formats
        }
    }
    if ($null -ne $audioIndex) { $body.AudioStreamIndex = $audioIndex }
    $info = Invoke-JfApi -Method POST -Path "/Items/$($Item.Id)/PlaybackInfo" -Query @{ userId = $script:Jf.UserId } -Body $body
    $sources = @((Get-JfProp $info 'MediaSources' -Default @()) | Where-Object { $_ })
    $offered = @($sources | Where-Object { $_.Id -eq $Source.Id }) + $sources | Select-Object -First 1
    $url = [string](Get-JfProp $offered 'TranscodingUrl' -Default '')
    if (-not $url) {
        throw [JfException]::new('The server did not offer a converted stream. Your account may not be allowed to transcode video. With the quality set to original, jf plays the file as it is.')
    }
    $playback = [pscustomobject]@{
        Source        = $offered
        PlaySessionId = [string](Get-JfProp $info 'PlaySessionId' -Default '')
        PlayMethod    = 'Transcode'
        Url           = Get-JfUrl -BaseUrl $script:Jf.ServerUrl -Path (Remove-JfUrlToken $url)
        Subtitles     = @()
    }
    $selected = if ($wanted -and -not $burnIn) { $wanted.Index } else { -1 }
    $playback.Subtitles = @(Get-JfTranscodeSubtitle -ItemId $Item.Id -Source $offered -Selected $selected)
    $playback
}

function Stop-JfTranscode {
    <#
    .SYNOPSIS
        Tells the server to stop converting; otherwise it goes on for a while after playback.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Only ends the conversion that this playback started.')]
    param([Parameter(Mandatory)][string]$PlaySessionId)
    try {
        $null = Invoke-JfApi -Method DELETE -Path '/Videos/ActiveEncodings' -NoReauth -TimeoutSec 5 `
            -Query @{ deviceId = $script:Jf.DeviceId; playSessionId = $PlaySessionId }
    }
    catch { Show-JfTrace "  could not stop the conversion: $($_.Exception.Message)" }
}

function Remove-JfUrlToken {
    <#
    .SYNOPSIS
        Removes the access token the server puts in some addresses; jf sends it as a header.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Only returns a changed string.')]
    param([AllowEmptyString()][string]$Url)
    [regex]::Replace([regex]::Replace($Url, '(?i)(?<=[?&])api_?key=[^&]*(&|$)', ''), '[?&]$', '')
}

function ConvertTo-JfLanguageCode {
    <#
    .SYNOPSIS
        Normalizes a language code so 'hu', 'hun' and 'hu-HU' compare equal (also 'ger' and 'deu').
    #>
    param([AllowNull()][AllowEmptyString()][string]$Code)
    $c = ("$Code".Trim().ToLowerInvariant() -split '[-_]')[0]
    if ($c.Length -eq 2) {
        try { $c = [cultureinfo]::GetCultureInfo($c).ThreeLetterISOLanguageName }
        catch [System.Globalization.CultureNotFoundException] { return $c }
    }
    # Languages with two three-letter codes: the older "bibliographic" one, then the current one.
    $current = @{
        alb = 'sqi'; arm = 'hye'; baq = 'eus'; bur = 'mya'; chi = 'zho'; cze = 'ces'; dut = 'nld'
        fre = 'fra'; geo = 'kat'; ger = 'deu'; gre = 'ell'; ice = 'isl'; mac = 'mkd'; may = 'msa'
        per = 'fas'; rum = 'ron'; slo = 'slk'; tib = 'bod'; wel = 'cym'
    }
    if ($current.ContainsKey($c)) { return $current[$c] }
    $c
}

function Get-JfSubtitleUrl {
    <#
    .SYNOPSIS
        Returns the URL of an external subtitle stream, or '' for formats the server cannot send.
    #>
    param([Parameter(Mandatory)][string]$ItemId, [Parameter(Mandatory)][object]$Source, [Parameter(Mandatory)][object]$Stream)
    $delivery = [string](Get-JfProp $Stream 'DeliveryUrl' -Default '')
    if ($delivery) {
        if ($delivery -match '^https?://') { return $delivery }
        $delivery = Remove-JfUrlToken $delivery
        return Get-JfUrl -BaseUrl $script:Jf.ServerUrl -Path $delivery
    }
    $extension = switch (Get-JfProp $Stream 'Codec' -Default '') {
        { $_ -in 'subrip', 'srt' } { 'srt' }
        'ass' { 'ass' }
        'ssa' { 'ssa' }
        { $_ -in 'webvtt', 'vtt' } { 'vtt' }
        default { '' }
    }
    if (-not $extension) { return '' }
    Get-JfUrl -BaseUrl $script:Jf.ServerUrl -Path "/Videos/$ItemId/$($Source.Id)/Subtitles/$($Stream.Index)/0/Stream.$extension"
}

function ConvertTo-JfEdlValue {
    <#
    .SYNOPSIS
        Escapes text for an mpv EDL URL as '%<byte count>%<text>'.
    #>
    param([AllowEmptyString()][string]$Text)
    '%{0}%{1}' -f [System.Text.Encoding]::UTF8.GetByteCount($Text), $Text
}

function Get-JfLanguageMatch {
    <#
    .SYNOPSIS
        Returns the position of the best track for a list of languages ('jpn,eng'), or -1.
    #>
    param([AllowEmptyCollection()][object[]]$Track, [AllowEmptyString()][string]$Language)
    foreach ($wanted in @($Language.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
        $code = ConvertTo-JfLanguageCode $wanted
        $matching = @(for ($i = 0; $i -lt $Track.Count; $i++) {
                if ((ConvertTo-JfLanguageCode (Get-JfProp $Track[$i] 'Language' -Default '')) -eq $code) { $i }
            })
        if ($matching.Count -eq 0) { continue }
        # A forced track only covers foreign dialogue, so take a full one when there is one.
        $full = @($matching | Where-Object { -not (Get-JfProp $Track[$_] 'IsForced' -Default $false) })
        if ($full.Count -gt 0) { return $full[0] }
        return $matching[0]
    }
    -1
}

function Get-JfSubtitleFile {
    <#
    .SYNOPSIS
        Returns the mpv option that loads one subtitle file, or nothing if it cannot be loaded.
    .DESCRIPTION
        The file is wrapped in a small EDL, which is how mpv accepts a language and a title for
        it; otherwise every one of them would be listed as 'Stream.srt'.
    #>
    param([Parameter(Mandatory)][string]$ItemId, [Parameter(Mandatory)][object]$Source, [Parameter(Mandatory)][object]$Stream)
    $url = Get-JfSubtitleUrl -ItemId $ItemId -Source $Source -Stream $Stream
    if (-not $url) {
        Show-JfTrace "Skipping subtitle $($Stream.Index): format '$(Get-JfProp $Stream 'Codec')' is not supported"
        return
    }
    $title = ConvertTo-JfPlainText (Get-JfProp $Stream 'DisplayTitle' -Default (Get-JfProp $Stream 'Title' -Default 'External'))
    $meta = '!track_meta,title=' + (ConvertTo-JfEdlValue $title)
    $language = [string](Get-JfProp $Stream 'Language' -Default '')
    if ($language) { $meta += ',lang=' + (ConvertTo-JfEdlValue $language) }
    "--sub-files-append=edl://!no_clip;$meta;$(ConvertTo-JfEdlValue $url)"
}

function Get-JfTranscodeSubtitle {
    <#
    .SYNOPSIS
        Builds the mpv options for the subtitles of a converted stream. All of them are separate
        files there, so jf has to say which one to show: -Selected (a stream index, -1 for none).
    #>
    param([Parameter(Mandatory)][string]$ItemId, [Parameter(Mandatory)][object]$Source, [int]$Selected = -1)
    $count = 0
    $show = 'no'
    foreach ($stream in @(Get-JfStream -Source $Source -Type 'Subtitle')) {
        if ((Get-JfProp $stream 'DeliveryMethod') -ne 'External') { continue }
        $file = Get-JfSubtitleFile -ItemId $ItemId -Source $Source -Stream $stream
        if (-not $file) { continue }
        $file
        $count++
        if ($stream.Index -eq $Selected) { $show = "$count" }
    }
    "--sid=$show"
}

function Get-JfSubtitleArgument {
    <#
    .SYNOPSIS
        Builds the mpv options for external subtitles and for SubtitleLanguages.
    .DESCRIPTION
        mpv always prefers an external subtitle over the embedded ones, whatever --slang says. So
        when there are external files and a preference, jf chooses the track itself with --sid.
        mpv numbers the embedded subtitles first, then the external files in the order given.
    #>
    param([Parameter(Mandatory)][string]$ItemId, [Parameter(Mandatory)][object]$Source)
    $all = @(Get-JfStream -Source $Source -Type 'Subtitle')
    $tracks = [System.Collections.Generic.List[object]]::new()
    foreach ($stream in $all) { if (-not (Get-JfProp $stream 'IsExternal' -Default $false)) { $tracks.Add($stream) } }
    $external = 0
    foreach ($stream in $all) {
        if (-not (Get-JfProp $stream 'IsExternal' -Default $false)) { continue }
        $file = Get-JfSubtitleFile -ItemId $ItemId -Source $Source -Stream $stream
        if (-not $file) { continue }
        $file
        $tracks.Add($stream)
        $external++
    }
    $wanted = @("$($script:Jf.Config.SubtitleLanguages)".Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($wanted.Count -eq 0) { return }
    "--slang=$($wanted -join ',')"
    if ($external -eq 0) { return }
    # Without a match, show nothing rather than an external file in an unwanted language.
    $at = Get-JfLanguageMatch -Track $tracks.ToArray() -Language ($wanted -join ',')
    if ($at -ge 0) { "--sid=$($at + 1)" } else { '--sid=no' }
}

function Get-JfCaFile {
    <#
    .SYNOPSIS
        Windows only: writes the certificate authorities Windows trusts to a PEM file for mpv.
    .DESCRIPTION
        mpv does not check TLS certificates unless told to, and its Windows builds have no list of
        trusted authorities, so --tls-verify=yes alone rejects every server. jf sends the access
        token through mpv, so the check matters. The file only holds public certificates; it is
        written once per run and deleted at the end.
    #>
    if ($script:Jf.CaFile) { return $script:Jf.CaFile }
    $seen = [System.Collections.Generic.HashSet[string]]::new()
    $pem = [System.Text.StringBuilder]::new()
    foreach ($location in 'CurrentUser', 'LocalMachine') {
        foreach ($name in 'Root', 'CA') {
            $store = [System.Security.Cryptography.X509Certificates.X509Store]::new($name, $location)
            try {
                $store.Open('ReadOnly')
                foreach ($certificate in $store.Certificates) {
                    if ($seen.Add($certificate.Thumbprint)) { $null = $pem.Append($certificate.ExportCertificatePem()).Append("`n") }
                }
            }
            finally { $store.Dispose() }
        }
    }
    $file = Join-Path (New-JfTempFolder) 'ca.pem'
    [System.IO.File]::WriteAllText($file, $pem.ToString())
    $script:Jf.CaFile = $file
    $file
}

function Get-JfMediaTitle {
    <#
    .SYNOPSIS
        Returns the title for mpv's window: 'Show - S01E03 - Title' or 'Movie (2019)'.
    #>
    param([Parameter(Mandatory)][object]$Item)
    $title = Get-JfItemTitle $Item
    if ((Get-JfProp $Item 'Type') -ne 'Episode') { return $title }
    $series = ConvertTo-JfPlainText (Get-JfProp $Item 'SeriesName' -Default '')
    (@($series, (Get-JfEpisodeCode $Item), $title) | Where-Object { $_ }) -join " $($script:Jf.Sym.Dash) "
}

function Get-JfShortTitle {
    <#
    .SYNOPSIS
        Returns 'S01E03 - Title' for an episode, or the plain title for anything else.
    #>
    param([Parameter(Mandatory)][object]$Item)
    $title = Get-JfItemTitle $Item
    if ((Get-JfProp $Item 'Type') -ne 'Episode') { return $title }
    (@((Get-JfEpisodeCode $Item), $title) | Where-Object { $_ }) -join " $($script:Jf.Sym.Dash) "
}

function Get-JfStreamUrl {
    <#
    .SYNOPSIS
        Returns the URL that serves the original file. It never contains the token.
    #>
    param([Parameter(Mandatory)][string]$ItemId, [Parameter(Mandatory)][object]$Source)
    Get-JfUrl -BaseUrl $script:Jf.ServerUrl -Path "/Videos/$ItemId/stream" -Query ([ordered]@{ static = $true; mediaSourceId = $Source.Id })
}

function Get-JfMpvArgument {
    <#
    .SYNOPSIS
        Builds mpv's arguments, one array element per argument (no quoting needed).
    #>
    param(
        [Parameter(Mandatory)][object]$Item,
        # From Get-JfPlaybackInfo: the stream's Url and the options for its Subtitles.
        [Parameter(Mandatory)][object]$Playback,
        [long]$StartTicks = 0,
        [AllowEmptyString()][string]$IpcPath,
        [AllowEmptyString()][string]$LogFile
    )
    "--force-media-title=$(Get-JfMediaTitle $Item)"
    if ($StartTicks -gt 0) {
        '--start=' + ($StartTicks / [double]$script:TicksPerSecond).ToString('0.###', [cultureinfo]::InvariantCulture)
    }
    # -append adds one header without splitting on commas. The token stays out of the URL.
    "--http-header-fields-append=Authorization: MediaBrowser Token=`"$([uri]::EscapeDataString($script:Jf.Token))`""
    if ($IpcPath) { "--input-ipc-server=$IpcPath" }
    if ($script:Jf.Config.AudioLanguages) { "--alang=$($script:Jf.Config.AudioLanguages -replace '\s', '')" }
    $Playback.Subtitles
    # The last --sid counts. The subtitles are still loaded, so j in mpv can show them.
    if (-not $script:Jf.Config.ShowSubtitles) { '--sid=no' }
    if ($script:Jf.Config.SubtitleSize -ne 100) {
        '--sub-scale=' + ($script:Jf.Config.SubtitleSize / 100.0).ToString('0.##', [cultureinfo]::InvariantCulture)
    }
    if ($script:Jf.Config.Fullscreen) { '--fullscreen=yes' }
    if ($script:Jf.Config.RememberVolume -and $script:Jf.Config.Volume -ge 0) { "--volume=$($script:Jf.Config.Volume)" }
    # Jellyfin owns resume points, so mpv neither saves nor uses its own (Shift+Q in mpv).
    '--save-position-on-quit=no', '--resume-playback=no'
    '--keep-open=no', '--idle=no', '--ytdl=no', '--terminal=no'
    if ($script:Jf.Insecure) { '--tls-verify=no' }
    elseif ($script:Jf.ServerUrl -like 'https:*') {
        '--tls-verify=yes'
        if ($IsWindows) { "--tls-ca-file=$(Get-JfCaFile)" }
    }
    if ($LogFile) { "--log-file=$LogFile" }
    foreach ($extra in $script:Jf.Config.MpvExtraArgs) { $extra }
    '--', $Playback.Url
}

function Get-JfIpcPath {
    <#
    .SYNOPSIS
        Returns a new, unguessable address for mpv's control channel.
    #>
    $name = "jf-cli-$([guid]::NewGuid().ToString('N'))"
    if ($IsWindows) { return "\\.\pipe\$name" }
    Join-Path ([System.IO.Path]::GetTempPath()) "$name.sock"
}

function Get-JfMpvPath {
    <#
    .SYNOPSIS
        Finds mpv once per run; explains how to install it when it is missing.
    #>
    if (-not $script:Jf.MpvPath) {
        $script:Jf.MpvPath = Find-JfTool -Name mpv -Override $script:Jf.Config.MpvPath
        if (-not $script:Jf.MpvPath) {
            throw [JfException]::new("mpv was not found. Install it with: $(@(Get-JfInstallHint -Name mpv) -join ', then ')")
        }
        Show-JfTrace "mpv: $($script:Jf.MpvPath)"
    }
    $script:Jf.MpvPath
}

function Start-JfMpv {
    <#
    .SYNOPSIS
        Starts mpv and returns its process. ArgumentList quotes each argument correctly;
        Start-Process -ArgumentList would break titles with spaces and quotes.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Internal helper that starts the player the user just asked for; -WhatIf has no use here.')]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string[]]$Argument)
    $info = [System.Diagnostics.ProcessStartInfo]::new($Path)
    $info.UseShellExecute = $false
    foreach ($a in $Argument) { $info.ArgumentList.Add($a) }
    Show-JfTrace "mpv $($Argument -join ' ')"
    try { [System.Diagnostics.Process]::Start($info) }
    catch { throw [JfException]::new("mpv could not be started ($Path): $($_.Exception.InnerException.Message)") }
}

function Stop-JfMpv {
    <#
    .SYNOPSIS
        Closes the mpv that jf started; ends it if it does not close within 3 seconds.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Internal helper that only stops the player jf itself started.')]
    param([Parameter(Mandatory)][System.Diagnostics.Process]$Process)
    if ($Process.HasExited) { return }
    if ($Process.CloseMainWindow() -and $Process.WaitForExit(3000)) { return }
    try { $Process.Kill() }
    catch [System.InvalidOperationException] { Show-JfTrace 'mpv had already closed.' }
}

function Connect-JfMpv {
    <#
    .SYNOPSIS
        Connects to mpv's control channel, retrying while mpv starts. Returns $null on failure.
    .DESCRIPTION
        Windows: a named pipe. Elsewhere: a Unix domain socket. The pipe must be opened as
        Asynchronous; otherwise sending a command would wait for the read that is pending.
    #>
    param(
        [Parameter(Mandatory)][string]$IpcPath,
        [Parameter(Mandatory)][System.Diagnostics.Process]$Process,
        [int]$TimeoutMs = 5000
    )
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($watch.ElapsedMilliseconds -lt $TimeoutMs -and -not $Process.HasExited) {
        $stream = $null
        try {
            if ($IsWindows) {
                $stream = [System.IO.Pipes.NamedPipeClientStream]::new('.', ($IpcPath -replace '^\\\\\.\\pipe\\', ''), 'InOut', 'Asynchronous')
                $stream.Connect(250)
            }
            else {
                $socket = [System.Net.Sockets.Socket]::new('Unix', 'Stream', 'Unspecified')
                try { $socket.Connect([System.Net.Sockets.UnixDomainSocketEndPoint]::new($IpcPath)) }
                catch { $socket.Dispose(); throw }
                $stream = [System.Net.Sockets.NetworkStream]::new($socket, $true)
            }
            $utf8 = [System.Text.UTF8Encoding]::new($false)
            $writer = [System.IO.StreamWriter]::new($stream, $utf8)
            $writer.NewLine = "`n"
            $writer.AutoFlush = $true
            return @{ Stream = $stream; Reader = [System.IO.StreamReader]::new($stream, $utf8); Writer = $writer; Pending = $null; Closed = $false }
        }
        catch {
            if ($stream) { $stream.Dispose() }
            Start-Sleep -Milliseconds 50
        }
    }
    $null
}

function Send-JfMpvCommand {
    <#
    .SYNOPSIS
        Sends one command to mpv, for example 'quit'. Returns $false if the channel is gone.
    #>
    param([AllowNull()][hashtable]$Ipc, [Parameter(Mandatory)][object[]]$Command)
    if (-not $Ipc -or $Ipc.Closed) { return $false }
    try { return $Ipc.Writer.WriteLineAsync((ConvertTo-Json -InputObject @{ command = $Command } -Compress)).Wait(1000) }
    catch {
        $Ipc.Closed = $true
        return $false
    }
}

function Read-JfMpvLine {
    <#
    .SYNOPSIS
        Returns the next line from mpv, or $null if none arrives in time. Never blocks longer
        than -TimeoutMs; an unfinished read is kept for the next call. Sets Closed at the end.
    #>
    param([Parameter(Mandatory)][hashtable]$Ipc, [int]$TimeoutMs = 200)
    if ($Ipc.Closed) { return $null }
    try {
        if ($null -eq $Ipc.Pending) { $Ipc.Pending = $Ipc.Reader.ReadLineAsync() }
        if (-not $Ipc.Pending.Wait($TimeoutMs)) { return $null }
        $line = $Ipc.Pending.Result
        $Ipc.Pending = $null
    }
    catch { $line = $null }
    if ($null -eq $line) { $Ipc.Closed = $true }
    $line
}

function Get-JfPlayerState {
    <#
    .SYNOPSIS
        Returns a fresh record of what mpv is doing. Position is the last known one, in ticks.
    #>
    param([long]$StartTicks = 0)
    @{
        Started = $false; Position = $StartTicks; Duration = 0L; Paused = $false; Eof = $false; EndReason = ''
        Volume = -1; FirstVolume = -1
        SkipAsked = $false; SkippedTo = 0L; SkipClock = $null   # see Sync-JfSkip
    }
}

function Update-JfPlayerState {
    <#
    .SYNOPSIS
        Applies one JSON line from mpv to the player state; everything unknown is ignored.
    .DESCRIPTION
        mpv sends time-pos without a value when a file ends. The last good position is kept then,
        because that is the one to report to Jellyfin.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Only changes the in-memory record passed in.')]
    param([Parameter(Mandatory)][hashtable]$State, [AllowEmptyString()][string]$Line)
    try { $message = ConvertFrom-Json -InputObject $Line }
    catch { return }
    $kind = Get-JfProp $message 'event'
    if ($kind -eq 'end-file') {
        $State.EndReason = [string](Get-JfProp $message 'reason' -Default '')
        return
    }
    if ($kind -eq 'client-message') {
        if ((Get-JfProp $message 'args') -contains 'jf-skip') { $State.SkipAsked = $true }
        return
    }
    $data = Get-JfProp $message 'data'
    if ($kind -ne 'property-change' -or $null -eq $data) { return }
    switch (Get-JfProp $message 'name') {
        'time-pos' {
            $position = [long]([math]::Max(0.0, [double]$data) * $script:TicksPerSecond)
            # Right after a skip, mpv still sends a few positions from before it.
            $isOld = $State.SkipClock -and $State.SkipClock.ElapsedMilliseconds -lt 3000 -and $position -lt $State.SkippedTo - $script:TicksPerSecond
            if (-not $isOld) { $State.Position = $position }
            $State.Started = $true
        }
        'duration' { $State.Duration = [long]([double]$data * $script:TicksPerSecond) }
        'pause' { $State.Paused = [bool]$data }
        'eof-reached' { $State.Eof = [bool]$data }
        'volume' {
            $State.Volume = [int][math]::Round([double]$data)
            if ($State.FirstVolume -lt 0) { $State.FirstVolume = $State.Volume }
        }
    }
}

function Get-JfStopPosition {
    <#
    .SYNOPSIS
        Decides what to report when playback ends. Returns @{ Ticks; Finished; EndedEarly }.
    .DESCRIPTION
        Finished means the last 5 seconds were reached, or mpv hit the end of the file. mpv also
        says "end of file" when the connection drops, so that only counts past 90% of the length;
        before that it is EndedEarly and the real position is kept.
    #>
    param([Parameter(Mandatory)][hashtable]$State, [long]$RunTime = 0)
    if ($RunTime -le 0) { $RunTime = $State.Duration }
    $atEnd = $State.Eof -or $State.EndReason -eq 'eof'
    $margin = [math]::Min(5 * $script:TicksPerSecond, $RunTime / 10)
    $finished = $State.Started -and $(
        if ($RunTime -le 0) { $atEnd }
        else { $State.Position -ge $RunTime - $margin -or ($atEnd -and $State.Position -ge 0.9 * $RunTime) }
    )
    [pscustomobject]@{
        Ticks      = if ($finished) { [math]::Max($RunTime, $State.Position) } else { $State.Position }
        Finished   = [bool]$finished
        EndedEarly = [bool]($State.Started -and -not $finished -and ($atEnd -or $State.EndReason -eq 'error'))
    }
}

function Get-JfPlaySession {
    <#
    .SYNOPSIS
        Returns the record used to report one playback to Jellyfin.
    #>
    param([Parameter(Mandatory)][object]$Item, [Parameter(Mandatory)][object]$Playback, [long]$StartTicks = 0)
    @{
        ItemId        = $Item.Id
        MediaSourceId = $Playback.Source.Id
        PlaySessionId = $Playback.PlaySessionId
        PlayMethod    = $Playback.PlayMethod
        StartTicks    = $StartTicks
        IntervalMs    = 1000 * [math]::Max(1, $script:Jf.Config.SyncIntervalSeconds)
        Clock         = [System.Diagnostics.Stopwatch]::StartNew()
        Paused        = $false
        Started       = $false
        Warned        = $false
    }
}

function Send-JfPlaybackReport {
    <#
    .SYNOPSIS
        Reports Start, Progress or Stop to Jellyfin. Returns $true on success.
    .DESCRIPTION
        Never throws: a network problem must not end playback. The first failure while playing is
        shown once. -NoReauth keeps an expired sign-in from asking for a password mid-film.
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('Start', 'Progress', 'Stop')][string]$Kind,
        [Parameter(Mandatory)][hashtable]$Session,
        [long]$Ticks,
        [bool]$Paused
    )
    $path = @{ Start = '/Sessions/Playing'; Progress = '/Sessions/Playing/Progress'; Stop = '/Sessions/Playing/Stopped' }[$Kind]
    $body = @{ ItemId = $Session.ItemId; MediaSourceId = $Session.MediaSourceId; PositionTicks = $Ticks }
    if ($Session.PlaySessionId) { $body.PlaySessionId = $Session.PlaySessionId }
    if ($Kind -ne 'Stop') { $body += @{ IsPaused = $Paused; IsMuted = $false; CanSeek = $true; PlayMethod = $Session.PlayMethod } }
    try {
        $null = Invoke-JfApi -Method POST -Path $path -Body $body -NoReauth -TimeoutSec 5
        return $true
    }
    catch {
        Show-JfTrace "  $Kind report failed: $($_.Exception.Message)"
        if ($Kind -ne 'Stop' -and -not $Session.Warned) {
            $Session.Warned = $true
            Show-JfWarning "Progress is not being saved right now: $(Hide-JfSecret $_.Exception.Message) Playback continues, and jf keeps trying."
        }
        return $false
    }
}

function Sync-JfPlayback {
    <#
    .SYNOPSIS
        Sends whatever report is due: Start once the video really plays, then Progress at every
        interval and at once when pause changes.
    .DESCRIPTION
        Start waits for the first position because Jellyfin resets an item's watched state when
        playback starts; an mpv that fails to open the file must not cause that.
    #>
    param([Parameter(Mandatory)][hashtable]$Session, [Parameter(Mandatory)][hashtable]$State)
    if (-not $State.Started) { return }
    if ($Session.Started -and $State.Paused -eq $Session.Paused -and $Session.Clock.ElapsedMilliseconds -lt $Session.IntervalMs) { return }
    $Session.Paused = $State.Paused
    $Session.Clock.Restart()
    if ($Session.Started) {
        $null = Send-JfPlaybackReport -Kind Progress -Session $Session -Ticks $State.Position -Paused $State.Paused
        return
    }
    $Session.Started = $true
    $null = Send-JfPlaybackReport -Kind Start -Session $Session -Ticks $Session.StartTicks -Paused $State.Paused
}

function Complete-JfPlayback {
    <#
    .SYNOPSIS
        Reports the end of playback and tells the user what was saved.
    .DESCRIPTION
        Jellyfin itself marks an item watched from the reported position. jf only does that
        directly when the stop report fails at the end of an item.
    #>
    param([Parameter(Mandatory)][hashtable]$Session, [Parameter(Mandatory)][object]$End)
    $at = Format-JfPosition $End.Ticks
    if (Send-JfPlaybackReport -Kind Stop -Session $Session -Ticks $End.Ticks) {
        if ($End.Finished) { Show-JfSuccess "$($script:Jf.Sym.Check) Watched to the end." }
        else { Show-JfLine "Stopped at $at." }
        return
    }
    if ($End.Finished) {
        try {
            $null = Invoke-JfApi -Method POST -Path "/UserPlayedItems/$($Session.ItemId)" -Query @{ userId = $script:Jf.UserId } -NoReauth -TimeoutSec 10
            Show-JfSuccess "$($script:Jf.Sym.Check) Marked as watched."
            return
        }
        catch { Show-JfTrace "  mark as watched failed: $($_.Exception.Message)" }
    }
    Show-JfWarning "Jellyfin could not be told where you stopped ($at). Its last saved position may be a little earlier."
}

function Get-JfSegment {
    <#
    .SYNOPSIS
        Returns the parts of an item that jf can skip, in order: Name, Mode (Ask or Auto), Start,
        End (ticks) and Done.
    .DESCRIPTION
        Jellyfin 10.10 and newer keeps these. A plugin on the server, such as Intro Skipper, finds
        them. Without that data, or when it cannot be loaded, there is simply nothing to skip.
    #>
    param([Parameter(Mandatory)][object]$Item, [long]$RunTime = 0)
    $config = $script:Jf.Config
    $kinds = @{
        Intro   = @{ Name = 'intro'; Mode = $config.SkipIntro }
        Recap   = @{ Name = 'recap'; Mode = $config.SkipRecap }
        Outro   = @{ Name = 'credits'; Mode = $config.SkipCredits }
        Preview = @{ Name = 'preview'; Mode = $config.SkipCredits }
    }
    if (@($kinds.Values | Where-Object { $_.Mode -ne 'Off' }).Count -eq 0) { return }
    try { $reply = Invoke-JfApi -Path "/MediaSegments/$($Item.Id)" -NoReauth -TimeoutSec 5 }
    catch {
        Show-JfTrace "  nothing to skip: $($_.Exception.Message)"
        return
    }
    $found = @((Get-JfProp $reply 'Items' -Default @()) | Where-Object { $_ } | Sort-Object -Property { [long](Get-JfProp $_ 'StartTicks' -Default 0) })
    foreach ($segment in $found) {
        $kind = $kinds[[string](Get-JfProp $segment 'Type' -Default '')]
        if (-not $kind -or $kind.Mode -eq 'Off') { continue }
        $start = [long](Get-JfProp $segment 'StartTicks' -Default 0)
        $end = [long](Get-JfProp $segment 'EndTicks' -Default 0)
        if ($RunTime -gt 0) { $end = [math]::Min($end, $RunTime) }
        if ($end - $start -lt 3 * $script:TicksPerSecond) { continue }
        [pscustomobject]@{ Name = $kind.Name; Mode = $kind.Mode; Start = $start; End = $end; Done = $false }
    }
}

function Sync-JfSkip {
    <#
    .SYNOPSIS
        Skips the intro, recap or credits that is playing, or shows a button for it in mpv.
    .DESCRIPTION
        A part is skipped by itself only once. Whoever goes back into it wants to see it, and gets
        the button. The button is shown for 10 seconds; Enter works as long as the part lasts.
        Outside these parts, Enter keeps its meaning in mpv.
    #>
    param([Parameter(Mandatory)][hashtable]$Ipc, [Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Skip)
    $asked = $State.SkipAsked
    $State.SkipAsked = $false
    if (-not $State.Started) { return }
    $now = $null
    foreach ($segment in $Skip.Segments) {
        if ($State.Position -ge $segment.Start -and $State.Position -lt $segment.End - $script:TicksPerSecond) {
            $now = $segment
            break
        }
    }
    if ($now -and ($asked -or ($now.Mode -eq 'Auto' -and -not $now.Done))) {
        $now.Done = $true
        if (Send-JfMpvCommand -Ipc $Ipc -Command 'seek', ($now.End / [double]$script:TicksPerSecond), 'absolute+exact') {
            $State.Position = $now.End
            $State.SkippedTo = $now.End
            $State.SkipClock = [System.Diagnostics.Stopwatch]::StartNew()
            $null = Send-JfMpvCommand -Ipc $Ipc -Command 'show-text', "Skipped the $($now.Name)", 2000
            $now = $null
        }
    }
    if ($now -ne $Skip.Current) {
        if ($now) {
            if (-not $Skip.HasKey) {
                $Skip.HasKey = Send-JfMpvCommand -Ipc $Ipc -Command 'define-section', 'jf-skip', "ENTER script-message jf-skip`nKP_ENTER script-message jf-skip", 'force'
            }
            $null = Send-JfMpvCommand -Ipc $Ipc -Command 'enable-section', 'jf-skip'
            $null = Send-JfMpvCommand -Ipc $Ipc -Command 'osd-overlay', 1, 'ass-events', (Get-JfSkipButton $now.Name), 0, 720, 2000, $false, $false   # 2000: in front of the controls
            $Skip.Clock = [System.Diagnostics.Stopwatch]::StartNew()
        }
        else { $null = Send-JfMpvCommand -Ipc $Ipc -Command 'disable-section', 'jf-skip' }
    }
    if ($Skip.Clock -and (-not $now -or $Skip.Clock.ElapsedMilliseconds -gt 10000)) {
        $null = Send-JfMpvCommand -Ipc $Ipc -Command 'osd-overlay', 1, 'none', ''
        $Skip.Clock = $null
    }
    $Skip.Current = $now
}

function Get-JfSkipButton {
    <#
    .SYNOPSIS
        Returns the skip button in the text format of mpv's overlays (ASS), for the bottom right.
    .DESCRIPTION
        It sits above the place where mpv's controls appear. Scripts such as ModernX darken the
        bottom of the video behind their buttons, which would otherwise hide it.
    #>
    param([Parameter(Mandatory)][string]$Name)
    # A thick, slightly soft outline makes the box around the text. The empty last line lifts it.
    "{\an3\fs30\bord12\blur1\3c&H242424&\1c&HFFFFFF&}Skip $Name\h\h{\1c&HDCA400&}Enter\N{\fs110\bord0}\h"
}

function Save-JfVolume {
    <#
    .SYNOPSIS
        Keeps the volume for the next video, if it was changed in mpv.
    #>
    param([Parameter(Mandatory)][hashtable]$State)
    if (-not $script:Jf.Config.RememberVolume -or $State.Volume -lt 0 -or $State.Volume -eq $State.FirstVolume) { return }
    $script:Jf.Config.Volume = $State.Volume
    try {
        # Read again first, so that settings changed in another window meanwhile are not lost.
        $config = Read-JfConfig -Path $script:Jf.ConfigPath
        $config.Volume = $State.Volume
        Save-JfConfig -Config $config -Path $script:Jf.ConfigPath
    }
    catch { Show-JfTrace "  the volume could not be saved: $($_.Exception.Message)" }
}

function Test-JfStopKey {
    <#
    .SYNOPSIS
        Reads all waiting key presses; returns $true if Ctrl+C was among them. Other keys are
        dropped, so they do not end up in the next menu.
    #>
    $stop = $false
    while (-not [Console]::IsInputRedirected -and [Console]::KeyAvailable) {
        $key = [Console]::ReadKey($true)
        if ($key.Key -eq 'C' -and $key.Modifiers.HasFlag([ConsoleModifiers]::Control)) { $stop = $true }
    }
    $stop
}

function Watch-JfMpv {
    <#
    .SYNOPSIS
        Follows mpv until it closes: keeps the player state current, sends the reports that are
        due, skips intros and credits, and closes mpv on Ctrl+C. Returns $true if the user pressed Ctrl+C.
    #>
    param(
        [Parameter(Mandatory)][System.Diagnostics.Process]$Process,
        [Parameter(Mandatory)][string]$IpcPath,
        [Parameter(Mandatory)][hashtable]$State,
        [AllowNull()][hashtable]$Session,
        [AllowNull()][hashtable]$Skip
    )
    $ipc = $null
    $stopClock = $null
    try {
        $ipc = Connect-JfMpv -IpcPath $IpcPath -Process $Process
        if ($ipc) {
            $id = 0
            foreach ($property in 'time-pos', 'pause', 'duration', 'eof-reached', 'volume') {
                $id++
                $null = Send-JfMpvCommand -Ipc $ipc -Command 'observe_property', $id, $property
            }
        }
        elseif ($Session -and -not $Process.HasExited) {
            Show-JfWarning 'jf could not connect to mpv, so progress will not be saved this time.'
        }
        while (-not $Process.HasExited) {
            if ((Test-JfStopKey) -and -not $stopClock) {
                $stopClock = [System.Diagnostics.Stopwatch]::StartNew()
                if (-not (Send-JfMpvCommand -Ipc $ipc -Command 'quit')) { $null = $Process.CloseMainWindow() }
            }
            if ($stopClock -and $stopClock.ElapsedMilliseconds -gt 3000) { Stop-JfMpv -Process $Process }
            if ($ipc -and -not $ipc.Closed) {
                $line = Read-JfMpvLine -Ipc $ipc
                if ($line) { Update-JfPlayerState -State $State -Line $line }
                if ($Skip -and -not $stopClock) { Sync-JfSkip -Ipc $ipc -State $State -Skip $Skip }
            }
            else { $null = $Process.WaitForExit(200) }
            if ($Session -and -not $stopClock) { Sync-JfPlayback -Session $Session -State $State }
        }
        # mpv's last words, among them the reason the file ended.
        while ($ipc -and -not $ipc.Closed) {
            $line = Read-JfMpvLine -Ipc $ipc -TimeoutMs 500
            if ($null -eq $line) { break }
            Update-JfPlayerState -State $State -Line $line
        }
    }
    finally {
        Stop-JfMpv -Process $Process   # only still running if jf itself is being ended
        if ($ipc) { $ipc.Stream.Dispose() }
    }
    [bool]$stopClock
}

function Get-JfPlaybackProblem {
    <#
    .SYNOPSIS
        Explains why mpv failed, by asking the server for the same stream.
    #>
    param([int]$ExitCode, [Parameter(Mandatory)][string]$Url)
    if ($ExitCode -eq 1) { return 'mpv did not accept its options. Check MpvExtraArgs in the config.' }
    $status = 0
    try {
        $response = Invoke-WebRequest -Uri $Url -Method Head -TimeoutSec 15 -SkipCertificateCheck:([bool]$script:Jf.Insecure) `
            -Headers @{ Authorization = Get-JfAuthHeader -Token $script:Jf.Token -DeviceId $script:Jf.DeviceId }
        $status = [int]$response.StatusCode
    }
    catch { $status = Get-JfHttpStatus $_ }
    if ($status -in 401, 403) { return "The server refused the stream ($status). Your account may not be allowed to play this, or your sign-in has expired." }
    if ($status -eq 404) { return 'The server cannot find the file. It may have been moved or deleted; a library scan would show that.' }
    if ($status -ge 500) { return "The server had an error while opening the file ($status)." }
    if ($status -eq 0) { return 'The server could not be reached. Check your network connection.' }
    'The server offers the file, but mpv could not open it. It may be damaged, use a format mpv cannot play, or mpv could not verify the certificate of the server.'
}

function Save-JfMpvLog {
    <#
    .SYNOPSIS
        Copies mpv's log to its final place with the token removed, and deletes the original
        (mpv writes its whole command line into it). Returns the new path.
    #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $final = Join-Path ([System.IO.Path]::GetTempPath()) 'jf-cli-mpv.log'
    [System.IO.File]::WriteAllText($final, (Hide-JfSecret ([System.IO.File]::ReadAllText($Path))))
    Remove-Item -LiteralPath $Path -Force
    $final
}

function Invoke-JfPlayer {
    <#
    .SYNOPSIS
        Plays an item in mpv from the given position, reports to Jellyfin, and waits until mpv
        closes. Returns @{ Played; Finished; Ticks }.
    .DESCRIPTION
        While mpv runs, Ctrl+C is read as an ordinary key. A normal Ctrl+C would end the whole
        script, and PowerShell cannot continue to a menu from there. The stop report is in a
        finally block, so it is also sent when something else ends jf.
    #>
    param([Parameter(Mandatory)][object]$Item, [Parameter(Mandatory)][object]$Playback, [long]$StartTicks = 0)
    $mpv = Get-JfMpvPath
    $rawLog = if ($script:Jf.Trace) { Join-Path (New-JfTempFolder) 'mpv.log' } else { '' }
    $ipcPath = Get-JfIpcPath
    $arguments = @(Get-JfMpvArgument -Item $Item -Playback $Playback -StartTicks $StartTicks -IpcPath $ipcPath -LogFile $rawLog)
    $state = Get-JfPlayerState -StartTicks $StartTicks
    $noSync = [bool](Get-JfProp $script:Jf.Run 'NoSync' -Default $false)
    $session = if ($noSync) { $null } else { Get-JfPlaySession -Item $Item -Playback $Playback -StartTicks $StartTicks }
    $runTime = [long](Get-JfProp $Playback.Source 'RunTimeTicks' -Default (Get-JfProp $Item 'RunTimeTicks' -Default 0))

    $segments = @(Get-JfSegment -Item $Item -RunTime $runTime)
    $skip = if ($segments.Count -gt 0) { @{ Segments = $segments; Current = $null; Clock = $null; HasKey = $false } } else { $null }

    $from = if ($StartTicks -gt 0) { " from $(Format-JfPosition $StartTicks)" } else { '' }
    $hint = if ($noSync) { 'q in mpv to stop; progress is not saved' } else { 'q in mpv to stop' }
    # Without this, a missing skip button looks like a fault of jf or mpv.
    if ((Get-JfProp $Item 'Type') -eq 'Episode' -and $script:Jf.Config.SkipIntro -ne 'Off' -and @($segments | Where-Object { $_.Name -eq 'intro' }).Count -eq 0) {
        $hint += '; no intro times from the server'
    }
    $transcode = $Playback.PlayMethod -eq 'Transcode'
    if ($transcode) { $from += " at $(Format-JfBitrate $script:Jf.Run.Bitrate)" }
    Show-JfSuccess "$($script:Jf.Sym.Play) Playing $(Get-JfShortTitle $Item)$from ($hint)"

    $log = ''
    $process = $null
    $stopped = $false
    $exitCode = 0
    $hasKeyboard = -not [Console]::IsInputRedirected
    if ($hasKeyboard) { [Console]::TreatControlCAsInput = $true }
    try {
        $process = Start-JfMpv -Path $mpv -Argument $arguments
        $stopped = Watch-JfMpv -Process $process -IpcPath $ipcPath -State $state -Session $session -Skip $skip
        $exitCode = $process.ExitCode
    }
    finally {
        $end = Get-JfStopPosition -State $state -RunTime $runTime
        if ($session -and $session.Started) { Complete-JfPlayback -Session $session -End $end }
        if ($transcode) { Stop-JfTranscode -PlaySessionId $Playback.PlaySessionId }
        if ($process) { $process.Dispose() }
        Save-JfVolume -State $state
        if ($rawLog) { $log = Save-JfMpvLog -Path $rawLog }
        if ($hasKeyboard) {
            $null = Test-JfStopKey
            [Console]::TreatControlCAsInput = $false
        }
    }
    if (-not $stopped -and -not $state.Started -and $exitCode -in 1, 2) {
        Show-JfWarning "mpv could not play this. $(Get-JfPlaybackProblem -ExitCode $exitCode -Url $arguments[-1])"
        if ($log) { foreach ($line in (Get-Content -LiteralPath $log -Tail 15)) { Show-JfTrace "  $line" } }
    }
    elseif ($end.EndedEarly) {
        Show-JfWarning "The video ended early, at $(Format-JfPosition $end.Ticks) of $(Format-JfPosition $runTime). The connection may have dropped, so it was not marked as watched."
    }
    if ($log) { Show-JfTrace "mpv log: $log" }
    [pscustomobject]@{ Played = $state.Started; Finished = $end.Finished; Ticks = $end.Ticks }
}

function Update-JfScreenItem {
    <#
    .SYNOPSIS
        Refreshes the watched state of items, their seasons and their series in every open list,
        so the lists show the current state after playing or marking something.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Only changes the in-memory lists behind the menus.')]
    param([Parameter(Mandatory)][object[]]$Item)
    $ids = @(foreach ($one in $Item) { foreach ($field in 'Id', 'SeasonId', 'SeriesId') { Get-JfProp $one $field } }) |
        Where-Object { $_ } | Select-Object -Unique
    $ids = @($ids)
    $data = @{}
    try {
        for ($i = 0; $i -lt $ids.Count; $i += 50) {
            $some = $ids[$i..([math]::Min($i + 49, $ids.Count - 1))]
            $page = Invoke-JfApi -Path '/Items' -Query @{ userId = $script:Jf.UserId; ids = $some; enableImages = $false }
            foreach ($entry in @($page.Items)) { $data[[string](Get-JfProp $entry 'Id')] = Get-JfProp $entry 'UserData' }
        }
    }
    catch [JfException] {
        Show-JfTrace "Could not refresh the lists: $($_.Exception.Message)"
        return
    }
    foreach ($screen in $script:Jf.Nav) {
        if (-not $screen.ContainsKey('Items')) { continue }
        foreach ($entry in $screen.Items) {
            $new = $data[[string](Get-JfProp $entry 'Id')]
            if ($new) { $entry | Add-Member -NotePropertyName UserData -NotePropertyValue $new -Force }
        }
    }
}

function Switch-JfWatched {
    <#
    .SYNOPSIS
        Marks items watched, or unwatched when all of them already are (ctrl-w).
    #>
    param([Parameter(Mandatory)][object[]]$Item)
    if (Get-JfProp $script:Jf.Run 'NoSync' -Default $false) {
        Show-JfWarning 'Nothing was changed on the server, because jf was started with -NoSync.'
        return
    }
    $unwatched = @($Item | Where-Object { -not (Get-JfProp $_ 'UserData.Played' -Default $false) })
    $method = if ($unwatched.Count -gt 0) { 'POST' } else { 'DELETE' }
    $targets = if ($unwatched.Count -gt 0) { $unwatched } else { $Item }
    foreach ($target in $targets) {
        $null = Invoke-JfApi -Method $method -Path "/UserPlayedItems/$($target.Id)" -Query @{ userId = $script:Jf.UserId }
    }
    Update-JfScreenItem -Item $targets
}

#endregion

#region Downloads --------------------------------------------------------------------------

function ConvertTo-JfFileName {
    <#
    .SYNOPSIS
        Makes a title safe as a file or folder name on Windows (and so everywhere else).
    #>
    param([AllowNull()][AllowEmptyString()][string]$Text, [string]$Default = 'Untitled')
    $name = [regex]::Replace("$Text", '[<>:"/\\|?*\x00-\x1f]', '')
    $name = ($name -replace '\s+', ' ').Trim().TrimEnd('.', ' ')
    if ($name.Length -gt 120) {
        $end = if ([char]::IsHighSurrogate($name[119])) { 119 } else { 120 }
        $name = $name.Substring(0, $end).TrimEnd('.', ' ')
    }
    if (-not $name) { return $Default }
    if ($name -match '^(con|prn|aux|nul|com\d|lpt\d)(\.|$)') { return "_$name" }   # reserved on Windows
    $name
}

function Get-JfDownloadFolder {
    <#
    .SYNOPSIS
        Returns DownloadDir as a full path ('~' and %VARIABLES% are allowed).
    #>
    $folder = [Environment]::ExpandEnvironmentVariables("$($script:Jf.Config.DownloadDir)".Trim())
    if (-not $folder) { $folder = (Get-JfDefaultConfig).DownloadDir }
    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($folder)
}

function Get-JfDownloadPath {
    <#
    .SYNOPSIS
        Returns where an item is saved, without the extension:
        <Series>/Season 01/S01E03 - Title, or Movies/<Title> (<Year>).
    #>
    param([Parameter(Mandatory)][object]$Item)
    $parts = [System.Collections.Generic.List[string]]::new()
    $title = ConvertTo-JfPlainText (Get-JfProp $Item 'Name' -Default '')
    if ((Get-JfProp $Item 'Type') -eq 'Episode') {
        $parts.Add((ConvertTo-JfFileName (Get-JfProp $Item 'SeriesName') -Default 'Unknown series'))
        $season = Get-JfProp $Item 'ParentIndexNumber'
        $seasonName = [string](Get-JfProp $Item 'SeasonName' -Default '')
        if ($null -eq $season) { if ($seasonName) { $parts.Add((ConvertTo-JfFileName $seasonName)) } }
        elseif ([int]$season -eq 0) { $parts.Add('Specials') }
        else { $parts.Add(('Season {0:00}' -f [int]$season)) }
        $code = if ($null -ne (Get-JfProp $Item 'IndexNumber')) { Get-JfEpisodeCode $Item } else { '' }
        $parts.Add((ConvertTo-JfFileName ((@($code, $title) | Where-Object { $_ }) -join ' - ') -Default 'Untitled'))
    }
    else {
        $parts.Add('Movies')
        $year = Get-JfProp $Item 'ProductionYear'
        $name = ConvertTo-JfFileName $title
        $parts.Add($(if ($year) { "$name ($year)" } else { $name }))
    }
    [System.IO.Path]::Combine([string[]](@(Get-JfDownloadFolder) + $parts))
}

function Get-JfDownloadExtension {
    <#
    .SYNOPSIS
        Returns the file extension from the Content-Disposition header, else from Container.
    #>
    param([AllowNull()][object]$Disposition, [AllowNull()][AllowEmptyString()][string]$Container)
    foreach ($field in 'FileNameStar', 'FileName') {
        $name = "$(Get-JfProp $Disposition $field)".Trim('"')
        if ($name -match '\.([A-Za-z0-9]{1,5})$') { return $Matches[1].ToLowerInvariant() }
    }
    # Container can list several names for one format, such as 'mov,mp4,m4a'.
    $names = @("$Container".ToLowerInvariant().Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^[a-z0-9]{1,5}$' })
    if ('mp4' -in $names) { return 'mp4' }
    if ($names.Count -gt 0) { return $names[0] }
    'mkv'
}

function Get-JfHttpClient {
    <#
    .SYNOPSIS
        Returns the .NET client for downloads. Invoke-WebRequest cannot show progress in a
        usable way or be stopped with Ctrl+C without ending jf.
    #>
    $handler = [System.Net.Http.HttpClientHandler]::new()
    if ($script:Jf.Insecure) {
        $handler.ServerCertificateCustomValidationCallback = [System.Net.Http.HttpClientHandler]::DangerousAcceptAnyServerCertificateValidator
    }
    $client = [System.Net.Http.HttpClient]::new($handler, $true)
    $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan   # Wait-JfTransfer watches for stalls
    $client
}

function Show-JfProgress {
    <#
    .SYNOPSIS
        Redraws the one-line progress of a download, cut to the width of the window.
    #>
    param([string]$Name, [long]$Done, [long]$Total, [double]$Seconds)
    if ([Console]::IsOutputRedirected) { return }
    $speed = if ($Seconds -gt 0.5) { $Done / $Seconds } else { 0 }
    $dot = " $($script:Jf.Sym.Dot) "
    $text = if ($Done -gt 0) { Format-JfSize $Done } else { '0 MB' }
    if ($Total -gt 0) { $text = "$([math]::Floor(100.0 * $Done / $Total))%$dot$text of $(Format-JfSize $Total)" }
    if ($speed -gt 0) {
        $text += "$dot$(Format-JfSize ([long]$speed))/s"
        if ($Total -gt $Done) { $text += "$dot$(Format-JfPosition ([long](($Total - $Done) / $speed * $script:TicksPerSecond))) left" }
    }
    $room = [math]::Max(10, $Host.UI.RawUI.WindowSize.Width - $text.Length - 4)
    if ($Name.Length -gt $room) { $Name = $Name.Substring(0, $room - 1) + $script:Jf.Sym.Ellipsis }
    Write-Host "`r$([char]27)[K$Name  $text" -NoNewline
}

function Wait-JfTransfer {
    <#
    .SYNOPSIS
        Waits for a .NET task while showing progress. Returns $false when Ctrl+C was pressed.
        Throws when nothing arrives for a minute, or with the task's own error.
    #>
    param(
        [Parameter(Mandatory)][System.Threading.Tasks.Task]$Task,
        [Parameter(Mandatory)][System.Threading.CancellationTokenSource]$Cancel,
        [AllowNull()][System.IO.Stream]$File,
        [string]$Name,
        [long]$Total,
        [int]$StallSeconds = 60
    )
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $quiet = [System.Diagnostics.Stopwatch]::StartNew()
    $last = 0L
    while ([System.Threading.Tasks.Task]::WaitAny(@($Task), 250) -lt 0) {
        if (Test-JfStopKey) {
            $Cancel.Cancel()
            $null = [System.Threading.Tasks.Task]::WaitAny(@($Task), 5000)
            return $false
        }
        if ($File) {
            $done = $File.Position
            if ($done -ne $last) { $quiet.Restart(); $last = $done }
            Show-JfProgress -Name $Name -Done $done -Total $Total -Seconds $clock.Elapsed.TotalSeconds
        }
        if ($quiet.Elapsed.TotalSeconds -ge $StallSeconds) {
            $Cancel.Cancel()
            $null = [System.Threading.Tasks.Task]::WaitAny(@($Task), 5000)
            throw [JfException]::new("The server sent nothing for $StallSeconds seconds, so the download was stopped.")
        }
    }
    if ($Task.IsFaulted) { throw $Task.Exception.GetBaseException() }
    $true
}

function Test-JfFreeSpace {
    <#
    .SYNOPSIS
        Throws when a drive has less room than a file needs. Network paths are not checked.
    #>
    param([Parameter(Mandatory)][string]$Folder, [long]$Bytes)
    try { $free = [System.IO.DriveInfo]::new([System.IO.Path]::GetPathRoot($Folder)).AvailableFreeSpace }
    catch { return }
    if ($free -lt $Bytes) {
        throw [JfException]::new("Not enough space in $Folder`: the file needs $(Format-JfSize $Bytes), and $(Format-JfSize $free) is free.")
    }
}

function Save-JfDownload {
    <#
    .SYNOPSIS
        Downloads one item. Returns @{ State; Bytes; Path }; State is Saved, Exists or Cancelled.
    .DESCRIPTION
        The data goes to '<name>.part', which only gets its real name once it is complete, so an
        interrupted download never looks finished.
    #>
    param([Parameter(Mandatory)][System.Net.Http.HttpClient]$Client, [Parameter(Mandatory)][object]$Item, [string]$Name)
    $url = Get-JfUrl -BaseUrl $script:Jf.ServerUrl -Path "/Items/$($Item.Id)/Download"
    $result = [pscustomobject]@{ State = 'Cancelled'; Bytes = 0L; Path = '' }
    $cancel = [System.Threading.CancellationTokenSource]::new()
    $request = [System.Net.Http.HttpRequestMessage]::new('GET', $url)
    $null = $request.Headers.TryAddWithoutValidation('Authorization', (Get-JfAuthHeader -Token $script:Jf.Token -DeviceId $script:Jf.DeviceId))
    $null = $request.Headers.TryAddWithoutValidation('User-Agent', "jf-cli/$($script:JfVersion)")
    $response = $null
    $file = $null
    $part = ''
    Show-JfTrace "$($script:Jf.Sym.Arrow) GET $url"
    try {
        $task = $Client.SendAsync($request, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cancel.Token)
        if (-not (Wait-JfTransfer -Task $task -Cancel $cancel -Name $Name)) { return $result }
        $response = $task.Result
        if ([int]$response.StatusCode -eq 403) {
            throw [JfException]::new('Your account may not download from this server. An administrator can allow it: Dashboard > Users > your user > "Allow media downloads".', 403)
        }
        if (-not $response.IsSuccessStatusCode) {
            throw [Microsoft.PowerShell.Commands.HttpResponseException]::new("Status $([int]$response.StatusCode)", $response)
        }
        $headers = $response.Content.Headers
        $total = [long]$(if ($null -ne $headers.ContentLength) { $headers.ContentLength } else { 0 })
        $extension = Get-JfDownloadExtension -Disposition $headers.ContentDisposition -Container (Get-JfProp $Item 'Container' -Default '')
        $target = "$(Get-JfDownloadPath $Item).$extension"
        $result.Path = $target
        $result.Bytes = $total
        if ($total -gt 0 -and [System.IO.File]::Exists($target) -and [System.IO.FileInfo]::new($target).Length -eq $total) {
            $result.State = 'Exists'
            return $result
        }
        $folder = [System.IO.Path]::GetDirectoryName($target)
        $null = [System.IO.Directory]::CreateDirectory($folder)
        Test-JfFreeSpace -Folder $folder -Bytes $total
        $part = "$target.part"
        $file = [System.IO.FileStream]::new($part, 'Create', 'Write', 'Read', 1MB, $true)
        $copy = $response.Content.CopyToAsync($file, $cancel.Token)
        if (-not (Wait-JfTransfer -Task $copy -Cancel $cancel -File $file -Name $Name -Total $total)) { return $result }
        $result.Bytes = $file.Length
        $file.Dispose()
        $file = $null
        if ($total -gt 0 -and $result.Bytes -ne $total) { throw [JfException]::new('The download is incomplete: the connection was closed too early.') }
        [System.IO.File]::Move($part, $target, $true)
        $result.State = 'Saved'
        $result
    }
    catch {
        $failure = $_
        $inner = @(Get-JfExceptionChain $failure.Exception)[-1]
        if ($failure.Exception -is [JfException]) { throw }
        $fileError = $inner -is [System.IO.IOException] -and $inner -isnot [System.Net.Http.HttpIOException]
        if ($part -and $fileError) { throw [JfException]::new("The download stopped: $($inner.Message)") }
        if ($inner -is [System.UnauthorizedAccessException] -or ($fileError -and $result.Path)) {
            throw [JfException]::new("Cannot write to $([System.IO.Path]::GetDirectoryName($result.Path)): $($inner.Message) Check DownloadDir in the settings.")
        }
        if ($part) { throw [JfException]::new("The connection was lost during the download ($($inner.Message)).") }
        throw (ConvertTo-JfApiError -ErrorRecord $failure -Url $url)
    }
    finally {
        Show-JfStatus
        if ($file) { $file.Dispose() }
        if ($part -and [System.IO.File]::Exists($part)) { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue }
        if ($response) { $response.Dispose() }
        $request.Dispose()
        $cancel.Dispose()
    }
}

function Invoke-JfDownload {
    <#
    .SYNOPSIS
        Downloads items one after the other and prints a summary. Returns the number that failed.
    #>
    param([Parameter(Mandatory)][object[]]$Items)
    $count = @{ Saved = 0; Exists = 0; Failed = 0 }
    $bytes = 0L
    $cancelled = $false
    $s = $script:Jf.Style
    $hasKeyboard = -not [Console]::IsInputRedirected
    $client = Get-JfHttpClient
    try {
        for ($i = 0; $i -lt $Items.Count -and -not $cancelled; $i++) {
            $name = if ($Items.Count -gt 1) { "[$($i + 1)/$($Items.Count)] " } else { '' }
            $name += Get-JfMediaTitle $Items[$i]
            try {
                # Fresh details; this also signs in again if the session has expired.
                $item = Get-JfItem -Id $Items[$i].Id
                if ($hasKeyboard) { [Console]::TreatControlCAsInput = $true }   # see Invoke-JfPlayer
                try { $done = Save-JfDownload -Client $client -Item $item -Name $name }
                finally {
                    if ($hasKeyboard) {
                        $null = Test-JfStopKey
                        [Console]::TreatControlCAsInput = $false
                    }
                }
            }
            catch [JfException] {
                $count.Failed++
                Show-JfWarning "$name failed: $($_.Exception.Message)"
                if ($_.Exception.StatusCode -in 401, 403) {
                    $count.Failed += $Items.Count - $i - 1   # the rest would fail the same way
                    break
                }
                continue
            }
            if ($done.State -eq 'Cancelled') {
                $cancelled = $true
                Show-JfWarning "$name cancelled."
                continue
            }
            $count[$done.State]++
            if ($done.State -eq 'Saved') {
                $bytes += $done.Bytes
                Show-JfSuccess "$($script:Jf.Sym.Check) $name ($(Format-JfSize $done.Bytes))"
            }
            else { Show-JfLine "$($s.Dim)$name is already downloaded.$($s.Reset)" }
            $last = $done.Path
        }
    }
    finally { $client.Dispose() }
    $summary = @(
        if ($count.Saved -or -not ($count.Exists + $count.Failed)) {
            "$(Format-JfCount -Count $count.Saved -Singular 'file' -Plural 'files') downloaded$(if ($bytes) { " ($(Format-JfSize $bytes))" })"
        }
        if ($count.Exists) { "$($count.Exists) already there" }
        if ($count.Failed) { "$($count.Failed) failed" }
        if ($cancelled) { 'the rest was cancelled' }
    ) -join ', '
    Show-JfLine "$summary."
    if ($count.Saved + $count.Exists -gt 0) { Show-JfLine "Folder: $([System.IO.Path]::GetDirectoryName($last))" }
    $count.Failed
}

#endregion

#region Settings ---------------------------------------------------------------------------

function Get-JfSettingList {
    <#
    .SYNOPSIS
        Lists what the Settings menu offers. Kind decides how a value is changed; -For leaves out
        what the other interface does not use.
    #>
    param([ValidateSet('All', 'Lists', 'Desktop')][string]$For = 'All')
    $languages = 'Most wanted first, separated by commas, such as jpn,eng'
    $skip = @(
        @{ Value = 'Ask'; Text = 'show a button' }
        @{ Value = 'Auto'; Text = 'skip automatically' }
        @{ Value = 'Off'; Text = 'do not skip' }
    )
    $groups = [ordered]@{
        'Look'                   = @(
            @{
                Key = 'Interface'; Text = 'Interface'; Kind = 'Choice'; Help = 'How jf looks. Changing it switches at once.'
                Option = @(@{ Value = 'Lists'; Text = 'lists' }, @{ Value = 'Desktop'; Text = 'desktop, with posters' })
            }
            @{
                Key = 'AccentColor'; Text = 'Accent color'; Kind = 'Choice'; Only = 'Desktop'; Help = 'The color of what is selected.'
                Option = @('Blue', 'Purple', 'Pink', 'Red', 'Orange', 'Green' | ForEach-Object { @{ Value = $_; Text = $_.ToLowerInvariant() } })
            }
            @{ Key = 'ShowPosters'; Text = 'Show posters'; Kind = 'Switch'; Only = 'Lists'; Help = 'Shows posters in the preview of the lists.' }
            @{ Key = 'ShowSpecials'; Text = 'Show Specials'; Kind = 'Switch'; Help = 'Shows the season with special episodes.' }
            @{ Key = 'HideSpoilers'; Text = 'Hide spoilers'; Kind = 'Switch'; Help = 'Hides text and picture of episodes you have not watched.' }
            @{ Key = 'AsciiOnly'; Text = 'Plain ASCII symbols'; Kind = 'Switch'; Only = 'Lists'; Help = 'For fonts without symbols such as the check mark.' }
        )
        'Skipping'               = @(
            @{ Key = 'SkipIntro'; Text = 'Intros'; Kind = 'Choice'; Option = $skip; Help = 'With the button, press Enter in mpv to skip.' }
            @{ Key = 'SkipRecap'; Text = 'Recaps'; Kind = 'Choice'; Option = $skip; Help = 'The part that begins with "previously on".' }
            @{ Key = 'SkipCredits'; Text = 'Credits'; Kind = 'Choice'; Option = $skip; Help = 'Skipping them to the end counts as watched.' }
        )
        'Playing'                = @(
            @{
                Key = 'ResumeMode'; Text = 'Resume partly watched'; Kind = 'Choice'; Help = 'When you play something that you stopped earlier.'
                Option = @(@{ Value = 'Ask'; Text = 'ask every time' }, @{ Value = 'Always'; Text = 'always resume' }, @{ Value = 'Never'; Text = 'never, start from the beginning' })
            }
            @{ Key = 'AutoplayNext'; Text = 'Autoplay next episode'; Kind = 'Switch'; Help = 'Starts the next episode by itself, after a countdown.' }
            @{ Key = 'AutoplayCountdownSeconds'; Text = 'Autoplay countdown'; Kind = 'Number'; Max = 60; Unit = ' s'; Step = 0, 3, 5, 10, 15, 20, 30; Help = 'Seconds before the next episode starts (0 to 60).' }
            @{
                Key = 'StillWatchingAfter'; Text = 'Ask if still watching'; Kind = 'Number'; Max = 50; Unit = ' in a row'; Zero = 'never'; Step = 0, 2, 3, 4, 5, 8, 10
                Help = 'Autoplay stops after this many episodes (0 for never).'
            }
            @{
                Key = 'Quality'; Text = 'Quality'; Kind = 'Choice'; Help = 'Lower for slow connections. The server converts it then.'
                Option = @(
                    @{ Value = 'original'; Text = 'original file' }
                    foreach ($bitrate in '20M', '10M', '6M', '4M', '2M', '1M') { @{ Value = $bitrate; Text = Format-JfBitrate (ConvertFrom-JfQuality $bitrate) } }
                )
            }
            @{ Key = 'Fullscreen'; Text = 'Start in full screen'; Kind = 'Switch'; Help = 'Opens mpv in full screen. f in mpv changes it.' }
            @{ Key = 'RememberVolume'; Text = 'Remember the volume'; Kind = 'Switch'; Help = 'Starts mpv with the volume you used last.' }
        )
        'Languages and subtitles' = @(
            @{ Key = 'AudioLanguages'; Text = 'Audio languages'; Kind = 'Languages'; Help = $languages }
            @{ Key = 'SubtitleLanguages'; Text = 'Subtitle languages'; Kind = 'Languages'; Help = $languages }
            @{ Key = 'ShowSubtitles'; Text = 'Show subtitles'; Kind = 'Switch'; Help = 'When off, j in mpv still turns them on.' }
            @{ Key = 'SubtitleSize'; Text = 'Subtitle size'; Kind = 'Number'; Min = 50; Max = 300; Unit = '%'; Step = 75, 100, 125, 150, 200; Help = 'In percent, from 50 to 300.' }
        )
        'Advanced'               = @(
            @{ Key = 'SyncIntervalSeconds'; Text = 'Save progress every'; Kind = 'Number'; Min = 1; Max = 60; Unit = ' s'; Step = 5, 10, 15, 30, 60; Help = 'Seconds between progress reports to Jellyfin (1 to 60).' }
            @{ Key = 'DownloadDir'; Text = 'Download folder'; Kind = 'Text'; Help = 'Folder for downloads. ~ is your home folder.' }
            @{ Key = 'MpvPath'; Text = 'mpv program'; Kind = 'File'; Help = 'Full path, only needed when jf does not find mpv itself.' }
            @{ Key = 'MpvExtraArgs'; Text = 'Extra mpv options'; Kind = 'List'; Help = 'For example --speed=1.25' }
            @{ Key = 'FzfExtraArgs'; Text = 'Extra fzf options'; Kind = 'List'; Only = 'Lists'; Help = 'For example --color=light' }
        )
        'Account'                = @(
            @{ Text = 'Server'; Kind = 'Server'; Help = 'Signs in to another server.' }
            @{ Text = 'Sign out'; Kind = 'SignOut'; Help = 'Revokes the sign-in on the server and closes jf.' }
        )
    }
    foreach ($group in $groups.Keys) {
        foreach ($entry in $groups[$group]) {
            $setting = [ordered]@{ Key = ''; Text = ''; Kind = ''; Help = ''; Group = $group; Only = ''; Option = @(); Min = 0; Max = 0; Unit = ''; Zero = ''; Step = @() }
            foreach ($name in $entry.Keys) { $setting[$name] = $entry[$name] }
            if ($For -eq 'All' -or -not $setting.Only -or $setting.Only -eq $For) { [pscustomobject]$setting }
        }
    }
}

function Get-JfSettingText {
    <#
    .SYNOPSIS
        Describes a value of a setting, by default the current one, such as 'on' or '5 s'.
    #>
    param([Parameter(Mandatory)][object]$Setting, [AllowNull()][object]$Value = $(if ($Setting.Key) { $script:Jf.Config[$Setting.Key] }))
    $shown = switch ($Setting.Kind) {
        'Switch' { if ($Value) { 'on' } else { 'off' } }
        'Number' { if ($Value -eq 0 -and $Setting.Zero) { $Setting.Zero } else { "$Value$($Setting.Unit)" } }
        'Choice' {
            $option = $Setting.Option | Where-Object { $_.Value -eq $Value } | Select-Object -First 1
            if ($option) { $option.Text }
            elseif ($Setting.Key -eq 'Quality') { Format-JfBitrate (ConvertFrom-JfQuality $Value) }
            else { $Value }
        }
        'List' { if ($Value) { @($Value) -join ' ' } else { 'none' } }
        'File' { if ($Value) { $Value } else { 'automatic' } }
        'Server' { $script:Jf.ServerUrl }
        'SignOut' { $script:Jf.UserName }
        default { if ($Value) { $Value } else { 'no preference' } }
    }
    ConvertTo-JfPlainText "$shown"
}

function Format-JfSetting {
    <#
    .SYNOPSIS
        Builds the label of a setting: its name and current value in two columns.
    #>
    param([Parameter(Mandatory)][object]$Setting)
    $s = $script:Jf.Style
    $name = if ($Setting.Group -eq 'Skipping') { "Skip $($Setting.Text.ToLowerInvariant())" } else { $Setting.Text }
    "$($s.Bold)$($name.PadRight(24))$($s.Reset)$(Get-JfSettingText $Setting)"
}

function Confirm-JfConfig {
    <#
    .SYNOPSIS
        Replaces values that a setting does not allow, such as a typo in the config file, with the
        default, and says so.
    #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Config)
    $default = Get-JfDefaultConfig
    foreach ($setting in Get-JfSettingList) {
        $value = if ($setting.Key) { $Config[$setting.Key] }
        $isGood = switch ($setting.Kind) {
            'Choice' { $value -in $setting.Option.Value -or ($setting.Key -eq 'Quality' -and (Test-JfQuality $value)) }
            'Number' { $value -ge $setting.Min -and $value -le $setting.Max }
            default { $true }
        }
        if ($isGood) { continue }
        Show-JfWarning "The config file has '$(ConvertTo-JfPlainText "$value")' for $($setting.Key), which is not possible. jf uses $($default[$setting.Key])."
        $Config[$setting.Key] = $default[$setting.Key]
    }
}

function Test-JfQuality {
    <#
    .SYNOPSIS
        True when a text is a quality that -Quality would accept.
    #>
    param([AllowEmptyString()][string]$Text)
    try { $null = ConvertFrom-JfQuality $Text }
    catch [JfException] { return $false }
    $true
}

function Test-JfFzfOption {
    <#
    .SYNOPSIS
        Checks that fzf accepts extra options. A wrong one would break every menu, including the
        one needed to correct it.
    #>
    param([AllowEmptyCollection()][string[]]$Option)
    if (-not $script:Jf.FzfPath -or $Option.Count -eq 0) { return $true }
    $message = 'test' | & $script:Jf.FzfPath @Option '--filter=test' 2>&1
    if ($LASTEXITCODE -in 0, 1) { return $true }
    Show-JfWarning "fzf does not accept that: $(ConvertTo-JfPlainText "$(@($message)[0])")"
    $false
}

function ConvertTo-JfSettingValue {
    <#
    .SYNOPSIS
        Checks a typed value. Returns @{ Value; Problem }; Problem is '' when the value is fine.
    #>
    param([Parameter(Mandatory)][object]$Setting, [AllowEmptyString()][string]$Text)
    $Text = $Text.Trim()
    if ($Text -eq '-') { return @{ Value = (Get-JfDefaultConfig)[$Setting.Key]; Problem = '' } }
    switch ($Setting.Kind) {
        'Number' {
            $number = 0
            if ([int]::TryParse($Text.TrimEnd('%', ' '), [ref]$number) -and $number -ge $Setting.Min -and $number -le $Setting.Max) { return @{ Value = $number; Problem = '' } }
            return @{ Value = $null; Problem = "Type a whole number from $($Setting.Min) to $($Setting.Max)." }
        }
        'Languages' {
            $codes = @($Text.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            if (@($codes | Where-Object { $_ -notmatch '^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$' }).Count -eq 0) { return @{ Value = $codes -join ','; Problem = '' } }
            return @{ Value = $null; Problem = "Use codes of two or three letters, such as 'hun,eng'." }
        }
        'File' {
            $path = $Text.Trim('"')
            if (Test-Path -LiteralPath $path -PathType Leaf) { return @{ Value = (Resolve-Path -LiteralPath $path).ProviderPath; Problem = '' } }
            return @{ Value = $null; Problem = "There is no file at $path." }
        }
    }
    @{ Value = $Text.Trim('"'); Problem = '' }
}

function Read-JfSetting {
    <#
    .SYNOPSIS
        Asks for a new value. Returns @{ Value } or $null to keep the current one.
    #>
    param([Parameter(Mandatory)][object]$Setting)
    Show-JfLine $Setting.Help
    if ($Setting.Kind -eq 'List') {
        Show-JfLine 'Type one option per line and finish with an empty line. A single - removes all options.'
        $lines = [System.Collections.Generic.List[string]]::new()
        while ($true) {
            $line = "$(Read-Host -Prompt "Option $($lines.Count + 1)")".Trim()
            if ($line -eq '-' -and $lines.Count -eq 0) { return @{ Value = [string[]]@() } }
            if (-not $line) { break }
            $lines.Add($line)
        }
        if ($lines.Count -eq 0) { return $null }
        if ($Setting.Key -eq 'FzfExtraArgs' -and -not (Test-JfFzfOption $lines.ToArray())) { return $null }
        return @{ Value = $lines.ToArray() }
    }
    while ($true) {
        $text = "$(Read-Host -Prompt "$($Setting.Text) (empty keeps it, - restores the default)")".Trim()
        if (-not $text) { return $null }
        $new = ConvertTo-JfSettingValue -Setting $Setting -Text $text
        if (-not $new.Problem) { return @{ Value = $new.Value } }
        Show-JfWarning $new.Problem
    }
}

function Save-JfSetting {
    <#
    .SYNOPSIS
        Stores a changed setting in the config file and applies it to this run.
    #>
    param([Parameter(Mandatory)][string]$Key, [AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object]$Value)
    $script:Jf.Config[$Key] = $Value
    Save-JfConfig -Config $script:Jf.Config -Path $script:Jf.ConfigPath
    switch ($Key) {
        'AsciiOnly' { $script:Jf.Sym = Get-JfSymbolSet -Ascii $Value }
        'ResumeMode' { $script:Jf.Run.ResumeMode = $Value }
        'MpvPath' { $script:Jf.MpvPath = $null }
        'Quality' { $script:Jf.Run.Bitrate = ConvertFrom-JfQuality $Value }
    }
}

function Get-JfDesktopProblem {
    <#
    .SYNOPSIS
        Says why the desktop interface cannot be used here, or returns ''.
    #>
    if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'jf-desktop.ps1') -PathType Leaf)) {
        return 'The desktop interface needs the file jf-desktop.ps1 in the same folder as jf.ps1.'
    }
    if (-not (Get-JfTerminalInfo).Sixel) {
        return 'The desktop interface needs a terminal that can show images, such as the Terminal app 1.22 or newer.'
    }
    ''
}

function Get-JfInterfaceOption {
    <#
    .SYNOPSIS
        Returns the options of this run that the other interface needs as well.
    #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Bound)
    $option = @{}
    foreach ($name in 'Quality', 'Resume', 'NoSync', 'Insecure') { if ($Bound.ContainsKey($name)) { $option[$name] = $Bound[$name] } }
    $option
}

function Switch-JfServer {
    <#
    .SYNOPSIS
        Asks for another server and signs in there. If that fails or is cancelled, everything
        stays as it was. On success, the token for the previous server is revoked.
    #>
    if ($script:Jf.ServerFromEnv -or $script:Jf.TokenFromEnv) {
        throw [JfException]::new('JF_SERVER or JF_TOKEN is set, and overrides the saved server. Remove it first.')
    }
    $config = $script:Jf.Config
    $old = @{ Url = $script:Jf.ServerUrl; Token = $script:Jf.Token; UserId = $script:Jf.UserId; UserName = $script:Jf.UserName; Config = @{} }
    foreach ($key in 'ServerUrl', 'AccessToken', 'TokenProtection', 'UserId', 'UserName') { $old.Config[$key] = $config[$key] }
    $done = $false
    try {
        # Forget the token first, so it can never be sent to the new server.
        $script:Jf.Token = ''
        foreach ($key in 'AccessToken', 'TokenProtection', 'UserId', 'UserName') { $config[$key] = '' }
        $null = Request-JfServerUrl
        Invoke-JfLogin
        $null = Confirm-JfSession
        $done = $true
    }
    finally {
        if (-not $done) {
            foreach ($key in $old.Config.Keys) { $config[$key] = $old.Config[$key] }
            $script:Jf.ServerUrl = $old.Url
            $script:Jf.Token = $old.Token
            $script:Jf.UserId = $old.UserId
            $script:Jf.UserName = $old.UserName
            Save-JfConfig -Config $config -Path $script:Jf.ConfigPath
        }
    }
    if (-not $old.Token) { return }
    $new = @{ Url = $script:Jf.ServerUrl; Token = $script:Jf.Token }
    try {
        $script:Jf.ServerUrl = $old.Url
        $script:Jf.Token = $old.Token
        $null = Invoke-JfApi -Method POST -Path '/Sessions/Logout' -NoReauth -TimeoutSec 5
    }
    catch [JfException] {
        # A 401 means the token is already gone, for example at the same server's other address.
        if ($_.Exception.StatusCode -ne 401) { Show-JfWarning "jf could not sign out of $($old.Url). You can remove jf-cli there under Dashboard > Devices." }
    }
    finally {
        $script:Jf.ServerUrl = $new.Url
        $script:Jf.Token = $new.Token
    }
}

function Show-JfSettingScreen {
    <#
    .SYNOPSIS
        The Settings menu: shows the preferences and changes the chosen one.
    #>
    param([Parameter(Mandatory)][hashtable]$Screen)
    $pick = Select-JfItem -Items @(Get-JfSettingList -For Lists) -Label { param($setting) Format-JfSetting $setting } -Prompt 'Settings' `
        -Header (Get-JfKeyHint 'enter change') -StartIndex (Get-JfProp $Screen 'Index' -Default 0) -NoSort
    if (-not $pick) { return $null }
    $Screen.Index = $pick.Index
    $setting = $pick.Items[0]
    switch ($setting.Kind) {
        'Switch' { Save-JfSetting -Key $setting.Key -Value (-not $script:Jf.Config[$setting.Key]) }
        'Choice' {
            $options = @($setting.Option | ForEach-Object { [pscustomobject]$_ })
            $current = [math]::Max(0, @($options.Value).IndexOf($script:Jf.Config[$setting.Key]))
            $choice = Select-JfItem -Items $options -Label { param($option) $option.Text } -Prompt $setting.Text -Header $setting.Help -StartIndex $current -NoSort -Small
            if (-not $choice) { return @{ Stay = $true } }
            $value = $choice.Items[0].Value
            if ($setting.Key -eq 'Interface' -and $value -eq 'Desktop') {
                $problem = Get-JfDesktopProblem
                if ($problem) {
                    Show-JfWarning $problem
                    return @{ Stay = $true }
                }
                Save-JfSetting -Key $setting.Key -Value $value
                $script:Jf.Run.Query = ''
                $script:Jf.NextInterface = 'Desktop'
                throw [JfQuitException]::new()
            }
            Save-JfSetting -Key $setting.Key -Value $value
        }
        'Server' {
            Switch-JfServer
            return @{ Reset = @(@{ Name = 'Main' }) }
        }
        'SignOut' {
            if (Confirm-JfChoice -Question 'Sign out?' -Yes 'Yes, sign out and close jf' -No 'No, go back' -DefaultNo) {
                Invoke-JfLogout
                Show-JfLine 'To sign in again, run: jf -Login'
                throw [JfQuitException]::new()
            }
        }
        default {
            $new = Read-JfSetting -Setting $setting
            if ($new) { Save-JfSetting -Key $setting.Key -Value $new.Value }
        }
    }
    @{ Stay = $true }
}

#endregion

#region Screens and navigation -------------------------------------------------------------

# Navigation is a stack of screens ($script:Jf.Nav). A screen is a hashtable with a Name, its
# data and the cursor Index, so going back redraws the previous list exactly where it was left.
# A screen function returns the next screen to open, @{ Stay = $true } to be shown again,
# @{ Reset = <screens> } to replace the whole stack (first screen first), or $null to go back
# one level. Going back from the first screen quits.

function Show-JfStatus {
    <#
    .SYNOPSIS
        Shows a transient "Loading..." line; call it with no text to clear it.
    #>
    param([AllowEmptyString()][string]$Text = '')
    if ($script:Jf.Trace) { return }   # the trace already shows what is going on
    Write-Host "`r$([char]27)[K$Text" -NoNewline
}

function Get-JfKeyHint {
    <#
    .SYNOPSIS
        Builds a menu's key help; Esc quits on the first screen and goes back elsewhere. Long
        help is split over two lines, because the preview leaves little room beside the list.
    #>
    param([string[]]$Key)
    $escape = if ($script:Jf.Nav.Count -le 1) { 'esc quit' } else { 'esc back' }
    $keys = @(@($Key) + $escape | Where-Object { $_ })
    $dot = " $($script:Jf.Sym.Dot) "
    if ($keys.Count -le 4) { return $keys -join $dot }
    "$($keys[0..2] -join $dot)`n$($keys[3..($keys.Count - 1)] -join $dot)"
}

function Get-JfStartIndex {
    <#
    .SYNOPSIS
        Returns the index of the first item not fully watched (Specials are skipped when
        choosing a season), or 0 when everything is watched.
    #>
    param([AllowEmptyCollection()][object[]]$Items)
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $isSpecials = (Get-JfProp $Items[$i] 'Type') -eq 'Season' -and (Get-JfProp $Items[$i] 'IndexNumber' -Default -1) -eq 0
        if (-not $isSpecials -and (Get-JfWatchState $Items[$i]).State -ne 'Watched') { return $i }
    }
    0
}

function Get-JfItemScreen {
    <#
    .SYNOPSIS
        Returns the screen that opens an item: a series' seasons (or straight to the episodes when
        there is only one season), a season's episodes, or playback for a movie or episode.
    #>
    param([Parameter(Mandatory)][object]$Item, [switch]$FromStart)
    $type = Get-JfProp $Item 'Type'
    if ($type -eq 'Season') {
        $series = [pscustomobject]@{ Id = (Get-JfProp $Item 'SeriesId'); Name = (Get-JfProp $Item 'SeriesName'); Type = 'Series' }
        return @{ Name = 'Episodes'; Series = $series; Season = $Item }
    }
    if ($type -ne 'Series') { return Get-JfPlayScreen -Item $Item -FromStart:$FromStart }
    Show-JfStatus "Loading $(Get-JfItemTitle $Item)$($script:Jf.Sym.Ellipsis)"
    try {
        $run = $script:Jf.Run
        if ($null -ne (Get-JfProp $run 'Season') -or (Get-JfProp $run 'EpisodeRange')) { return Get-JfShortcutScreen -Series $Item }
        $seasons = @(Get-JfSeason -SeriesId $Item.Id)
    }
    finally { Show-JfStatus }
    if ($seasons.Count -gt 1) {
        return @{ Name = 'Seasons'; Series = $Item; Items = $seasons; Index = (Get-JfStartIndex $seasons) }
    }
    $season = if ($seasons.Count -eq 1) { $seasons[0] } else { $null }
    @{ Name = 'Episodes'; Series = $Item; Season = $season }
}

function Get-JfPlayScreen {
    <#
    .SYNOPSIS
        Returns the screen that plays one or more items in order, or downloads them with -Download.
    #>
    param([Parameter(Mandatory)][object[]]$Item, [switch]$FromStart)
    if (Get-JfProp $script:Jf.Run 'Download' -Default $false) { return @{ Name = 'Download'; Queue = $Item } }
    @{ Name = 'Play'; Queue = $Item; Position = 0; FromStart = [bool]$FromStart }
}

function Get-JfPlayHint {
    <#
    .SYNOPSIS
        Returns the help text for Enter in a list of episodes or movies.
    #>
    if (Get-JfProp $script:Jf.Run 'Download' -Default $false) { 'enter download' } else { 'enter play' }
}

function Show-JfDownloadScreen {
    <#
    .SYNOPSIS
        Downloads the chosen items, then goes back to the list they were chosen from.
    #>
    param([Parameter(Mandatory)][hashtable]$Screen)
    $failed = Invoke-JfDownload -Items $Screen.Queue
    if ($failed -gt 0 -and $script:Jf.Nav.Count -le 1) {
        # Started directly from the command line: make a script calling jf notice it.
        throw [JfException]::new("$(Format-JfCount -Count $failed -Singular 'download' -Plural 'downloads') failed.")
    }
    $null
}

function Get-JfRangeScreen {
    <#
    .SYNOPSIS
        Returns the screen that plays the episodes of -Episode, or explains why there are none.
    #>
    param([AllowEmptyCollection()][object[]]$Items, [Parameter(Mandatory)][object]$Range, [string]$Where)
    $queue = @(Select-JfEpisodeRange -Items $Items -Range $Range)
    if ($queue.Count -eq 0) {
        $numbers = $Items | ForEach-Object { Get-JfProp $_ 'IndexNumber' } | Where-Object { $null -ne $_ } | Measure-Object -Minimum -Maximum
        $has = if ($numbers.Count -gt 0) { " It has episodes $($numbers.Minimum) to $($numbers.Maximum)." } else { '' }
        $asked = "episodes $($Range.Start) to $($Range.End)"
        if ($Range.End -eq $Range.Start) { $asked = "episode $($Range.Start)" }
        elseif ($Range.End -eq [int]::MaxValue) { $asked = "episode $($Range.Start) or later" }
        throw [JfException]::new("$Where has no $asked.$has")
    }
    if ($queue.Count -gt 1) {
        Show-JfStatus
        Show-JfLine "Queue: $($queue.Count) episodes, $(Get-JfEpisodeCode $queue[0]) to $(Get-JfEpisodeCode $queue[-1])."
    }
    Get-JfPlayScreen -Item $queue
}

function Get-JfShortcutScreen {
    <#
    .SYNOPSIS
        Applies -Season and -Episode to the first series that is opened, and only to that one.
    #>
    param([Parameter(Mandatory)][object]$Series)
    $number = $script:Jf.Run.Season
    $range = $script:Jf.Run.EpisodeRange
    $script:Jf.Run.Season = $null
    $script:Jf.Run.EpisodeRange = $null
    $title = Get-JfItemTitle $Series
    if ($null -eq $number) {
        $all = @(Get-JfEpisode -SeriesId $Series.Id | Where-Object { (Get-JfProp $_ 'ParentIndexNumber' -Default -1) -ne 0 })
        $found = @(Select-JfEpisodeRange -Items $all -Range $range)
        $repeated = @($found | Group-Object { Get-JfProp $_ 'IndexNumber' } | Where-Object Count -GT 1)
        if ($repeated.Count -eq 0) { return Get-JfRangeScreen -Items $all -Range $range -Where $title }
        # Several seasons have this episode number, so ask which of them is meant.
        $ids = @($found | ForEach-Object { Get-JfProp $_ 'SeasonId' })
        $seasons = @(Get-JfSeason -SeriesId $Series.Id | Where-Object { $_.Id -in $ids })
        return @{ Name = 'Seasons'; Series = $Series; Items = $seasons; Index = (Get-JfStartIndex $seasons); Range = $range }
    }
    $seasons = @(Get-JfSeason -SeriesId $Series.Id -All)
    $season = @($seasons | Where-Object { (Get-JfSeasonNumber $_) -eq $number }) | Select-Object -First 1
    if (-not $season) {
        $known = @($seasons | ForEach-Object { Get-JfSeasonNumber $_ } | Where-Object { $null -ne $_ }) -join ', '
        throw [JfException]::new("$title has no season $number.$(if ($known) { " It has: $known." })")
    }
    if (-not $range) { return @{ Name = 'Episodes'; Series = $Series; Season = $season } }
    Get-JfRangeScreen -Items @(Get-JfEpisode -SeriesId $Series.Id -SeasonId $season.Id) -Range $range -Where "$title, $(Get-JfItemTitle $season),"
}

function Get-JfSeasonNumber {
    <#
    .SYNOPSIS
        Returns a season's number, taken from its name ('13 - Thriller Bark') if it has none.
    #>
    param([Parameter(Mandatory)][object]$Season)
    $number = Get-JfProp $Season 'IndexNumber'
    if ($null -ne $number) { return [int]$number }
    if ("$(Get-JfProp $Season 'Name')" -match '^\s*(\d{1,6})\b') { return [int]$Matches[1] }
    $null
}

function Get-JfSearchScreen {
    <#
    .SYNOPSIS
        Searches and returns the screen for the results. A single hit opens directly. Returns
        $null when nothing matches.
    #>
    param([Parameter(Mandatory)][string]$Term)
    Show-JfStatus "Searching for '$Term'$($script:Jf.Sym.Ellipsis)"
    $found = @(Get-JfSearchResult -Term $Term)
    Show-JfStatus
    if ($null -ne (Get-JfProp $script:Jf.Run 'Season') -or (Get-JfProp $script:Jf.Run 'EpisodeRange')) {
        $found = @($found | Where-Object { (Get-JfProp $_ 'Type') -eq 'Series' })   # movies have no episodes
    }
    if ($found.Count -eq 0) { return $null }
    if ($found.Count -eq 1) { return Get-JfItemScreen $found[0] }
    @{ Name = 'Items'; Title = "Results for '$Term'"; Items = $found; Index = 0 }
}

function Show-JfMainScreen {
    <#
    .SYNOPSIS
        The main menu.
    #>
    param([Parameter(Mandatory)][hashtable]$Screen)
    $menu = @(
        [pscustomobject]@{ Text = 'Continue watching'; Open = @{ Name = 'Feed'; Kind = 'Continue' } }
        [pscustomobject]@{ Text = 'Next up'; Open = @{ Name = 'Feed'; Kind = 'NextUp' } }
        [pscustomobject]@{ Text = 'Search'; Open = @{ Name = 'Search' } }
        [pscustomobject]@{ Text = 'Browse library'; Open = @{ Name = 'Libraries' } }
        [pscustomobject]@{ Text = 'Recently added'; Open = @{ Name = 'Feed'; Kind = 'Latest' } }
        [pscustomobject]@{ Text = 'Settings'; Open = @{ Name = 'Settings' } }
        [pscustomobject]@{ Text = 'Quit'; Open = $null }
    )
    $header = "$($script:Jf.UserName) @ $(([uri]$script:Jf.ServerUrl).Host)`n$(Get-JfKeyHint 'enter open')"
    if (-not $Screen.ContainsKey('Index')) { $Screen.Index = 0 }
    $pick = Select-JfItem -Items $menu -Label { param($entry) $entry.Text } -Prompt 'jf' -Header $header -StartIndex $Screen.Index -NoSort
    if (-not $pick) { return $null }
    $Screen.Index = $pick.Index
    $pick.Items[0].Open
}

function Show-JfFeedScreen {
    <#
    .SYNOPSIS
        Shows Continue Watching, Next Up or Recently Added. The list is loaded again every time,
        because watching something changes it.
    #>
    param([Parameter(Mandatory)][hashtable]$Screen)
    $title = @{ Continue = 'Continue watching'; NextUp = 'Next up'; Latest = 'Recently added' }[$Screen.Kind]
    Show-JfStatus "Loading $title$($script:Jf.Sym.Ellipsis)"
    $Screen.Items = @(Get-JfFeed -Kind $Screen.Kind | Where-Object { $_ })
    Show-JfStatus
    if ($Screen.Items.Count -eq 0) {
        Show-JfWarning @{
            Continue = 'Nothing to continue: no episode or movie is partly watched.'
            NextUp   = 'Nothing is up next. Shows appear here once you have watched an episode.'
            Latest   = 'Nothing was added recently.'
        }[$Screen.Kind]
        return $null
    }
    # Stay on the item that was picked last, wherever it is now.
    $index = [math]::Min([int](Get-JfProp $Screen 'Index' -Default 0), $Screen.Items.Count - 1)
    for ($i = 0; $i -lt $Screen.Items.Count; $i++) { if ($Screen.Items[$i].Id -eq (Get-JfProp $Screen 'LastId')) { $index = $i } }
    $verb = if ($Screen.Kind -eq 'Latest') { 'enter open' } else { Get-JfPlayHint }
    $pick = Select-JfItem -Items $Screen.Items -Label { param($item) Format-JfItemLabel $item -WithSeries } -Prompt $title `
        -Header (Get-JfKeyHint $verb, '? preview') -Preview { param($item) Get-JfPreviewText $item } -Image Poster -StartIndex $index -NoSort
    if (-not $pick) { return $null }
    $Screen.Index = $pick.Index
    $Screen.LastId = $pick.Items[0].Id
    Get-JfItemScreen $pick.Items[0]
}

function Show-JfSearchScreen {
    <#
    .SYNOPSIS
        Asks for a search term and opens the results. An empty answer goes back.
    #>
    $term = "$(Read-Host -Prompt 'Search (empty to go back)')".Trim()
    if (-not $term) { return $null }
    $next = Get-JfSearchScreen -Term $term
    if ($next) { return $next }
    Show-JfWarning "Nothing found for '$term'."
    @{ Stay = $true }
}

function Show-JfLibraryScreen {
    <#
    .SYNOPSIS
        Lists the libraries and opens the chosen one.
    #>
    param([Parameter(Mandatory)][hashtable]$Screen)
    if (-not $Screen.ContainsKey('Items')) {
        $Screen.Items = @(Get-JfLibrary)
        $Screen.Index = 0
    }
    if ($Screen.Items.Count -eq 0) {
        Show-JfWarning 'Your account has no movie or series library.'
        return $null
    }
    $pick = Select-JfItem -Items $Screen.Items -Label { param($library) ConvertTo-JfPlainText $library.Name } `
        -Prompt 'Library' -Header (Get-JfKeyHint 'enter open') -StartIndex $Screen.Index -NoSort
    if (-not $pick) { return $null }
    $Screen.Index = $pick.Index
    $library = $pick.Items[0]
    $name = ConvertTo-JfPlainText $library.Name
    Show-JfStatus "Loading $name$($script:Jf.Sym.Ellipsis)"
    $items = @(Get-JfLibraryItem -Library $library)
    Show-JfStatus
    if ($items.Count -gt 0) { return @{ Name = 'Items'; Title = $name; Items = $items; Index = 0 } }
    Show-JfWarning "$name has no movies or series."
    @{ Stay = $true }
}

function Show-JfItemScreen {
    <#
    .SYNOPSIS
        Lists series and movies (search results or a library).
    #>
    param([Parameter(Mandatory)][hashtable]$Screen)
    $pick = Select-JfItem -Items $Screen.Items -Label { param($item) Format-JfItemLabel $item } -Prompt $Screen.Title `
        -Header (Get-JfKeyHint 'enter open', 'ctrl-w watched', 'ctrl-d download', '? preview') -Expect 'ctrl-w', 'ctrl-d' `
        -Preview { param($item) Get-JfPreviewText $item } -Image Poster -StartIndex $Screen.Index
    if (-not $pick) { return $null }
    $Screen.Index = $pick.Index
    $item = $pick.Items[0]
    if (-not $pick.Key) { return Get-JfItemScreen $item }
    if ($pick.Key -eq 'ctrl-d') {
        if ((Get-JfProp $item 'Type') -ne 'Series') { return @{ Name = 'Download'; Queue = @($item) } }
        Show-JfWarning 'To download a series, open it and mark episodes with tab, then press ctrl-d.'
        return @{ Stay = $true }
    }
    if ((Get-JfProp $item 'Type') -ne 'Series') { Switch-JfWatched -Item $item }
    elseif (Get-JfProp $item 'UserData.Played' -Default $false) { Show-JfWarning "$(Get-JfItemTitle $item) is already fully watched." }
    else {
        $count = [int](Get-JfProp $item 'UserData.UnplayedItemCount' -Default 0)
        $what = if ($count -gt 0) { Format-JfCount -Count $count -Singular 'unwatched episode' -Plural 'unwatched episodes' } else { 'everything' }
        if (Confirm-JfChoice -Question (Get-JfItemTitle $item) -Yes "Yes, mark $what as watched" -No 'No, go back' -DefaultNo) {
            Switch-JfWatched -Item $item
        }
    }
    @{ Stay = $true }
}

function Show-JfSeasonScreen {
    <#
    .SYNOPSIS
        Lists a series' seasons.
    #>
    param([Parameter(Mandatory)][hashtable]$Screen)
    $pick = Select-JfItem -Items $Screen.Items -Label { param($season) Format-JfItemLabel $season } `
        -Prompt (Get-JfItemTitle $Screen.Series) -Header (Get-JfKeyHint 'enter open', '? preview') `
        -Preview { param($season) Get-JfPreviewText $season } -Image Poster -StartIndex $Screen.Index -NoSort
    if (-not $pick) { return $null }
    $Screen.Index = $pick.Index
    $season = $pick.Items[0]
    if (-not $Screen.ContainsKey('Range')) { return @{ Name = 'Episodes'; Series = $Screen.Series; Season = $season } }
    # -Episode was given without -Season: use it for the season picked now, once.
    $range = $Screen.Range
    $Screen.Remove('Range')
    Get-JfRangeScreen -Items @(Get-JfEpisode -SeriesId $Screen.Series.Id -SeasonId $season.Id) -Range $range -Where (Get-JfItemTitle $season)
}

function Show-JfEpisodeScreen {
    <#
    .SYNOPSIS
        Lists a season's episodes, starting at the first one that is not fully watched.
    #>
    param([Parameter(Mandatory)][hashtable]$Screen)
    $title = Get-JfItemTitle $Screen.Series
    if ($Screen.Season) { $title += " $($script:Jf.Sym.Dot) $(Get-JfItemTitle $Screen.Season)" }
    if (-not $Screen.ContainsKey('Items')) {
        Show-JfStatus "Loading $title$($script:Jf.Sym.Ellipsis)"
        $Screen.Items = @(Get-JfEpisode -SeriesId $Screen.Series.Id -SeasonId (Get-JfProp $Screen.Season 'Id' -Default ''))
        $Screen.Index = Get-JfStartIndex $Screen.Items
        Show-JfStatus
    }
    if ($Screen.Items.Count -eq 0) {
        Show-JfWarning "$title has no episodes."
        return $null
    }
    $episodeWidth = Get-JfEpisodeWidth $Screen.Items
    $pick = Select-JfItem -Items $Screen.Items -Label { param($episode) Format-JfItemLabel $episode -EpisodeWidth $episodeWidth } `
        -Prompt $title -Header (Get-JfKeyHint (Get-JfPlayHint), 'tab select', 'ctrl-r from start', 'ctrl-w watched', 'ctrl-d download', '? preview') `
        -Multi -Expect 'ctrl-r', 'ctrl-w', 'ctrl-d' -Preview { param($episode) Get-JfPreviewText $episode } -Image Still -StartIndex $Screen.Index -NoSort
    if (-not $pick) { return $null }
    $Screen.Index = $pick.Index
    if ($pick.Key -eq 'ctrl-w') {
        Switch-JfWatched -Item $pick.Items
        return @{ Stay = $true }
    }
    if ($pick.Key -eq 'ctrl-d') { return @{ Name = 'Download'; Queue = $pick.Items } }
    Get-JfPlayScreen -Item $pick.Items -FromStart:($pick.Key -eq 'ctrl-r')
}

function Show-JfPlayScreen {
    <#
    .SYNOPSIS
        Plays the current item of a queue (often just one item) and decides what comes next: the
        rest of the queue, the next episode, or the menu.
    #>
    param([Parameter(Mandatory)][hashtable]$Screen)
    $queued = $Screen.Queue[$Screen.Position]
    $item = Get-JfItem -Id $queued.Id
    if (Get-JfProp $queued 'Rewatching' -Default $false) { $item | Add-Member -NotePropertyName Rewatching -NotePropertyValue $true -Force }
    $start = Read-JfStartPosition -Item $item -FromStart:$Screen.FromStart
    if ($null -eq $start) { return $null }
    $playback = Get-JfPlaybackInfo -Item $item
    if (-not $playback) { return $null }
    $result = Invoke-JfPlayer -Item $item -Playback $playback -StartTicks $start
    if ($result.Played) {
        Set-JfListCursor -Item $item
        if (-not (Get-JfProp $script:Jf.Run 'NoSync' -Default $false)) { Update-JfScreenItem -Item $item }
    }
    if ($Screen.Position + 1 -lt $Screen.Queue.Count) {
        $next = Get-JfShortTitle $Screen.Queue[$Screen.Position + 1]
        if ($result.Finished -or (Confirm-JfChoice -Question 'Continue queue?' -Yes "Continue with $next" -No 'Stop the queue')) {
            $Screen.Position++
            return @{ Stay = $true }
        }
    }
    if (-not $result.Played) { return $null }
    Show-JfAfterPlayMenu -Screen $Screen -Item $item -Finished $result.Finished
}

function Set-JfListCursor {
    <#
    .SYNOPSIS
        Moves the cursor of open episode and season lists to the item that was just played.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Only changes the in-memory cursor of the menus.')]
    param([Parameter(Mandatory)][object]$Item)
    foreach ($screen in $script:Jf.Nav) {
        if ($screen.Name -notin 'Episodes', 'Seasons' -or -not $screen.ContainsKey('Items')) { continue }
        $id = if ($screen.Name -eq 'Episodes') { $Item.Id } else { Get-JfProp $Item 'SeasonId' }
        for ($i = 0; $i -lt $screen.Items.Count; $i++) { if ($screen.Items[$i].Id -eq $id) { $screen.Index = $i } }
    }
}

function Get-JfAround {
    <#
    .SYNOPSIS
        Looks up the previous and next episode; returns neither when that is not possible.
    #>
    param([Parameter(Mandatory)][object]$Item)
    $seriesId = Get-JfProp $Item 'SeriesId'
    if ((Get-JfProp $Item 'Type') -eq 'Episode' -and $seriesId) {
        try { return Get-JfNeighbour -Items @(Get-JfEpisode -SeriesId $seriesId) -Id $Item.Id -ShowSpecials $script:Jf.Config.ShowSpecials }
        catch [JfException] { Show-JfWarning "The next episode could not be looked up. $($_.Exception.Message)" }
    }
    [pscustomobject]@{ Previous = $null; Next = $null }
}

function Show-JfCountdown {
    <#
    .SYNOPSIS
        Counts down to the next episode. Returns $false if a key was pressed (Ctrl+C included).
    #>
    param([int]$Seconds)
    $hasKeyboard = -not [Console]::IsInputRedirected
    if ($hasKeyboard) { [Console]::TreatControlCAsInput = $true }
    try {
        for ($left = $Seconds; $left -gt 0; $left--) {
            Write-Host "`r$([char]27)[KNext episode in $left$($script:Jf.Sym.Ellipsis) (any key to open the menu)" -NoNewline
            if (Wait-JfKey -Milliseconds 1000) { return $false }
        }
        $true
    }
    finally {
        Write-Host "`r$([char]27)[K" -NoNewline
        if ($hasKeyboard) { [Console]::TreatControlCAsInput = $false }
    }
}

function Test-JfStillWatching {
    <#
    .SYNOPSIS
        True when autoplay should stop and ask, after this many episodes in a row.
    #>
    param([int]$InRow)
    $limit = $script:Jf.Config.StillWatchingAfter
    $limit -gt 0 -and $InRow -ge $limit
}

function Show-JfAfterPlayMenu {
    <#
    .SYNOPSIS
        The menu after playing: next, replay, previous, pick episode, search, main menu, quit.
        With AutoplayNext, a finished episode is followed by the next one after a countdown.
    #>
    param([Parameter(Mandatory)][hashtable]$Screen, [Parameter(Mandatory)][object]$Item, [bool]$Finished)
    $around = Get-JfAround -Item $Item
    # A queue ends where the user said it should, so it does not run on by itself.
    if ($Finished -and $around.Next -and $script:Jf.Config.AutoplayNext -and $Screen.Queue.Count -eq 1) {
        $inRow = 1 + (Get-JfProp $Screen 'InRow' -Default 0)
        if (Test-JfStillWatching -InRow $inRow) { Show-JfLine "Are you still watching? $inRow episodes have played in a row." }
        else {
            Show-JfLine "Next: $(Get-JfShortTitle $around.Next)"
            if (Show-JfCountdown -Seconds $script:Jf.Config.AutoplayCountdownSeconds) {
                Set-JfPlayQueue -Screen $Screen -Item $around.Next -InRow $inRow
                return @{ Stay = $true }
            }
        }
    }
    $inSeries = (Get-JfProp $Item 'Type') -eq 'Episode' -and (Get-JfProp $Item 'SeriesId')
    $menu = @(
        if ($around.Next) { [pscustomobject]@{ Do = 'Next'; Text = "Next: $(Get-JfShortTitle $around.Next)" } }
        [pscustomobject]@{ Do = 'Replay'; Text = 'Replay' }
        if ($around.Previous) { [pscustomobject]@{ Do = 'Previous'; Text = "Previous: $(Get-JfShortTitle $around.Previous)" } }
        if ($inSeries) { [pscustomobject]@{ Do = 'Pick'; Text = 'Pick episode' } }
        [pscustomobject]@{ Do = 'Search'; Text = 'Search something else' }
        [pscustomobject]@{ Do = 'Main'; Text = 'Main menu' }
        [pscustomobject]@{ Do = 'Quit'; Text = 'Quit' }
    )
    $pick = Select-JfItem -Items $menu -Label { param($entry) $entry.Text } -Prompt (Get-JfMediaTitle $Item) `
        -Header (Get-JfKeyHint 'enter choose') -NoSort -Small
    if (-not $pick) { return $null }
    switch ($pick.Items[0].Do) {
        'Next' { Set-JfPlayQueue -Screen $Screen -Item $around.Next }
        'Previous' { Set-JfPlayQueue -Screen $Screen -Item $around.Previous }
        'Replay' { Set-JfPlayQueue -Screen $Screen -Item $Item -FromStart }
        'Pick' { return @{ Reset = @(Get-JfEpisodePath -Item $Item) } }
        'Search' { return @{ Reset = @(@{ Name = 'Main'; Index = 2 }, @{ Name = 'Search' }) } }
        'Main' { return @{ Reset = @(@{ Name = 'Main' }) } }
        'Quit' { throw [JfQuitException]::new() }
    }
    @{ Stay = $true }
}

function Set-JfPlayQueue {
    <#
    .SYNOPSIS
        Makes an open play screen continue with another item.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Only changes the in-memory screen passed in.')]
    param([Parameter(Mandatory)][hashtable]$Screen, [Parameter(Mandatory)][object]$Item, [switch]$FromStart, [int]$InRow = 0)
    $Screen.Queue = @($Item)
    $Screen.InRow = $InRow   # episodes that autoplay started one after another
    $Screen.Position = 0
    $Screen.FromStart = [bool]$FromStart
}

function Get-JfEpisodePath {
    <#
    .SYNOPSIS
        Returns the screens for "Pick episode": the lists that were already open, then the season
        list (if there are several seasons) and the episode list, both at the item just played.
    #>
    param([Parameter(Mandatory)][object]$Item)
    $path = @($script:Jf.Nav.ToArray())
    [array]::Reverse($path)
    # Drop the play screen, and any lists of this series, which are built again below.
    $path = @($path | Where-Object { $_.Name -ne 'Play' -and -not ($_.Name -in 'Episodes', 'Seasons' -and $_.Series.Id -eq $Item.SeriesId) })
    $series = Get-JfItem -Id $Item.SeriesId
    $seasons = @(Get-JfSeason -SeriesId $Item.SeriesId)
    $season = @($seasons | Where-Object { $_.Id -eq (Get-JfProp $Item 'SeasonId') }) | Select-Object -First 1
    if ($seasons.Count -gt 1) { $path += @{ Name = 'Seasons'; Series = $series; Items = $seasons; Index = [math]::Max(0, $seasons.IndexOf($season)) } }
    $episodes = @(Get-JfEpisode -SeriesId $Item.SeriesId -SeasonId (Get-JfProp $season 'Id' -Default ''))
    $index = 0
    for ($i = 0; $i -lt $episodes.Count; $i++) { if ($episodes[$i].Id -eq $Item.Id) { $index = $i } }
    $path += @{ Name = 'Episodes'; Series = $series; Season = $season; Items = $episodes; Index = $index }
    $path
}

function Invoke-JfScreen {
    <#
    .SYNOPSIS
        Runs one screen and returns what to do next (see the note above this section).
    #>
    param([Parameter(Mandatory)][hashtable]$Screen)
    switch ($Screen.Name) {
        'Main' { Show-JfMainScreen $Screen }
        'Feed' { Show-JfFeedScreen $Screen }
        'Search' { Show-JfSearchScreen }
        'Libraries' { Show-JfLibraryScreen $Screen }
        'Items' { Show-JfItemScreen $Screen }
        'Seasons' { Show-JfSeasonScreen $Screen }
        'Episodes' { Show-JfEpisodeScreen $Screen }
        'Play' { Show-JfPlayScreen $Screen }
        'Download' { Show-JfDownloadScreen $Screen }
        'Settings' { Show-JfSettingScreen $Screen }
        default { throw "Unknown screen: $($Screen.Name)" }
    }
}

function Get-JfFirstScreen {
    <#
    .SYNOPSIS
        Picks the screen to start on from the command line: search results, libraries or the menu.
    #>
    $run = $script:Jf.Run
    if ($run.Download -and $run.Bitrate -gt 0) { Show-JfWarning 'Downloads are always the original file, so -Quality is ignored.' }
    foreach ($mode in 'Continue', 'NextUp', 'Latest') {
        if ($run[$mode]) { return @{ Name = 'Feed'; Kind = $mode } }
    }
    if ($run.Browse) { return @{ Name = 'Libraries' } }
    if (-not $run.Query) { return @{ Name = 'Main' } }
    $screen = Get-JfSearchScreen -Term $run.Query
    if (-not $screen) { throw [JfException]::new("Nothing found for '$($run.Query)'.") }
    $screen
}

function Invoke-JfNavigation {
    <#
    .SYNOPSIS
        Runs the menus from a first screen until the user goes back past it or quits.
    .DESCRIPTION
        A friendly error inside a menu (say, a network problem) is shown and goes back one level
        instead of ending jf, unless it happened on the first screen.
    #>
    param([Parameter(Mandatory)][hashtable]$Start)
    $nav = $script:Jf.Nav
    $nav.Clear()
    $nav.Push($Start)
    try {
        while ($nav.Count -gt 0) {
            try {
                $next = Invoke-JfScreen $nav.Peek()
            }
            catch [JfException] {
                Show-JfStatus
                if ($nav.Count -le 1) { throw }
                Show-JfWarning $_.Exception.Message
                $next = $null
            }
            if ($null -eq $next) { $null = $nav.Pop() }
            elseif ($next.ContainsKey('Reset')) {
                $nav.Clear()
                foreach ($screen in $next.Reset) { $nav.Push($screen) }
            }
            elseif (-not $next.ContainsKey('Stay')) { $nav.Push($next) }
        }
    }
    catch [JfQuitException] {
        $nav.Clear()
    }
}

#endregion

#region Main -------------------------------------------------------------------------------

function Initialize-JfSession {
    <#
    .SYNOPSIS
        Loads the config, applies -Server / JF_SERVER / JF_TOKEN, and prepares $script:Jf.
    #>
    param(
        [AllowEmptyString()][string]$Server,
        [switch]$Trace,
        [switch]$Insecure,
        [string]$ConfigPath = (Get-JfConfigPath)
    )
    Initialize-JfState
    $script:Jf.Trace = [bool]$Trace
    $script:Jf.Insecure = [bool]$Insecure
    $script:Jf.Style = Get-JfStyle -Enabled (Test-JfColorEnabled)
    $script:Jf.ConfigPath = $ConfigPath

    $config = Read-JfConfig -Path $ConfigPath
    $script:Jf.Config = $config
    Confirm-JfConfig -Config $config
    $script:Jf.Sym = Get-JfSymbolSet -Ascii ([bool]$config.AsciiOnly)
    $dirty = $false
    if (-not $config.DeviceId) {
        # Generated once and kept: Jellyfin keys devices and sessions by DeviceId.
        $config.DeviceId = [guid]::NewGuid().ToString('N')
        $dirty = $true
    }
    $script:Jf.DeviceId = $config.DeviceId

    if ($Server) {
        $normalized = ConvertTo-JfServerUrl $Server
        if ($normalized -ne $config.ServerUrl) {
            if ($config.ServerUrl) { Show-JfLine "Switching server from $($config.ServerUrl) to $normalized." }
            $config.ServerUrl = $normalized
            $config.AccessToken = ''
            $config.TokenProtection = ''
            $config.UserId = ''
            $dirty = $true
        }
        $script:Jf.ServerUrl = $normalized
    }
    elseif ($env:JF_SERVER) {
        $script:Jf.ServerUrl = ConvertTo-JfServerUrl $env:JF_SERVER
        $script:Jf.ServerFromEnv = $true
    }
    else {
        $script:Jf.ServerUrl = $config.ServerUrl
    }

    if ($env:JF_TOKEN) {
        $script:Jf.Token = $env:JF_TOKEN
        $script:Jf.TokenFromEnv = $true
    }
    elseif (-not $script:Jf.ServerFromEnv -and $config.AccessToken) {
        $script:Jf.Token = Unprotect-JfToken -Value $config.AccessToken -Protection $config.TokenProtection
        if (-not $script:Jf.Token) {
            Show-JfWarning 'The saved token could not be decrypted (was the config copied from another user or PC?). Please sign in again.'
        }
        $script:Jf.UserId = $config.UserId
        $script:Jf.UserName = $config.UserName
    }
    if ($dirty) { Save-JfConfig -Config $config -Path $ConfigPath }
}

function Show-JfToolStatus {
    <#
    .SYNOPSIS
        Reports where mpv and fzf were found, or how to install them if they are missing.
    #>
    $mpv = Find-JfTool -Name mpv -Override $script:Jf.Config.MpvPath
    $fzf = Find-JfTool -Name fzf
    if ($mpv) { Show-JfLine "mpv: $mpv" }
    else {
        Show-JfWarning 'mpv was not found (checked PATH, scoop, winget, Program Files and Chocolatey). Install it with:'
        foreach ($line in @(Get-JfInstallHint -Name mpv)) { Show-JfLine "  $line" }
    }
    if ($fzf) {
        $v = Get-JfFzfVersion -Path $fzf
        Show-JfLine ("fzf: {0}{1}" -f $fzf, $(if ($v) { " ($v)" } else { '' }))
    }
    else {
        Show-JfWarning 'fzf was not found; jf will use numbered menus. For the full experience install it with:'
        foreach ($line in @(Get-JfInstallHint -Name fzf)) { Show-JfLine "  $line" }
    }
}

function Invoke-JfMain {
    <#
    .SYNOPSIS
        Entry point: parses options, signs in when needed and runs the requested action.
    #>
    [CmdletBinding()]
    param(
        [string[]]$Query,
        [switch]$Continue,
        [switch]$NextUp,
        [switch]$Latest,
        [switch]$Browse,
        [int]$Season,
        [string]$Episode,
        [switch]$Download,
        [string]$Interface,
        [string]$Quality,
        [string]$Resume,
        [switch]$NoSync,
        [switch]$Login,
        [switch]$Logout,
        [string]$Server,
        [switch]$Insecure,
        [switch]$Trace,
        [switch]$Version
    )
    if ($Version) {
        Write-Output ("jf-cli {0} (PowerShell {1})" -f $script:JfVersion, $PSVersionTable.PSVersion)
        return
    }
    # Unknown options end up in -Query (it takes the remaining arguments), so reject them here.
    $unknown = @($Query | Where-Object { $_ -match '^-[A-Za-z]' })
    if ($unknown.Count -gt 0) {
        throw [JfException]::new("Unknown option: $($unknown[0]). See: Get-Help jf -Full")
    }
    $queryText = (@($Query) -join ' ').Trim()
    $hasSeason = $PSBoundParameters.ContainsKey('Season')
    $hasEpisode = $PSBoundParameters.ContainsKey('Episode')
    if (($hasSeason -or $hasEpisode) -and -not $queryText) {
        throw [JfException]::new('-Season and -Episode need a search term, for example: jf "show name" -s 1 -e 3')
    }
    if ($Login -and $Logout) { throw [JfException]::new('Use either -Login or -Logout, not both.') }
    $episodeRange = if ($hasEpisode) { ConvertFrom-JfEpisodeRange $Episode } else { $null }
    $bitrate = ConvertFrom-JfQuality $Quality
    $hasQuality = $PSBoundParameters.ContainsKey('Quality')
    $listOption = @('Continue', 'NextUp', 'Latest', 'Browse', 'Season', 'Episode', 'Download', 'Trace' | Where-Object { $PSBoundParameters.ContainsKey($_) })
    if ($Interface -eq 'Desktop' -and $listOption.Count -gt 0) {
        throw [JfException]::new("-Interface Desktop cannot be combined with -$($listOption[0]), which uses the lists.")
    }
    $modes = [int]$Continue.IsPresent + [int]$NextUp.IsPresent + [int]$Latest.IsPresent + [int]$Browse.IsPresent + [int][bool]$queryText
    if ($modes -gt 1) { throw [JfException]::new('Choose only one of: a search term, -Continue, -NextUp, -Latest, -Browse.') }

    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $originalOut = [Console]::OutputEncoding
    $originalIn = [Console]::InputEncoding
    try {
        # UTF-8 both ways so non-ASCII titles survive the pipes to and from fzf and mpv.
        try {
            [Console]::OutputEncoding = $utf8
            [Console]::InputEncoding = $utf8
        }
        catch { Show-JfTrace "Could not switch the console to UTF-8: $($_.Exception.Message)" }
        $script:OutputEncoding = $utf8

        Initialize-JfSession -Server $Server -Trace:$Trace -Insecure:$Insecure
        if ($Insecure) { Show-JfWarning 'Certificate checks are off for this run (-Insecure).' }
        $script:Jf.Run = @{
            Query        = $queryText
            Season       = if ($hasSeason) { $Season } else { $null }
            EpisodeRange = $episodeRange
            Continue     = [bool]$Continue
            NextUp       = [bool]$NextUp
            Latest       = [bool]$Latest
            Browse       = [bool]$Browse
            Download     = [bool]$Download
            Bitrate      = if ($hasQuality) { $bitrate } elseif ($Download) { 0L } else { ConvertFrom-JfQuality $script:Jf.Config.Quality }
            ResumeMode   = if ($Resume) { $Resume } else { $script:Jf.Config.ResumeMode }
            NoSync       = [bool]$NoSync
        }

        if ($Logout) {
            Invoke-JfLogout
            return
        }
        $look = if ($Interface) { $Interface } elseif ($listOption.Count -gt 0) { 'Lists' } else { $script:Jf.Config.Interface }
        if ($look -eq 'Desktop' -and -not $Login) {
            $problem = Get-JfDesktopProblem
            if (-not $problem) {
                $script:Jf.NextInterface = 'Desktop'
                return
            }
            Show-JfWarning "$problem jf shows lists instead."
        }
        if ($Login -or -not $script:Jf.ServerUrl -or -not $script:Jf.Token) {
            Invoke-JfLogin
        }
        $null = Confirm-JfSession
        if ($Login -and $modes -eq 0) {
            # 'jf -Login' alone only signs in; it is also the first run, so show what was found.
            Show-JfToolStatus
            Show-JfLine 'Ready. Run jf to open the menu, or jf "show name" to search.'
            return
        }
        Initialize-JfPicker
        Invoke-JfNavigation -Start (Get-JfFirstScreen)
    }
    finally {
        try {
            [Console]::OutputEncoding = $originalOut
            [Console]::InputEncoding = $originalIn
        }
        catch { Show-JfTrace 'Could not restore the console encoding.' }
        if ($IsWindows -and -not [Console]::IsOutputRedirected) {
            try { [Console]::CursorVisible = $true } catch { Show-JfTrace 'Could not show the cursor.' }
        }
        if ((Test-Path variable:script:Jf) -and $script:Jf) {
            foreach ($dir in $script:Jf.TempDirs) {
                Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

#endregion

Initialize-JfState

# Run the app unless this file is being dot-sourced (tests do: . ./jf.ps1).
if ($MyInvocation.InvocationName -ne '.') {
    try {
        Invoke-JfMain @PSBoundParameters
        if ($script:Jf.NextInterface -eq 'Desktop') {
            $option = Get-JfInterfaceOption -Bound $PSBoundParameters
            if ($script:Jf.Run.Query) { $option.Query = $script:Jf.Run.Query }
            & (Join-Path $PSScriptRoot 'jf-desktop.ps1') @option
            exit $LASTEXITCODE
        }
        exit 0   # otherwise fzf's exit code for Esc (130) would look like a failure of jf
    }
    catch {
        Show-JfFatal -ErrorRecord $_
        exit 1
    }
}
