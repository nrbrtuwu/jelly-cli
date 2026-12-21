#Requires -Version 7.4
# Pester 5 tests for the pure logic in jf.ps1. Run from the repository root:
#   Invoke-Pester ./tests
# jf.ps1 is dot-sourced, which defines its functions without starting the app.

# Pester shares variables between BeforeAll/BeforeEach and It blocks through scopes, which
# PSScriptAnalyzer cannot follow, so it reports them as "assigned but never used".
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '',
    Justification = 'Pester: variables set in setup blocks are read in It blocks.')]
param()

BeforeAll {
    . "$PSScriptRoot/../jf.ps1"

    function Get-TestHttpError {
        param([int]$Code, [string]$Message = "Response status code does not indicate success: $Code")
        $response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]$Code)
        [Microsoft.PowerShell.Commands.HttpResponseException]::new($Message, $response)
    }

    function Initialize-TestState {
        Initialize-JfState
        $script:Jf.ServerUrl = 'https://jf.example.test/jellyfin'
        $script:Jf.Token = 'aaaabbbbccccddddeeeeffff00001111'
        $script:Jf.DeviceId = 'device-1'
        $script:Jf.ConfigPath = Join-Path $TestDrive 'api-config.json'
    }
}

Describe 'Get-JfProp' {
    BeforeAll {
        $item = [pscustomobject]@{
            Name     = 'Episode'
            UserData = [pscustomobject]@{ PlaybackPositionTicks = 1234; Played = $false }
            Empty    = $null
            Genres   = @('Drama')
        }
    }

    It 'throws under StrictMode for a missing property, which is why the helper exists' {
        Set-StrictMode -Version Latest
        { $item.ProductionYear } | Should -Throw
    }

    It 'returns the default for a missing property' {
        Get-JfProp $item 'ProductionYear' -Default 0 | Should -Be 0
    }

    It 'walks nested paths' {
        Get-JfProp $item 'UserData.PlaybackPositionTicks' -Default 0 | Should -Be 1234
    }

    It 'returns the default for a missing nested property' {
        Get-JfProp $item 'UserData.UnplayedItemCount' -Default -1 | Should -Be -1
    }

    It 'returns the default when an intermediate value is missing or null' {
        Get-JfProp $item 'Missing.Deeper' -Default 'x' | Should -Be 'x'
        Get-JfProp $item 'Empty.Deeper' -Default 'y' | Should -Be 'y'
        Get-JfProp $null 'Anything' -Default 'z' | Should -Be 'z'
    }

    It 'keeps false values instead of using the default' {
        Get-JfProp $item 'UserData.Played' -Default $true | Should -BeFalse
    }

    It 'reads dictionaries' {
        Get-JfProp @{ A = @{ B = 5 } } 'A.B' | Should -Be 5
        Get-JfProp @{ A = 1 } 'B' -Default 7 | Should -Be 7
    }

    It 'does not unroll a single-element array' {
        $genres = Get-JfProp $item 'Genres'
        , $genres | Should -BeOfType [array]
        $genres.Count | Should -Be 1
    }
}

Describe 'ConvertTo-JfInvariant' {
    It 'uses a dot as decimal separator even in a decimal-comma culture' {
        $saved = [cultureinfo]::CurrentCulture
        try {
            [cultureinfo]::CurrentCulture = 'de-DE'
            ConvertTo-JfInvariant 754.3 | Should -Be '754.3'
            ConvertTo-JfInvariant ([double]1234567.25) | Should -Be '1234567.25'
        }
        finally { [cultureinfo]::CurrentCulture = $saved }
    }

    It 'formats booleans and dates for the API' {
        ConvertTo-JfInvariant $true | Should -Be 'true'
        ConvertTo-JfInvariant ([datetime]::new(2026, 1, 2, 3, 4, 5, [DateTimeKind]::Utc)) | Should -Be '2026-01-02T03:04:05.0000000Z'
    }
}

Describe 'ConvertTo-JfServerUrl' {
    It 'normalizes <In> to <Out>' -ForEach @(
        @{ In = 'https://jelly.example.com/'; Out = 'https://jelly.example.com' }
        @{ In = 'jelly.example.com'; Out = 'https://jelly.example.com' }
        @{ In = '  https://host:8920/jellyfin/  '; Out = 'https://host:8920/jellyfin' }
        @{ In = 'http://192.168.1.5:8096'; Out = 'http://192.168.1.5:8096' }
        @{ In = 'https://host/jellyfin/web/#/home.html'; Out = 'https://host/jellyfin' }
        @{ In = 'https://host/web/index.html'; Out = 'https://host' }
        @{ In = 'https://HOST.Example.com:443/Base'; Out = 'https://host.example.com/Base' }
        @{ In = 'http://[::1]:8096/'; Out = 'http://[::1]:8096' }
    ) {
        ConvertTo-JfServerUrl $In | Should -BeExactly $Out
    }

    It 'rejects <In>' -ForEach @(
        @{ In = '' }
        @{ In = 'ftp://host' }
        @{ In = 'https://' }
    ) {
        { ConvertTo-JfServerUrl $In } | Should -Throw -ExceptionType ([JfException])
    }
}

Describe 'Test-JfLocalAddress' {
    It '<HostName> is local: <Expected>' -ForEach @(
        @{ HostName = 'localhost'; Expected = $true }
        @{ HostName = '127.0.0.1'; Expected = $true }
        @{ HostName = '10.0.0.2'; Expected = $true }
        @{ HostName = '192.168.1.20'; Expected = $true }
        @{ HostName = '172.20.0.1'; Expected = $true }
        @{ HostName = 'nas.local'; Expected = $true }
        @{ HostName = 'nas'; Expected = $true }
        @{ HostName = '[::1]'; Expected = $true }
        @{ HostName = 'jelly.example.com'; Expected = $false }
        @{ HostName = '8.8.8.8'; Expected = $false }
        @{ HostName = '172.32.0.1'; Expected = $false }
    ) {
        Test-JfLocalAddress -HostName $HostName | Should -Be $Expected
    }
}

Describe 'Query strings and URLs' {
    It 'encodes values and leaves out null and empty ones' {
        $q = [ordered]@{ searchTerm = 'a b&c=d'; parentId = $null; empty = ''; limit = 50 }
        Get-JfQueryString $q | Should -BeExactly '?searchTerm=a%20b%26c%3Dd&limit=50'
    }

    It 'encodes non-ASCII text as UTF-8' {
        # "cafe" with an accent, then three katakana characters (kept as escapes: ASCII-only source)
        Get-JfQueryString ([ordered]@{ searchTerm = "caf`u{E9} `u{30CA}`u{30EB}`u{30C8}" }) |
            Should -BeExactly '?searchTerm=caf%C3%A9%20%E3%83%8A%E3%83%AB%E3%83%88'
    }

    It 'joins arrays with commas and writes booleans as true/false' {
        $q = [ordered]@{ Fields = @('Overview', 'Genres'); Recursive = $true; EnableImages = $false }
        Get-JfQueryString $q | Should -BeExactly '?Fields=Overview%2CGenres&Recursive=true&EnableImages=false'
    }

    It 'uses the invariant culture for numbers' {
        $saved = [cultureinfo]::CurrentCulture
        try {
            [cultureinfo]::CurrentCulture = 'hu-HU'
            Get-JfQueryString ([ordered]@{ x = 1.5 }) | Should -BeExactly '?x=1.5'
        }
        finally { [cultureinfo]::CurrentCulture = $saved }
    }

    It 'returns an empty string for no query' {
        Get-JfQueryString $null | Should -BeExactly ''
        Get-JfQueryString ([ordered]@{ a = $null }) | Should -BeExactly ''
    }

    It 'keeps the base path and handles slashes' {
        Get-JfUrl -BaseUrl 'https://host:8920/jellyfin/' -Path '/Items' -Query ([ordered]@{ userId = 'abc' }) |
            Should -BeExactly 'https://host:8920/jellyfin/Items?userId=abc'
        Get-JfUrl -BaseUrl 'https://host' -Path 'System/Info/Public' -Query $null |
            Should -BeExactly 'https://host/System/Info/Public'
    }
}

Describe 'Get-JfAuthHeader' {
    It 'leaves out Token before login' {
        $h = Get-JfAuthHeader -Token '' -DeviceId 'abc' -DeviceName 'PC' -ClientVersion '1.2.3'
        $h | Should -BeExactly 'MediaBrowser Client="jf-cli", Device="PC", DeviceId="abc", Version="1.2.3"'
    }

    It 'adds the token when there is one' {
        $h = Get-JfAuthHeader -Token 'tok123' -DeviceId 'abc' -DeviceName 'PC' -ClientVersion '1.2.3'
        $h | Should -Match ', Token="tok123"$'
    }

    It 'URL-encodes quotes, commas and spaces so the header cannot break' {
        $h = Get-JfAuthHeader -Token '' -DeviceId 'abc' -DeviceName 'Bob''s "PC", den' -ClientVersion '1'
        $h | Should -Match 'Device="Bob%27s%20%22PC%22%2C%20den"'
        ($h -split '", ').Count | Should -Be 4
    }
}

Describe 'Hide-JfSecret' {
    BeforeEach { Initialize-TestState }

    It 'redacts the current token anywhere in the text' {
        Hide-JfSecret "failed for aaaabbbbccccddddeeeeffff00001111 at x" | Should -Not -Match 'aaaabbbb'
    }

    It 'redacts <Name>' -ForEach @(
        @{ Name = 'Token= in headers'; Text = 'MediaBrowser Client="jf-cli", Token="zzz999"'; Secret = 'zzz999' }
        @{ Name = 'api_key in URLs'; Text = 'https://h/Videos/1/stream?api_key=zzz999&static=true'; Secret = 'zzz999' }
        @{ Name = 'Quick Connect secrets'; Text = 'GET https://h/QuickConnect/Connect?secret=zzz999'; Secret = 'zzz999' }
        @{ Name = 'AccessToken in JSON'; Text = '{"AccessToken":"zzz999","User":{}}'; Secret = 'zzz999' }
        @{ Name = 'passwords in JSON'; Text = '{"Username":"me","Pw":"zzz999"}'; Secret = 'zzz999' }
    ) {
        $out = Hide-JfSecret $Text
        $out | Should -Not -Match $Secret
        $out | Should -Match '\*\*\*'
    }

    It 'passes ordinary text through' {
        Hide-JfSecret 'GET https://h/Items?userId=1' | Should -BeExactly 'GET https://h/Items?userId=1'
    }
}

Describe 'ConvertFrom-JfEpisodeRange' {
    It 'parses <Text>' -ForEach @(
        @{ Text = '5'; Start = 5; End = 5 }
        @{ Text = '5-8'; Start = 5; End = 8 }
        @{ Text = ' 5 - 8 '; Start = 5; End = 8 }
        @{ Text = '12-'; Start = 12; End = [int]::MaxValue }
    ) {
        $r = ConvertFrom-JfEpisodeRange $Text
        $r.Start | Should -Be $Start
        $r.End | Should -Be $End
    }

    It 'rejects <Text>' -ForEach @(
        @{ Text = '' }
        @{ Text = 'x' }
        @{ Text = '8-5' }
        @{ Text = '-3' }
        @{ Text = '1,2' }
    ) {
        { ConvertFrom-JfEpisodeRange $Text } | Should -Throw -ExceptionType ([JfException])
    }
}

Describe 'Config' {
    BeforeEach {
        Initialize-JfState
        $path = Join-Path $TestDrive ("cfg-{0}\config.json" -f [guid]::NewGuid().ToString('N'))
    }

    It 'returns defaults when there is no file' {
        $c = Read-JfConfig -Path $path
        $c.ResumeMode | Should -Be 'Ask'
        $c.SyncIntervalSeconds | Should -Be 10
        $c.ShowSpecials | Should -BeTrue
        , $c.MpvExtraArgs | Should -BeOfType [array]
    }

    It 'round-trips values, creating the folder' {
        $c = Get-JfDefaultConfig
        $c.ServerUrl = 'https://host/jf'
        $c.MpvExtraArgs = @('--fs')
        $c.AutoplayNext = $true
        Save-JfConfig -Config $c -Path $path
        $r = Read-JfConfig -Path $path
        $r.ServerUrl | Should -Be 'https://host/jf'
        $r.AutoplayNext | Should -BeTrue
        , $r.MpvExtraArgs | Should -BeOfType [array]
        $r.MpvExtraArgs | Should -Be @('--fs')
    }

    It 'fills in keys missing from an older config and keeps unknown keys' {
        $null = New-Item -ItemType Directory -Path (Split-Path $path) -Force
        Set-Content -LiteralPath $path -Value '{"ServerUrl":"https://old","FutureKey":42,"AutoplayCountdownSeconds":"7"}'
        $r = Read-JfConfig -Path $path
        $r.ServerUrl | Should -Be 'https://old'
        $r.ResumeMode | Should -Be 'Ask'
        $r.AutoplayCountdownSeconds | Should -Be 7
        $r.FutureKey | Should -Be 42
    }

    It 'reports invalid JSON clearly' {
        $null = New-Item -ItemType Directory -Path (Split-Path $path) -Force
        Set-Content -LiteralPath $path -Value '{ not json'
        { Read-JfConfig -Path $path } | Should -Throw -ExceptionType ([JfException]) -ExpectedMessage '*not valid JSON*'
    }

    It 'leaves no temp files behind' {
        Save-JfConfig -Config (Get-JfDefaultConfig) -Path $path
        @(Get-ChildItem -LiteralPath (Split-Path $path) -Force).Name | Should -Be @('config.json')
    }

    It 'encrypts the token with DPAPI on Windows' -Skip:(-not $IsWindows) {
        $p = Protect-JfToken -Token 'secret-token-123'
        $p.Protection | Should -Be 'DPAPI'
        $p.Value | Should -Not -Match 'secret-token'
        Unprotect-JfToken -Value $p.Value -Protection $p.Protection | Should -BeExactly 'secret-token-123'
    }

    It 'stores the token as plain text elsewhere' -Skip:$IsWindows {
        $p = Protect-JfToken -Token 'secret-token-123'
        $p.Protection | Should -Be 'None'
        Unprotect-JfToken -Value $p.Value -Protection $p.Protection | Should -BeExactly 'secret-token-123'
    }

    It 'returns an empty token when decryption fails' -Skip:(-not $IsWindows) {
        Unprotect-JfToken -Value '01000000d08c9ddfgarbage' -Protection 'DPAPI' | Should -BeExactly ''
    }

    It 'never writes the plain token into the saved file on Windows' -Skip:(-not $IsWindows) {
        $c = Get-JfDefaultConfig
        $p = Protect-JfToken -Token 'plain-token-xyz'
        $c.AccessToken = $p.Value
        $c.TokenProtection = $p.Protection
        Save-JfConfig -Config $c -Path $path
        Get-Content -LiteralPath $path -Raw | Should -Not -Match 'plain-token-xyz'
    }
}

Describe 'Initialize-JfSession' {
    BeforeEach {
        $path = Join-Path $TestDrive ("sess-{0}\config.json" -f [guid]::NewGuid().ToString('N'))
        $savedServer = $env:JF_SERVER
        $savedToken = $env:JF_TOKEN
        $env:JF_SERVER = $null
        $env:JF_TOKEN = $null
        Mock Show-JfLine { }
        Mock Show-JfWarning { }
    }
    AfterEach {
        $env:JF_SERVER = $savedServer
        $env:JF_TOKEN = $savedToken
    }

    It 'generates the DeviceId once and keeps it' {
        Initialize-JfSession -ConfigPath $path
        $first = $script:Jf.DeviceId
        $first | Should -Match '^[0-9a-f]{32}$'
        Initialize-JfSession -ConfigPath $path
        $script:Jf.DeviceId | Should -Be $first
    }

    It 'loads and decrypts the saved token' {
        $c = Get-JfDefaultConfig
        $c.ServerUrl = 'https://saved'
        $p = Protect-JfToken -Token 'tok-saved'
        $c.AccessToken = $p.Value
        $c.TokenProtection = $p.Protection
        Save-JfConfig -Config $c -Path $path
        Initialize-JfSession -ConfigPath $path
        $script:Jf.ServerUrl | Should -Be 'https://saved'
        $script:Jf.Token | Should -Be 'tok-saved'
    }

    It 'uses JF_SERVER and JF_TOKEN without saving them' {
        $env:JF_SERVER = 'https://env-server/'
        $env:JF_TOKEN = 'env-token'
        Initialize-JfSession -ConfigPath $path
        $script:Jf.ServerUrl | Should -Be 'https://env-server'
        $script:Jf.Token | Should -Be 'env-token'
        $saved = Read-JfConfig -Path $path
        $saved.ServerUrl | Should -Be ''
        $saved.AccessToken | Should -Be ''
    }

    It '-Server switches the saved server and drops the old token' {
        $c = Get-JfDefaultConfig
        $c.ServerUrl = 'https://old'
        $c.AccessToken = 'x'
        $c.TokenProtection = 'None'
        Save-JfConfig -Config $c -Path $path
        Initialize-JfSession -ConfigPath $path -Server 'new.example.com/jf/'
        $script:Jf.ServerUrl | Should -Be 'https://new.example.com/jf'
        $script:Jf.Token | Should -Be ''
        (Read-JfConfig -Path $path).ServerUrl | Should -Be 'https://new.example.com/jf'
    }
}

Describe 'Invoke-JfApi' {
    BeforeEach {
        Initialize-TestState
        Mock Show-JfWarning { }
        Mock Start-Sleep { }
    }

    It 'builds the URL, sends the auth header and returns the parsed object' {
        # OriginalString: [uri].ToString() would show the decoded form, not what is sent.
        Mock Invoke-RestMethod { [pscustomobject]@{ Uri = $Uri.OriginalString; Auth = $Headers.Authorization; Accept = $Headers.Accept } }
        $r = Invoke-JfApi -Path '/Items' -Query ([ordered]@{ userId = 'u1'; searchTerm = 'a b' })
        $r.Uri | Should -BeExactly 'https://jf.example.test/jellyfin/Items?userId=u1&searchTerm=a%20b'
        $r.Auth | Should -Match '^MediaBrowser Client="jf-cli", Device="[^"]+", DeviceId="device-1", Version="[^"]+", Token="aaaabbbb'
        $r.Accept | Should -Be 'application/json'
    }

    It 'sends bodies as compact JSON' {
        Mock Invoke-RestMethod { [pscustomobject]@{ Body = $Body; ContentType = $ContentType; Method = $Method } }
        $r = Invoke-JfApi -Method POST -Path '/Sessions/Playing' -Body @{ ItemId = 'abc'; PositionTicks = 10 }
        ($r.Body | ConvertFrom-Json).ItemId | Should -Be 'abc'
        $r.ContentType | Should -Match '^application/json'
        $r.Method | Should -Be 'POST'
    }

    It 'sends no token for anonymous calls' {
        Mock Invoke-RestMethod { [pscustomobject]@{ Auth = $Headers.Authorization } }
        (Invoke-JfApi -Path '/QuickConnect/Enabled' -Anonymous).Auth | Should -Not -Match 'Token='
    }

    It 'on 401 signs in again and retries the call once' {
        $script:calls = 0
        Mock Invoke-RestMethod {
            $script:calls++
            if ($script:calls -eq 1) { throw (Get-TestHttpError 401) }
            [pscustomobject]@{ Auth = $Headers.Authorization }
        }
        Mock Invoke-JfLogin { $script:Jf.Token = 'ffffeeeeddddccccbbbbaaaa99998888' }
        $r = Invoke-JfApi -Path '/Users/Me'
        Should -Invoke Invoke-JfLogin -Times 1 -Exactly
        Should -Invoke Invoke-RestMethod -Times 2 -Exactly
        $r.Auth | Should -Match 'Token="ffffeeee'
    }

    It 'gives up after one re-login if the server still says 401' {
        Mock Invoke-RestMethod { throw (Get-TestHttpError 401) }
        Mock Invoke-JfLogin { $script:Jf.Token = 'ffffeeeeddddccccbbbbaaaa99998888' }
        { Invoke-JfApi -Path '/Users/Me' } | Should -Throw -ExceptionType ([JfException]) -ExpectedMessage '*no longer valid*'
        Should -Invoke Invoke-JfLogin -Times 1 -Exactly
        Should -Invoke Invoke-RestMethod -Times 2 -Exactly
    }

    It 'does not re-login on 401 for anonymous or -NoReauth calls' {
        Mock Invoke-RestMethod { throw (Get-TestHttpError 401) }
        Mock Invoke-JfLogin { }
        { Invoke-JfApi -Method POST -Path '/Users/AuthenticateByName' -Body @{} -Anonymous } | Should -Throw -ExceptionType ([JfException])
        { Invoke-JfApi -Method POST -Path '/Sessions/Logout' -NoReauth } | Should -Throw -ExceptionType ([JfException])
        Should -Invoke Invoke-JfLogin -Times 0 -Exactly
    }

    It 'maps <Code> to a friendly message without retrying' -ForEach @(
        @{ Code = 403; Pattern = '*Permission denied (403)*' }
        @{ Code = 404; Pattern = '*Not found (404)*' }
        @{ Code = 400; Pattern = '*rejected the request (400*' }
        @{ Code = 500; Pattern = '*server error (500)*' }
        @{ Code = 503; Pattern = '*unavailable (503)*' }
    ) {
        Mock Invoke-RestMethod { throw (Get-TestHttpError $Code) }
        $err = $null
        try { Invoke-JfApi -Path '/Items/abc/Download' } catch { $err = $_.Exception }
        $err | Should -BeOfType ([JfException])
        $err.StatusCode | Should -Be $Code
        $err.Message | Should -BeLike $Pattern
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly
    }

    It 'retries once on a network error, then succeeds' {
        $script:calls = 0
        Mock Invoke-RestMethod {
            $script:calls++
            if ($script:calls -eq 1) { throw [System.Net.Http.HttpRequestException]::new('Connection reset by peer') }
            'ok'
        }
        Invoke-JfApi -Path '/Users/Me' | Should -Be 'ok'
        Should -Invoke Invoke-RestMethod -Times 2 -Exactly
    }

    It 'reports an unreachable server after the retry' {
        Mock Invoke-RestMethod { throw [System.Net.Http.HttpRequestException]::new('No such host is known.') }
        { Invoke-JfApi -Path '/Users/Me' } | Should -Throw -ExpectedMessage "Can't reach the Jellyfin server at https://jf.example.test/jellyfin*No such host*"
        Should -Invoke Invoke-RestMethod -Times 2 -Exactly
    }

    It 'redacts the token and secrets in -Trace output and error messages' {
        $script:Jf.Trace = $true
        Mock Invoke-RestMethod { throw (Get-TestHttpError 500 'boom aaaabbbbccccddddeeeeffff00001111') }
        $err = $null
        $output = try { Invoke-JfApi -Path '/QuickConnect/Connect' -Query @{ secret = 'qc-secret-777' } 6>&1 } catch { $err = $_.Exception }
        $text = (@($output) | ForEach-Object { "$_" }) -join "`n"
        $text | Should -Match 'GET https://jf.example.test/jellyfin/QuickConnect/Connect\?secret=\*\*\*'
        $text | Should -Not -Match 'qc-secret-777'
        $err.Message | Should -Match 'boom \*\*\*'
        $err.Message | Should -Not -Match 'aaaabbbb'
    }
}

Describe 'Tool discovery' {
    BeforeAll { Initialize-JfState }

    It 'resolves a scoop shim to the real executable' {
        $real = Join-Path $TestDrive 'scoop\apps\fzf\current\fzf.exe'
        $shim = Join-Path $TestDrive 'scoop\shims\fzf.exe'
        $null = New-Item -ItemType File -Path $real, $shim -Force
        Set-Content -LiteralPath ([System.IO.Path]::ChangeExtension($shim, '.shim')) -Value "path = `"$real`""
        Resolve-JfToolPath $shim | Should -Be $real
    }

    It 'prefers mpv.exe next to mpv.com on Windows' -Skip:(-not $IsWindows) {
        $dir = Join-Path $TestDrive 'mpvdir'
        $null = New-Item -ItemType File -Path (Join-Path $dir 'mpv.com'), (Join-Path $dir 'mpv.exe') -Force
        Mock Get-JfToolCandidate { Join-Path $dir 'mpv.com' }
        Find-JfTool -Name mpv | Should -Be (Join-Path $dir 'mpv.exe')
        Find-JfTool -Name mpv -Override (Join-Path $dir 'mpv.com') | Should -Be (Join-Path $dir 'mpv.exe')
    }

    It 'skips a lone mpv.com and moves on to the next candidate' -Skip:(-not $IsWindows) {
        $lone = Join-Path $TestDrive 'lone\mpv.com'
        $good = Join-Path $TestDrive 'good\mpv.exe'
        $null = New-Item -ItemType File -Path $lone, $good -Force
        Mock Get-JfToolCandidate { $lone; $good }
        Find-JfTool -Name mpv | Should -Be $good
    }

    It 'returns $null when nothing is installed' {
        Mock Get-JfToolCandidate { Join-Path $TestDrive 'nope\fzf.exe' }
        Find-JfTool -Name fzf | Should -BeNullOrEmpty
    }

    It 'suggests scoop first when scoop is present' -Skip:(-not $IsWindows) {
        Mock Get-Command { [pscustomobject]@{ Name = 'scoop' } } -ParameterFilter { $Name -eq 'scoop' }
        Get-JfInstallHint -Name mpv | Should -Be @('scoop bucket add extras', 'scoop install mpv')
        Get-JfInstallHint -Name fzf | Should -Be 'scoop install fzf'
    }
}

Describe 'Test-JfServer' {
    BeforeEach {
        Initialize-TestState
        Mock Show-JfLine { }
    }

    It 'names the server being tested (not the configured one) when it is unreachable' {
        Mock Invoke-WebRequest { throw [System.Net.Http.HttpRequestException]::new('No such host is known.') }
        { Test-JfServer -Url 'https://other.example.test' } |
            Should -Throw -ExpectedMessage "Can't reach the Jellyfin server at https://other.example.test (*"
    }

    It 'rejects servers older than 10.9' {
        Mock Invoke-WebRequest { [pscustomobject]@{ Content = '{"ProductName":"Jellyfin Server","Version":"10.8.13","ServerName":"old"}' } }
        { Test-JfServer -Url 'https://old.example.test' } | Should -Throw -ExpectedMessage '*needs Jellyfin 10.9 or newer*'
    }

    It 'rejects something that is not Jellyfin' {
        Mock Invoke-WebRequest { [pscustomobject]@{ Content = '<html>router login</html>' } }
        { Test-JfServer -Url 'https://router.example.test' } | Should -Throw -ExpectedMessage '*does not look like a Jellyfin server*'
    }

    It 'returns name and version' {
        Mock Invoke-WebRequest { [pscustomobject]@{ Content = '{"ProductName":"Jellyfin Server","Version":"12.1.0","ServerName":"Home"}' } }
        $r = Test-JfServer -Url 'https://ok.example.test'
        $r.Name | Should -Be 'Home'
        $r.Version | Should -Be '12.1.0'
        $r.Url | Should -Be 'https://ok.example.test'
    }
}

Describe 'Comment-based help' {
    BeforeAll { $help = Get-Help "$PSScriptRoot/../jf.ps1" -Full }

    It 'is found by Get-Help (it needs a blank line after #Requires)' {
        $help.Synopsis | Should -Match '^jf - '
    }

    It 'documents every parameter and has examples' {
        foreach ($p in $help.parameters.parameter) {
            "$($p.description.Text)" | Should -Not -BeNullOrEmpty -Because "-$($p.name) needs a description"
        }
        @($help.examples.example).Count | Should -BeGreaterOrEqual 3
    }
}

Describe 'Show-JfBigCode' {
    BeforeAll { Initialize-JfState }

    It 'draws five rows of block digits and the plain code' {
        $lines = @(Show-JfBigCode -Code '123456' 6>&1 | ForEach-Object { "$_" })
        $block = [string][char]0x2588
        @($lines | Where-Object { $_.Contains($block) }).Count | Should -Be 5
        $lines | Should -Contain '    Quick Connect code: 1 2 3 4 5 6'
    }
}

Describe 'Invoke-JfMain argument checks' {
    It 'rejects -Season without a query' {
        { Invoke-JfMain -Season 1 } | Should -Throw -ExpectedMessage '*need a search term*'
    }

    It 'rejects unknown options captured by -Query' {
        { Invoke-JfMain -Query '-x' } | Should -Throw -ExpectedMessage 'Unknown option: -x*'
    }

    It 'rejects an invalid episode range' {
        { Invoke-JfMain -Query 'show' -Episode 'abc' } | Should -Throw -ExpectedMessage "Invalid -Episode*"
    }

    It 'prints the version' {
        Invoke-JfMain -Version | Should -Match '^jf-cli \d+\.\d+\.\d+'
    }
}

Describe 'Complete runs against a mocked server' {
    BeforeEach {
        $saved = @{ Config = $env:JF_CONFIG; Server = $env:JF_SERVER; Token = $env:JF_TOKEN }
        $env:JF_SERVER = $null
        $env:JF_TOKEN = $null
        $env:JF_CONFIG = Join-Path $TestDrive ("run-{0}\config.json" -f [guid]::NewGuid().ToString('N'))
        $config = Get-JfDefaultConfig
        $config.ServerUrl = 'https://jf.example.test'
        $config.DeviceId = 'device-1'
        $protected = Protect-JfToken -Token 'saved-token-0001'
        $config.AccessToken = $protected.Value
        $config.TokenProtection = $protected.Protection
        Save-JfConfig -Config $config -Path $env:JF_CONFIG
        Mock Invoke-RestMethod { [pscustomobject]@{ Id = 'user-1'; Name = 'Tester' } }
    }
    AfterEach {
        $env:JF_CONFIG = $saved.Config
        $env:JF_SERVER = $saved.Server
        $env:JF_TOKEN = $saved.Token
    }

    It 'a plain run with a saved token reports who is signed in' {
        $text = (Invoke-JfMain 6>&1 | ForEach-Object { "$_" }) -join "`n"
        $plain = $text -replace "`e\[[0-9;]*m", ''
        $plain | Should -Match 'Signed in as Tester on https://jf\.example\.test'
        (Read-JfConfig -Path $env:JF_CONFIG).UserId | Should -Be 'user-1'
    }

    It '-Logout revokes the token on the server and removes it from the config' {
        $null = Invoke-JfMain -Logout 6>&1
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter { $Uri.AbsolutePath -eq '/Sessions/Logout' -and $Method -eq 'POST' }
        (Read-JfConfig -Path $env:JF_CONFIG).AccessToken | Should -BeExactly ''
    }
}

Describe 'Sign-in flows against a mocked server' {
    BeforeEach {
        Initialize-TestState
        $script:Jf.Token = ''
        Mock Start-Sleep { }
        Mock Wait-JfKey { }
    }

    It 'Quick Connect polls until approved, then exchanges the secret' {
        $script:polls = 0
        Mock Invoke-RestMethod {
            switch -Wildcard ($Uri.AbsolutePath) {
                '*/QuickConnect/Initiate' { return [pscustomobject]@{ Code = '123456'; Secret = 'qc-secret' } }
                '*/QuickConnect/Connect' { $script:polls++; return [pscustomobject]@{ Authenticated = ($script:polls -ge 2) } }
                '*/AuthenticateWithQuickConnect' { return [pscustomobject]@{ AccessToken = 'new-token'; Sent = $Body } }
            }
        }
        $auth = Invoke-JfQuickConnect 6>$null
        $script:polls | Should -Be 2
        $auth.AccessToken | Should -Be 'new-token'
        ($auth.Sent | ConvertFrom-Json).Secret | Should -Be 'qc-secret'
    }

    It 'Quick Connect returns nothing when the code has expired' {
        Mock Invoke-RestMethod {
            if ($Uri.AbsolutePath -like '*/Initiate') { return [pscustomobject]@{ Code = '123456'; Secret = 'qc-secret' } }
            throw (Get-TestHttpError 404)
        }
        Invoke-JfQuickConnect 6>$null | Should -BeNullOrEmpty
    }

    It 'password sign-in sends the credentials and saves the token encrypted' {
        Mock Read-Host { 'someone' } -ParameterFilter { -not $AsSecureString }
        Mock Read-Host {
            $s = [securestring]::new()
            foreach ($c in 'pw-for-test'.ToCharArray()) { $s.AppendChar($c) }
            $s
        } -ParameterFilter { $AsSecureString }
        Mock Invoke-RestMethod {
            $script:sent = $Body | ConvertFrom-Json
            [pscustomobject]@{ AccessToken = 'new-token-9999'; User = [pscustomobject]@{ Id = 'u9'; Name = 'someone' } }
        }
        $auth = Invoke-JfPasswordLogin
        $script:sent.Username | Should -Be 'someone'
        $script:sent.Pw | Should -Be 'pw-for-test'
        Save-JfLogin -Auth $auth
        $file = Get-Content -LiteralPath $script:Jf.ConfigPath -Raw
        $file | Should -Not -Match 'pw-for-test'
        if ($IsWindows) { $file | Should -Not -Match 'new-token-9999' }
        (Read-JfConfig -Path $script:Jf.ConfigPath).UserName | Should -Be 'someone'
    }
}
