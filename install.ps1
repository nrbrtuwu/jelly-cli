<#
.SYNOPSIS
    Sets up jf on Windows, so that typing jf works in every folder.
.DESCRIPTION
    Run it from the folder that holds jf.ps1. It
      - looks for PowerShell 7.4+, mpv and fzf, and offers to install only what is missing,
      - creates a small launcher, jf.cmd, in %USERPROFILE%\.local\bin,
      - adds that folder to your PATH if it is not there yet,
      - adds jf to your PowerShell 7 profile, so Tab completes its options,
      - asks which look jf should have: quick lists, or full-screen pages with posters.
    Nothing is installed without asking. Running it again is safe: do that after moving the
    folder, and jf points to the new place.
.PARAMETER Interface
    Lists or Desktop: chooses the look without asking. You can change it later in jf's Settings.
.PARAMETER Uninstall
    Removes the launcher and the profile line. Programs, settings and downloads stay.
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\install.ps1
    Works in every shell, also before PowerShell 7 is installed.
.EXAMPLE
    .\install.ps1 -Interface Desktop
    Does not ask which look you want.
.EXAMPLE
    .\install.ps1 -Uninstall
    Removes the jf command again.
#>
# This file must keep working in Windows PowerShell 5.1: a new PC has nothing else.
param([ValidateSet('Lists', 'Desktop')][string]$Interface, [switch]$Uninstall)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:JfScript = Join-Path $PSScriptRoot 'jf.ps1'
$script:Launcher = Join-Path $env:USERPROFILE '.local\bin\jf.cmd'
$script:ProfileComment = '# jf: terminal Jellyfin player'
$script:ExitCode = 0

function Show-Line {
    <#
    .SYNOPSIS
        Prints one line of the report, marked as done, as a warning, or as plain text.
    #>
    param([string]$Text, [ValidateSet('Done', 'Warning', 'Plain')][string]$Kind = 'Plain')
    switch ($Kind) {
        'Done' { Write-Host '  ok  ' -ForegroundColor Green -NoNewline }
        'Warning' { Write-Host '  !!  ' -ForegroundColor Yellow -NoNewline }
        default { Write-Host '      ' -NoNewline }
    }
    Write-Host $Text
}

function Find-PowerShell7 {
    <#
    .SYNOPSIS
        Returns the path of an installed PowerShell 7.4 or newer, or nothing.
    #>
    $candidates = @(Get-Command -Name pwsh -CommandType Application -All -ErrorAction SilentlyContinue |
            ForEach-Object { $_.Source })
    $candidates += @(
        "$env:ProgramFiles\PowerShell\7\pwsh.exe"
        "$env:LOCALAPPDATA\Microsoft\WindowsApps\pwsh.exe"
        "$env:USERPROFILE\scoop\apps\pwsh\current\pwsh.exe"
    )
    foreach ($path in ($candidates | Select-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $path)) { continue }
        try { $version = [string](& $path -NoLogo -NoProfile -Command '$PSVersionTable.PSVersion.ToString()') }
        catch { continue }
        if ($version -match '^(\d+\.\d+)' -and [version]$Matches[1] -ge [version]'7.4') { return $path }
    }
}

function Get-PowerShellInstallCommand {
    <#
    .SYNOPSIS
        Returns the command that installs PowerShell 7 with the package manager already present.
    #>
    if (Get-Command -Name scoop -ErrorAction SilentlyContinue) { return 'scoop install pwsh' }
    if (Get-Command -Name winget -ErrorAction SilentlyContinue) { return 'winget install --id Microsoft.PowerShell --exact' }
    'Get it from https://aka.ms/powershell'
}

function Invoke-InstallCommand {
    <#
    .SYNOPSIS
        Offers to install something. Runs the commands, and returns $true, only after a yes.
    #>
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string[]]$Command)
    Show-Line "$Name was not found. To install it:" -Kind Warning
    foreach ($line in $Command) { Show-Line "  $line" }
    if (@($Command | Where-Object { $_ -notmatch '^(scoop|winget) ' }).Count) { return $false }
    if ((Read-Host "      Install $Name now? [y/N]") -notmatch '^\s*y(es)?\s*$') { return $false }
    foreach ($line in $Command) {
        # Through cmd, because scoop's own script does not run under this script's strict mode.
        Start-Process -FilePath cmd.exe -ArgumentList '/d', '/c', $line -NoNewWindow -Wait
    }
    $true
}

function Get-ToolStatus {
    <#
    .SYNOPSIS
        Reports where jf finds mpv and fzf, and how to install them.
    .DESCRIPTION
        Asks jf.ps1 itself, so both always agree. Its functions stay inside this function.
    #>
    param([Parameter(Mandatory)][string[]]$Tool)
    . $script:JfScript
    $configured = [string](Read-JfConfig)['MpvPath']
    foreach ($item in $Tool) {
        $override = if ($item -eq 'mpv') { $configured } else { '' }
        [pscustomobject]@{
            Name    = $item
            Path    = Find-JfTool -Name $item -Override $override
            Install = @(Get-JfInstallHint -Name $item)
        }
    }
}

function Install-Tool {
    <#
    .SYNOPSIS
        Makes sure mpv and fzf are there, offering to install what is missing.
    #>
    foreach ($tool in @(Get-ToolStatus -Tool 'mpv', 'fzf')) {
        if (-not $tool.Path -and (Invoke-InstallCommand -Name $tool.Name -Command $tool.Install)) {
            $tool = Get-ToolStatus -Tool $tool.Name
        }
        if ($tool.Path) { Show-Line "$($tool.Name): $($tool.Path)" -Kind Done }
        elseif ($tool.Name -eq 'mpv') { Show-Line 'jf cannot play anything until mpv is installed.' -Kind Warning }
        else { Show-Line 'Without fzf, jf shows numbered lists instead of its menus.' -Kind Warning }
    }
}

function Get-SavedInterface {
    <#
    .SYNOPSIS
        Returns the look that jf's settings have now: Lists or Desktop.
    #>
    . $script:JfScript
    if ((Read-JfConfig)['Interface'] -eq 'Desktop') { 'Desktop' } else { 'Lists' }
}

function Save-Interface {
    <#
    .SYNOPSIS
        Saves the look in jf's settings.
    .DESCRIPTION
        The parameter is not called Interface, because loading jf.ps1 resets the names of its own
        parameters.
    #>
    param([Parameter(Mandatory)][string]$Choice)
    . $script:JfScript
    $config = Read-JfConfig
    $config['Interface'] = $Choice
    Save-JfConfig -Config $config
}

function Get-DesktopProblem {
    <#
    .SYNOPSIS
        Says why this terminal cannot show the desktop look, or returns ''.
    #>
    . $script:JfScript
    Get-JfDesktopProblem
}

function Select-Interface {
    <#
    .SYNOPSIS
        Asks which look jf should have, and saves the answer. Enter keeps the current one.
    #>
    param([string]$Choice)
    $current = Get-SavedInterface
    if (-not $Choice) {
        Show-Line ''
        Show-Line 'jf has two looks:'
        Show-Line '  1) Lists: quick menus that you filter by typing'
        Show-Line "  2) Desktop: full-screen pages with posters, like Jellyfin's desktop app"
    }
    while (-not $Choice) {
        try { $answer = [string](Read-Host "      Which one would you like? [$(if ($current -eq 'Desktop') { 2 } else { 1 })]") }
        catch { $answer = '' }   # nobody to ask, for example with pwsh -NonInteractive
        switch -Regex ($answer.Trim()) {
            '^$' { $Choice = $current }
            '^(1|l|lists?)$' { $Choice = 'Lists' }
            '^(2|d|desktop)$' { $Choice = 'Desktop' }
        }
        if (-not $Choice) { Show-Line 'Please type 1 or 2.' -Kind Warning }
    }
    if ($Choice -ne $current) { Save-Interface -Choice $Choice }
    Show-Line "look: $($Choice.ToLowerInvariant()). You can change it in jf, under Settings." -Kind Done
    if ($Choice -ne 'Desktop') { return }
    $problem = Get-DesktopProblem
    if ($problem) { Show-Line "$problem Without that, jf shows the lists." -Kind Warning }
}

function Get-LauncherText {
    <#
    .SYNOPSIS
        Returns the contents of jf.cmd.
    .DESCRIPTION
        cmd reads batch files in the console's code page, so letters such as accents in a path
        would break. %USERPROFILE% covers the usual case, an accent in the user name.
    #>
    param([Parameter(Mandatory)][string]$JfPath)
    $userFolder = $env:USERPROFILE.TrimEnd('\')
    $target = $JfPath.Replace('%', '%%')
    if ($JfPath.StartsWith("$userFolder\", [StringComparison]::OrdinalIgnoreCase)) {
        $target = '%USERPROFILE%' + $JfPath.Substring($userFolder.Length).Replace('%', '%%')
    }
    if ($target -match '[^\x20-\x7E]') {
        throw "Command Prompt cannot reliably open this folder, because its name has special letters: $(Split-Path $JfPath). Move it to a folder such as C:\jelly-cli and run install.ps1 there."
    }
    @(
        '@echo off'
        'rem Starts jf (terminal Jellyfin player) in PowerShell 7. Created by install.ps1.'
        "pwsh -NoLogo -NoProfile -File `"$target`" %*"
        ''
    ) -join "`r`n"
}

function Test-JfLauncher {
    <#
    .SYNOPSIS
        Tells whether a jf.cmd starts jf.ps1, and not some other program called jf.
    #>
    param([Parameter(Mandatory)][string]$Path)
    [IO.File]::ReadAllText($Path) -match '\bjf\.ps1\b'
}

function Save-Launcher {
    <#
    .SYNOPSIS
        Writes jf.cmd, and warns about other programs called jf.
    #>
    $text = Get-LauncherText -JfPath $script:JfScript
    if ((Test-Path -LiteralPath $script:Launcher) -and -not (Test-JfLauncher -Path $script:Launcher)) {
        throw "$($script:Launcher) belongs to another program, so it was left alone. Rename or remove it first."
    }
    $null = New-Item -ItemType Directory -Path (Split-Path $script:Launcher) -Force
    [IO.File]::WriteAllText($script:Launcher, $text, [Text.Encoding]::ASCII)
    Show-Line "launcher: $($script:Launcher)" -Kind Done
    $others = @(Get-Command -Name jf -All -CommandType Application, ExternalScript -ErrorAction SilentlyContinue |
            Where-Object { $_.Source -notin $script:Launcher, $script:JfScript })
    foreach ($other in $others) {
        Show-Line "Another program is also called jf and may start instead: $($other.Source)" -Kind Warning
    }
}

function Test-PathFolder {
    <#
    .SYNOPSIS
        Tells whether a folder is listed in one of the given PATH values.
    #>
    param([Parameter(Mandatory)][string]$Folder, [AllowNull()][AllowEmptyString()][string[]]$PathValue)
    foreach ($entry in (@($PathValue) -join ';') -split ';') {
        $full = [Environment]::ExpandEnvironmentVariables($entry.Trim().Trim('"')).TrimEnd('\')
        if ($full -eq $Folder.TrimEnd('\')) { return $true }
    }
    $false
}

function Add-UserPath {
    <#
    .SYNOPSIS
        Adds a folder to the end of the user's saved PATH. Returns $false if it was there already.
    .DESCRIPTION
        Uses the registry, because .NET's own method replaces variables such as %JAVA_HOME% in
        the existing entries with their current values.
    #>
    param([Parameter(Mandatory)][string]$Folder, [string]$KeyName = 'Environment')
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($KeyName)
    try {
        $old = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
        if (Test-PathFolder -Folder $Folder -PathValue $old, $machine) { return $false }
        $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString
        if ($key.GetValueNames() -contains 'Path') { $kind = $key.GetValueKind('Path') }
        $new = (@($old.TrimEnd(';'), $Folder) | Where-Object { $_ }) -join ';'
        $key.SetValue('Path', $new, $kind)
    }
    finally { $key.Dispose() }
    # Removing a variable that does not exist changes nothing, but makes .NET tell Windows that
    # the environment changed. Without that, new windows keep the old PATH until you sign out.
    [Environment]::SetEnvironmentVariable('JF_CLI_REFRESH', $null, 'User')
    $true
}

function Get-ProfilePath {
    <#
    .SYNOPSIS
        Returns the PowerShell 7 profile, also when this runs in Windows PowerShell 5.1.
    #>
    $folder = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PowerShell'
    if ($PSVersionTable.PSVersion.Major -ge 7) { $folder = Split-Path $PROFILE.CurrentUserAllHosts }
    Join-Path $folder 'Microsoft.PowerShell_profile.ps1'
}

function Edit-ProfileText {
    <#
    .SYNOPSIS
        Returns profile text with the jf alias set to -JfPath, or removed without -JfPath.
    #>
    param([AllowEmptyString()][string]$Text, [string]$JfPath)
    $comment = [regex]::Escape($script:ProfileComment)
    $pattern = "(?m)(?:^[ \t]*$comment[ \t]*\r?\n)?" +
        "^[ \t]*Set-Alias[ \t]+(?:-Name[ \t]+)?['`"]?jf['`"]?[ \t][^\r\n]*\bjf\.ps1\b[^\r\n]*(?:\r?\n|\z)"
    if (-not $JfPath) { $pattern = "(?m)(?:^[ \t]*\r?\n)?$pattern" }   # and the empty line above it
    $found = @([regex]::Matches($Text, $pattern))
    for ($i = $found.Count - 1; $i -ge 0; $i--) { $Text = $Text.Remove($found[$i].Index, $found[$i].Length) }
    if (-not $JfPath) { return $Text }

    $newLine = if ($Text -match '(?<!\r)\n') { "`n" } else { "`r`n" }
    $block = $script:ProfileComment + $newLine + "Set-Alias jf '$($JfPath.Replace("'", "''"))'" + $newLine
    if ($found.Count) { return $Text.Insert($found[0].Index, $block) }
    if ($Text -and -not $Text.EndsWith("`n")) { $Text += $newLine }
    if ($Text) { $Text += $newLine }
    $Text + $block
}

function Save-ProfileAlias {
    <#
    .SYNOPSIS
        Adds, updates or (without -JfPath) removes jf in the profile. Returns $true if it changed.
    .DESCRIPTION
        Keeps the file's encoding, and leaves a file alone that it cannot read exactly.
    #>
    param([Parameter(Mandatory)][string]$Path, [string]$JfPath)
    $text = ''
    $encoding = New-Object System.Text.UTF8Encoding($false, $true)
    if (Test-Path -LiteralPath $Path) {
        $reader = New-Object System.IO.StreamReader($Path, $encoding, $true)
        try {
            $text = $reader.ReadToEnd()
            $encoding = $reader.CurrentEncoding
        }
        catch [System.Text.DecoderFallbackException] {
            Show-Line "The profile is not saved as UTF-8, so it was left alone: $Path" -Kind Warning
            return $false
        }
        finally { $reader.Dispose() }
    }
    elseif (-not $JfPath) { return $false }

    $new = Edit-ProfileText -Text $text -JfPath $JfPath
    if ($new -ceq $text) { return $false }
    if ($JfPath -and $new -match "(?m)^[ \t]*(?:Set-Alias[ \t]+(?:-Name[ \t]+)?['`"]?jf['`"]?[ \t](?![^\r\n]*\bjf\.ps1\b)|function[ \t]+jf\b)") {
        Show-Line "The profile already uses the name jf for something else, so it was left alone: $Path" -Kind Warning
        return $false
    }
    $null = New-Item -ItemType Directory -Path (Split-Path $Path) -Force
    # Not through a temporary file: that would replace a profile that is a link to another file.
    [IO.File]::WriteAllText($Path, $new, $encoding)
    $true
}

function Test-Installation {
    <#
    .SYNOPSIS
        Starts jf through the launcher, like a new terminal would, and reports the result.
    #>
    $saved = $env:PSExecutionPolicyPreference
    $env:PSExecutionPolicyPreference = $null   # the policy this run was started with, if any
    try { $answer = (& $script:Launcher -v 2>&1 | Out-String).Trim() }
    finally { $env:PSExecutionPolicyPreference = $saved }
    if ($answer -match '^jf-cli \d') {
        Show-Line "test: $answer" -Kind Done
        return $true
    }
    Show-Line "jf did not start: $answer" -Kind Warning
    if ($answer -match 'disabled on this system|not digitally signed') {
        Show-Line 'Windows blocks scripts for your user. To allow your own scripts, run this in PowerShell 7:'
        Show-Line '  Set-ExecutionPolicy -Scope CurrentUser RemoteSigned'
    }
    $false
}

function Install-Jf {
    <#
    .SYNOPSIS
        Runs every installation step.
    #>
    param([string]$Interface)
    # Downloaded copies may not run otherwise.
    Get-ChildItem -LiteralPath (Split-Path $script:JfScript) -Filter 'jf*.ps1' -File | Unblock-File
    Install-Tool
    Save-Launcher
    $folder = Split-Path $script:Launcher
    $added = Add-UserPath -Folder $folder
    Show-Line "PATH: $folder $(if ($added) { 'added' } else { 'was already there' })" -Kind Done
    if (-not (Test-PathFolder -Folder $folder -PathValue $env:Path)) { $env:Path += ";$folder" }
    $path = Get-ProfilePath
    if (Save-ProfileAlias -Path $path -JfPath $script:JfScript) { Show-Line "profile: $path updated" -Kind Done }
    if (-not (Test-Installation)) {
        $script:ExitCode = 1
        return
    }
    Select-Interface -Choice $Interface
    Write-Output ''
    Write-Output "Done. $(if ($added) { 'Open a new terminal tab and type: jf' } else { 'Type: jf' })"
}

function Uninstall-Jf {
    <#
    .SYNOPSIS
        Removes the launcher and the profile line, and says what stays.
    #>
    if (-not (Test-Path -LiteralPath $script:Launcher)) { Show-Line 'launcher: not there' -Kind Done }
    elseif (Test-JfLauncher -Path $script:Launcher) {
        Remove-Item -LiteralPath $script:Launcher
        Show-Line "launcher removed: $($script:Launcher)" -Kind Done
    }
    else { Show-Line "$($script:Launcher) belongs to another program, so it was left alone." -Kind Warning }
    $path = Get-ProfilePath
    if (Save-ProfileAlias -Path $path) { Show-Line "profile: jf removed from $path" -Kind Done }
    Write-Output ''
    Write-Output 'Not removed: this folder, your PATH, mpv, fzf, PowerShell 7 and your downloads.'
    Write-Output 'Your settings and sign-in are in %APPDATA%\jf-cli. To sign out: .\jf.ps1 -Logout'
}

function Invoke-Installer {
    <#
    .SYNOPSIS
        Checks the requirements, moves to PowerShell 7 if needed, and installs or uninstalls.
    #>
    param([string]$Interface, [switch]$Uninstall)
    if ($env:OS -ne 'Windows_NT') { throw 'install.ps1 only supports Windows. For Linux and macOS, see README.md.' }
    if (-not $Uninstall -and -not (Test-Path -LiteralPath $script:JfScript)) {
        throw "jf.ps1 is missing. It must be in the same folder as install.ps1: $PSScriptRoot"
    }
    $running = $PSVersionTable.PSVersion
    if ([version]"$($running.Major).$($running.Minor)" -lt [version]'7.4') {
        $pwsh = Find-PowerShell7
        if (-not $pwsh -and -not $Uninstall) {
            if (Invoke-InstallCommand -Name 'PowerShell 7' -Command (Get-PowerShellInstallCommand)) { $pwsh = Find-PowerShell7 }
            if (-not $pwsh) { throw 'jf needs PowerShell 7.4 or newer. Install it, then run install.ps1 again.' }
        }
        if ($pwsh) {
            $arguments = @('-NoLogo', '-NoProfile', '-File', $PSCommandPath)
            if ($Uninstall) { $arguments += '-Uninstall' }
            if ($Interface) { $arguments += '-Interface', $Interface }
            & $pwsh $arguments
            $script:ExitCode = $LASTEXITCODE
            return
        }
    }
    if ($Uninstall) { Uninstall-Jf } else { Install-Jf -Interface $Interface }
}

# Run unless this file is being dot-sourced (tests do: . ./install.ps1).
if ($MyInvocation.InvocationName -ne '.') {
    try { Invoke-Installer -Interface $Interface -Uninstall:$Uninstall }
    catch {
        Show-Line $_.Exception.Message -Kind Warning
        $script:ExitCode = 1
    }
    exit $script:ExitCode
}
