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

.PARAMETER Quality
    'original' (default) plays the file directly. A bitrate such as 4M or 1500k asks the
    server for a transcoded stream at that bitrate. Alias: -q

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
$script:MinServerVersion = [version]'10.9.0'

#region Errors and state ------------------------------------------------------------------

class JfException : System.Exception {
    # A user-facing error: the top level prints only the message (no stack trace).
    [int]$StatusCode = 0
    JfException([string]$Message) : base($Message) { }
    JfException([string]$Message, [int]$StatusCode) : base($Message) { $this.StatusCode = $StatusCode }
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
        ResumeMode               = 'Ask'
        AutoplayNext             = $false
        AutoplayCountdownSeconds = 5
        SyncIntervalSeconds      = 10
        MpvPath                  = ''
        MpvExtraArgs             = @()
        FzfExtraArgs             = @()
        DownloadDir              = '~/Videos/jf-cli'
        AsciiOnly                = $false
        ShowSpecials             = $true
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
    $script:Jf.MpvPath = $mpv
    $script:Jf.FzfPath = $fzf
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
        [string]$Quality = 'original',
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
        $script:Jf.Run = @{
            Query        = $queryText
            Season       = if ($hasSeason) { $Season } else { $null }
            EpisodeRange = $episodeRange
            Continue     = [bool]$Continue
            NextUp       = [bool]$NextUp
            Latest       = [bool]$Latest
            Browse       = [bool]$Browse
            Download     = [bool]$Download
            Quality      = $Quality
            ResumeMode   = if ($Resume) { $Resume } else { $script:Jf.Config.ResumeMode }
            NoSync       = [bool]$NoSync
        }

        if ($Logout) {
            Invoke-JfLogout
            return
        }
        if ($Login -or -not $script:Jf.ServerUrl -or -not $script:Jf.Token) {
            Invoke-JfLogin
        }
        $null = Confirm-JfSession
        $s = $script:Jf.Style
        Show-JfSuccess ("Signed in as {0}{1}{2} on {3}" -f $s.Bold, $script:Jf.UserName, ($s.Reset + $s.Green), $script:Jf.ServerUrl)
        Show-JfToolStatus
        Show-JfLine 'Browsing and playback arrive in milestones 2 and 3.'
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
    }
    catch {
        Show-JfFatal -ErrorRecord $_
        exit 1
    }
}
