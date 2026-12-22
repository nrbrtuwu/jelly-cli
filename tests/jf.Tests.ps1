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

Describe 'README' {
    BeforeAll { $readme = Get-Content -LiteralPath "$PSScriptRoot/../README.md" -Raw -Encoding utf8 }

    It 'lists every option with its short form' {
        $common = [System.Management.Automation.Cmdlet]::CommonParameters
        foreach ($option in (Get-Command "$PSScriptRoot/../jf.ps1").Parameters.Values) {
            if ($option.Name -in $common) { continue }
            $readme | Should -Match "(?m)^\| ``-$($option.Name)\b"
            if ($option.Name -ne 'Query') { $readme | Should -Match "(?m)^\| ``-$($option.Name)\b.*\| ``-$($option.Aliases[0])`` \|" }
        }
    }

    It 'shows pictures that exist and have a description' {
        $images = [regex]::Matches($readme, '!\[(?<text>[^\]]*)\]\((?<file>[^)]+)\)')
        $images.Count | Should -BeGreaterThan 0
        foreach ($image in $images) {
            $image.Groups['text'].Value | Should -Not -BeNullOrEmpty
            Join-Path "$PSScriptRoot/.." $image.Groups['file'].Value | Should -Exist
        }
    }

    It 'lists every config key with its default' {
        $config = Get-JfDefaultConfig
        foreach ($key in $config.Keys) {
            $readme | Should -Match "``$key``"
            if ($config[$key] -is [bool] -or $config[$key] -is [int]) {
                $readme | Should -Match "(?m)^\| ``$key`` \| ``$("$($config[$key])".ToLowerInvariant())`` \|"
            }
        }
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

Describe 'Durations and positions' {
    It 'formats <Seconds> s as duration "<Duration>" and position "<Position>"' -ForEach @(
        @{ Seconds = 0; Duration = ''; Position = '00:00' }
        @{ Seconds = 20; Duration = '1m'; Position = '00:20' }
        @{ Seconds = 754; Duration = '13m'; Position = '12:34' }
        @{ Seconds = 1450; Duration = '24m'; Position = '24:10' }
        @{ Seconds = 3599; Duration = '1h 0m'; Position = '59:59' }
        @{ Seconds = 3600; Duration = '1h 0m'; Position = '1:00:00' }
        @{ Seconds = 6720; Duration = '1h 52m'; Position = '1:52:00' }
        @{ Seconds = 36065; Duration = '10h 1m'; Position = '10:01:05' }
    ) {
        Format-JfDuration ($Seconds * 10000000L) | Should -BeExactly $Duration
        Format-JfPosition ($Seconds * 10000000L) | Should -BeExactly $Position
    }

    It 'does not go below zero' {
        Format-JfDuration -5 | Should -BeExactly ''
        Format-JfPosition -5 | Should -BeExactly '00:00'
    }
}

Describe 'Item labels' {
    BeforeAll {
        function Get-TestItem {
            param([string]$Type, [hashtable]$Data = @{}, [hashtable]$UserData = @{})
            $all = @{ Type = $Type; UserData = [pscustomobject]$UserData } + $Data
            [pscustomobject]$all
        }
        $minute = 600000000L
    }
    BeforeEach {
        Initialize-TestState
        $script:Jf.Sym = Get-JfSymbolSet -Ascii $true   # '-' separator, '+' watched, '>' in progress
    }

    It 'writes the episode code <Code>' -ForEach @(
        @{ Data = @{ ParentIndexNumber = 1; IndexNumber = 3 }; Width = 2; Code = 'S01E03' }
        @{ Data = @{ ParentIndexNumber = 1; IndexNumber = 3; IndexNumberEnd = 4 }; Width = 2; Code = 'S01E03-E04' }
        @{ Data = @{ ParentIndexNumber = 1; IndexNumber = 3; IndexNumberEnd = 3 }; Width = 2; Code = 'S01E03' }
        @{ Data = @{ ParentIndexNumber = 1 }; Width = 2; Code = 'S01E??' }
        @{ Data = @{ ParentIndexNumber = 0; IndexNumber = 2 }; Width = 2; Code = 'S00E02' }
        @{ Data = @{ ParentIndexNumber = 21; IndexNumber = 7 }; Width = 3; Code = 'S21E007' }
        @{ Data = @{ IndexNumber = 443 }; Width = 3; Code = 'E443' }
        @{ Data = @{ Name = 'No numbers at all' }; Width = 2; Code = '' }
    ) {
        Get-JfEpisodeCode (Get-TestItem -Type 'Episode' -Data $Data) -Width $Width | Should -BeExactly $Code
    }

    It 'pads to three digits once a season passes episode 99' {
        Get-JfEpisodeWidth @([pscustomobject]@{ IndexNumber = 99 }) | Should -Be 2
        Get-JfEpisodeWidth @([pscustomobject]@{ IndexNumber = 5 }, [pscustomobject]@{ IndexNumber = 100 }) | Should -Be 3
        Get-JfEpisodeWidth @([pscustomobject]@{ IndexNumber = 98; IndexNumberEnd = 100 }) | Should -Be 3
        Get-JfEpisodeWidth @([pscustomobject]@{ Name = 'x' }) | Should -Be 2
        Get-JfEpisodeWidth @() | Should -Be 2
    }

    It 'labels a <Case>' -ForEach @(
        @{ Case = 'series'; Type = 'Series'; Data = @{ Name = 'Show'; ProductionYear = 2023; ChildCount = 2 }; User = @{ UnplayedItemCount = 5 }; Label = 'Show (2023) - 2 seasons - 5 unwatched' }
        @{ Case = 'watched series'; Type = 'Series'; Data = @{ Name = 'Show'; ProductionYear = 2023; ChildCount = 1 }; User = @{ Played = $true; UnplayedItemCount = 0 }; Label = 'Show (2023) - 1 season - +' }
        @{ Case = 'series without optional fields'; Type = 'Series'; Data = @{ Name = 'Show' }; User = @{}; Label = 'Show' }
        @{ Case = 'movie'; Type = 'Movie'; Data = @{ Name = 'Film'; ProductionYear = 2019; RunTimeTicks = 67200000000 }; User = @{}; Label = 'Film (2019) - 1h 52m' }
        @{ Case = 'watched movie'; Type = 'Movie'; Data = @{ Name = 'Film'; ProductionYear = 2019; RunTimeTicks = 67200000000 }; User = @{ Played = $true }; Label = 'Film (2019) - 1h 52m - +' }
        @{ Case = 'movie in progress'; Type = 'Movie'; Data = @{ Name = 'Film'; ProductionYear = 2019 }; User = @{ PlayedPercentage = 37.9; PlaybackPositionTicks = 9 }; Label = 'Film (2019) - > 37%' }
        @{ Case = 'movie whose name already ends with the year'; Type = 'Movie'; Data = @{ Name = 'Film (2019)'; ProductionYear = 2019 }; User = @{}; Label = 'Film (2019)' }
        @{ Case = 'season'; Type = 'Season'; Data = @{ Name = 'Season 1'; IndexNumber = 1; ChildCount = 12 }; User = @{ UnplayedItemCount = 3 }; Label = 'Season 1 - 12 eps - 3 unwatched' }
        @{ Case = 'season 0'; Type = 'Season'; Data = @{ Name = 'Season 0'; IndexNumber = 0; ChildCount = 1 }; User = @{ UnplayedItemCount = 1 }; Label = 'Specials - 1 ep - 1 unwatched' }
        @{ Case = 'season with only a name'; Type = 'Season'; Data = @{ Name = '13 - Thriller Bark' }; User = @{}; Label = '13 - Thriller Bark' }
        @{ Case = 'episode'; Type = 'Episode'; Data = @{ Name = 'Pilot'; ParentIndexNumber = 1; IndexNumber = 3; RunTimeTicks = 14400000000 }; User = @{}; Label = 'S01E03  Pilot  - 24m' }
        @{ Case = 'watched episode'; Type = 'Episode'; Data = @{ Name = 'Pilot'; ParentIndexNumber = 1; IndexNumber = 3; RunTimeTicks = 14400000000 }; User = @{ Played = $true }; Label = 'S01E03  Pilot  - 24m  +' }
        @{ Case = 'episode in progress'; Type = 'Episode'; Data = @{ Name = 'Pilot'; ParentIndexNumber = 1; IndexNumber = 3; RunTimeTicks = 14500000000 }; User = @{ PlaybackPositionTicks = 7540000000 }; Label = 'S01E03  Pilot  - > 12:34 / 24:10' }
        @{ Case = 'episode without a title'; Type = 'Episode'; Data = @{ ParentIndexNumber = 1; IndexNumber = 3 }; User = @{}; Label = 'S01E03  Episode 3' }
    ) {
        Format-JfItemLabel (Get-TestItem -Type $Type -Data $Data -UserData $User) | Should -BeExactly $Label
    }

    It 'labels episodes and movies in mixed lists' {
        $episode = Get-TestItem -Type 'Episode' -Data @{ Name = 'Pilot'; SeriesName = 'Show'; ParentIndexNumber = 1; IndexNumber = 4; RunTimeTicks = $minute * 20 } -UserData @{ PlaybackPositionTicks = $minute * 9 }
        Format-JfItemLabel $episode -WithSeries | Should -BeExactly 'Show - S01E04 Pilot - > 45%'
        $movie = Get-TestItem -Type 'Movie' -Data @{ Name = 'Film'; ProductionYear = 2019; RunTimeTicks = $minute * 20 } -UserData @{ PlaybackPositionTicks = $minute * 9 }
        Format-JfItemLabel $movie -WithSeries | Should -BeExactly 'Film (2019) - > 45%'
    }

    It 'colours by state: dim watched, green in progress, bold unwatched' {
        $script:Jf.Style = Get-JfStyle -Enabled $true
        $esc = [char]27
        Format-JfItemLabel (Get-TestItem -Type 'Movie' -Data @{ Name = 'A' } -UserData @{ Played = $true }) | Should -BeLike "$esc``[2m*"
        Format-JfItemLabel (Get-TestItem -Type 'Movie' -Data @{ Name = 'A' } -UserData @{ PlaybackPositionTicks = 5 }) | Should -Match ('^' + [regex]::Escape($PSStyle.Foreground.Green))
        Format-JfItemLabel (Get-TestItem -Type 'Movie' -Data @{ Name = 'A' }) | Should -BeLike "$esc``[1m*"
    }

    It 'removes tabs, newlines and escape codes from titles' {
        ConvertTo-JfPlainText "One`tTwo`r`nThree$([char]27)" | Should -BeExactly 'One Two Three'
        Format-JfItemLabel (Get-TestItem -Type 'Movie' -Data @{ Name = "A`tB" }) | Should -BeExactly 'A B'
    }

    It 'builds a preview with the facts, the state and a cleaned overview' {
        $movie = Get-TestItem -Type 'Movie' -Data @{ Name = 'Film'; ProductionYear = 2019; RunTimeTicks = $minute * 20; CommunityRating = 7.25; Genres = @('Drama'); Overview = 'First.<br><br>Second <i>part</i>.' } -UserData @{ PlaybackPositionTicks = $minute * 9 }
        $text = Get-JfPreviewText $movie
        $text | Should -BeExactly "Film (2019)`n20m - rated 7.3`nDrama`n> 09:00 / 20:00 (45%)`n`nFirst.`n`nSecond part."
        Get-JfPreviewText (Get-TestItem -Type 'Series' -Data @{ Name = 'Show' }) | Should -BeExactly 'Show'
    }
}

Describe 'Picker' {
    BeforeEach {
        Initialize-TestState
        $script:Jf.FzfPath = 'fzf-for-test'
        $script:Jf.FzfVersion = [version]'0.73.1'
        $items = @([pscustomobject]@{ Id = 'a'; Name = 'Same' }, [pscustomobject]@{ Id = 'b'; Name = 'Same' }, [pscustomobject]@{ Id = 'c'; Name = 'Other' })
        $label = { param($item) $item.Name }
    }

    It 'maps the hidden index back, so equal titles stay apart' {
        Mock Invoke-JfFzf { $script:sentLines = $Line; [pscustomobject]@{ ExitCode = 0; Line = @("1`tSame") } }
        $pick = Select-JfItem -Items $items -Label $label
        $script:sentLines | Should -Be @("0`tSame", "1`tSame", "2`tOther")
        $pick.Items[0].Id | Should -Be 'b'
        $pick.Index | Should -Be 1
        $pick.Key | Should -BeExactly ''
    }

    It 'returns nothing for back (exit code <_>)' -ForEach 1, 130 {
        $code = $_
        Mock Invoke-JfFzf { [pscustomobject]@{ ExitCode = $code; Line = @() } }
        Select-JfItem -Items $items -Label $label | Should -BeNullOrEmpty
    }

    It 'reports an fzf error instead of treating it as back' {
        Mock Invoke-JfFzf { [pscustomobject]@{ ExitCode = 2; Line = @() } }
        { Select-JfItem -Items $items -Label $label } | Should -Throw '*FzfExtraArgs*'
    }

    It 'writes one preview file per item and removes the folder afterwards' {
        Mock Invoke-JfFzf {
            $script:previewFolder = $Folder
            $script:previewText = Get-Content -LiteralPath (Join-Path $Folder '2.txt') -Raw
            [pscustomobject]@{ ExitCode = 130; Line = @() }
        }
        $null = Select-JfItem -Items $items -Label $label -Preview { param($item) "about $($item.Id)" }
        $script:previewText | Should -BeExactly 'about c'
        Test-Path -LiteralPath $script:previewFolder | Should -BeFalse
    }

    It 'decodes the --expect key line and several picks' {
        $result = ConvertFrom-JfFzfOutput -Line @('ctrl-w', "4`tA", "7`tB") -HasExpect
        $result.Key | Should -BeExactly 'ctrl-w'
        $result.Index | Should -Be @(4, 7)
        $enter = ConvertFrom-JfFzfOutput -Line @('', "4`tA") -HasExpect
        $enter.Key | Should -BeExactly ''
        $enter.Index | Should -Be @(4)
        (ConvertFrom-JfFzfOutput -Line @()).Index.Count | Should -Be 0
    }

    It 'only uses options the installed fzf understands' {
        $new = Get-JfFzfArgument -Prompt 'x' -Expect 'ctrl-r', 'ctrl-w' -StartIndex 4 -NoSort -Preview -Version '0.73.1'
        $new | Should -Contain '--bind=load:pos(5)'
        $new | Should -Contain '--expect=ctrl-r,ctrl-w'
        $new | Should -Contain '--prompt=x> '
        Get-JfFzfArgument -Prompt 'Continue queue?' -Version '0.73.1' | Should -Contain '--prompt=Continue queue? '
        $new | Should -Contain '--no-sort'
        $new | Should -Contain '--no-multi'
        $old = Get-JfFzfArgument -Prompt 'x' -StartIndex 4 -Version '0.30'
        $old -join ' ' | Should -Not -Match 'load:pos|no-sort|--expect'
    }

    It 'keeps quotes out of the preview command, which fzf would escape in a way cmd cannot read' {
        $preview = @(Get-JfFzfArgument -Prompt 'x' -Preview -Version '0.73.1' | Where-Object { $_ -like '--preview=*' })
        $preview.Count | Should -Be 1
        $preview[0] | Should -Not -Match '["'']'
    }

    It 'shrinks short questions to their contents where fzf can' {
        Get-JfFzfArgument -Prompt 'x' -Small -Version '0.73.1' | Should -Contain '--height=~80%'
        Get-JfFzfArgument -Prompt 'x' -Small -Version '0.30' | Should -Contain '--height=80%'
        Get-JfFzfArgument -Prompt 'x' -Version '0.73.1' | Should -Contain '--height=80%'
    }

    It 'adds FzfExtraArgs last so they win' {
        $script:Jf.Config.FzfExtraArgs = @('--height=50%')
        (Get-JfFzfArgument -Prompt 'x' -Version '0.73.1')[-1] | Should -Be '--height=50%'
    }
}

Describe 'Posters' {
    BeforeAll {
        # The same types that jf compiles in the background.
        $types = Add-Type -TypeDefinition (Get-JfPosterSource) -PassThru
        $sixelType = $types | Where-Object Name -EQ 'JfSixel'
        $loaderType = $types | Where-Object Name -EQ 'JfPosterLoader'

        function Get-TestPng {
            # Builds a PNG whose rows use every filter in turn, as real encoders do.
            param([int[][]]$Colour, [int]$Width, [int]$Height, [ValidateSet(3, 4)][int]$Channels = 3)
            $raw = [System.IO.MemoryStream]::new()
            $above = [int[]]::new($Width * $Channels)
            for ($y = 0; $y -lt $Height; $y++) {
                $row = [int[]]@(for ($x = 0; $x -lt $Width; $x++) {
                        $Colour[($x + $y) % $Colour.Count]
                        if ($Channels -eq 4) { 255 }
                    })
                $filter = $y % 5
                $raw.WriteByte($filter)
                for ($i = 0; $i -lt $row.Count; $i++) {
                    $a = if ($i -ge $Channels) { $row[$i - $Channels] } else { 0 }
                    $c = if ($i -ge $Channels) { $above[$i - $Channels] } else { 0 }
                    $b = $above[$i]
                    $guess = switch ($filter) {
                        0 { 0 }
                        1 { $a }
                        2 { $b }
                        3 { ($a + $b) -shr 1 }
                        4 {
                            $pa = [math]::Abs($b - $c); $pb = [math]::Abs($a - $c); $pc = [math]::Abs($a + $b - 2 * $c)
                            if ($pa -le $pb -and $pa -le $pc) { $a } elseif ($pb -le $pc) { $b } else { $c }
                        }
                    }
                    $raw.WriteByte(($row[$i] - $guess + 512) % 256)
                }
                $above = $row
            }
            $packed = [System.IO.MemoryStream]::new()
            $zip = [System.IO.Compression.ZLibStream]::new($packed, [System.IO.Compression.CompressionMode]::Compress, $true)
            $zip.Write($raw.ToArray())
            $zip.Dispose()
            $number = { param($n) $bytes = [BitConverter]::GetBytes([int]$n); [array]::Reverse($bytes); $bytes }
            $data = $packed.ToArray()
            $half = [int][math]::Floor($data.Count / 2)   # split, as large pictures are
            $png = [System.Collections.Generic.List[byte]]::new([byte[]](137, 80, 78, 71, 13, 10, 26, 10))
            $header = [byte[]](@(& $number $Width) + @(& $number $Height) + @(8, $(if ($Channels -eq 4) { 6 } else { 2 }), 0, 0, 0))
            foreach ($chunk in @{ N = 'IHDR'; D = $header }, @{ N = 'IDAT'; D = $data[0..($half - 1)] }, @{ N = 'IDAT'; D = $data[$half..($data.Count - 1)] }, @{ N = 'IEND'; D = @() }) {
                $png.AddRange([byte[]]@(& $number $chunk.D.Count))
                $png.AddRange([System.Text.Encoding]::ASCII.GetBytes($chunk.N))
                $png.AddRange([byte[]]@($chunk.D))
                $png.AddRange([byte[]](0, 0, 0, 0))   # checksum, not read
            }
            , $png.ToArray()
        }

        function Read-TestSixel {
            # Draws sixel text again: returns the colour of each pixel as 'r,g,b' in percent.
            param([string]$Text)
            $null = $Text -match '^\eP0;1;q"1;1;(\d+);(\d+)(.*)\e\\$'
            $width, $height, $body = [int]$Matches[1], [int]$Matches[2], $Matches[3]
            $pixels = [string[]]::new($width * $height)
            $palette = @{}
            $x = 0; $top = 0; $colour = ''
            foreach ($m in [regex]::Matches($body, '#(\d+);2;(\d+;\d+;\d+)|#(\d+)|!(\d+)([?-~])|([?-~])|(\$)|(-)')) {
                $g = $m.Groups
                if ($g[2].Success) { $palette[$g[1].Value] = $g[2].Value -replace ';', ','; continue }
                if ($g[3].Success) { $colour = $palette[$g[3].Value]; continue }
                if ($g[7].Success) { $x = 0; continue }
                if ($g[8].Success) { $x = 0; $top += 6; continue }
                $run = if ($g[4].Success) { [int]$g[4].Value } else { 1 }
                $bits = [int][char]($g[5].Value + $g[6].Value) - 63
                for ($n = 0; $n -lt $run; $n++, $x++) {
                    for ($k = 0; $k -lt 6; $k++) { if ($bits -band (1 -shl $k)) { $pixels[($top + $k) * $width + $x] = $colour } }
                }
            }
            [pscustomobject]@{ Width = $width; Height = $height; Pixels = $pixels }
        }

        function Get-TestLayout {
            param([string]$Kind = 'Poster', [int]$Width = 120, [int]$Height = 30)
            $size = [pscustomobject]@{ Width = $Width; Height = $Height }
            Mock Get-JfWindowSize { $size }.GetNewClosure()
            Get-JfPosterLayout -Kind $Kind
        }
    }

    BeforeEach {
        Initialize-TestState
        $script:Jf.FzfPath = 'fzf-for-test'
        $script:Jf.FzfVersion = [version]'0.73.1'
        $terminal = [pscustomobject]@{ Sixel = $true; CellWidth = 10; CellHeight = 20 }
        $script:Jf.Poster = @{ Terminal = $terminal; Shell = $null; Compiling = $null; Type = $loaderType; Client = $null }
    }

    It 'draws every pixel in its own colour (<Channels> channels)' -ForEach @{ Channels = 3 }, @{ Channels = 4 } {
        $colours = @(255, 0, 0), @(0, 0, 255), @(255, 255, 255), @(0, 0, 0)
        $drawn = Read-TestSixel ($sixelType::Encode((Get-TestPng -Colour $colours -Width 13 -Height 20 -Channels $Channels)))
        $drawn.Width, $drawn.Height | Should -Be 13, 20
        $names = '100,0,0', '0,0,100', '100,100,100', '0,0,0'
        $expected = for ($y = 0; $y -lt 20; $y++) { for ($x = 0; $x -lt 13; $x++) { $names[($x + $y) % 4] } }
        $drawn.Pixels -join ' ' | Should -BeExactly ($expected -join ' ')
    }

    It 'stays within 255 colours and close to the original in a colourful picture' {
        $colours = for ($i = 0; $i -lt 600; $i++) { , @((($i * 37) % 256), (($i * 91) % 256), (($i * 53) % 256)) }
        $text = $sixelType::Encode((Get-TestPng -Colour $colours -Width 40 -Height 40))
        [regex]::Matches($text, '#\d+;2;').Count | Should -BeLessOrEqual 255
        $drawn = Read-TestSixel $text
        $drawn.Pixels -contains $null | Should -BeFalse
        $average = ($drawn.Pixels | ForEach-Object { [int]$_.Split(',')[0] } | Measure-Object -Average).Average
        $average | Should -BeGreaterThan 45
        $average | Should -BeLessThan 55
    }

    It 'refuses a file that is not a picture it can read' {
        { $sixelType::Encode([byte[]]::new(60)) } | Should -Throw
    }

    It 'reads what the terminal says about itself: <Reply>' -ForEach @(
        @{ Reply = '[6;20;10t|[?61;4;6;7;52c'; Sixel = $true; Cell = '10x20' }
        @{ Reply = '[6;32;15t|[?62;22;4c'; Sixel = $true; Cell = '15x32' }
        @{ Reply = '[?61;6;7;14;22;42c'; Sixel = $false; Cell = '10x20' }
        @{ Reply = '[6;0;0t|[?1;2c'; Sixel = $false; Cell = '10x20' }
        @{ Reply = ''; Sixel = $false; Cell = '10x20' }
    ) {
        $info = ConvertFrom-JfTerminalReply ($Reply -replace '\|?\[', "$([char]27)[")
        $info.Sixel | Should -Be $Sixel
        "$($info.CellWidth)x$($info.CellHeight)" | Should -Be $Cell
    }

    It 'fits the image into the pane fzf will draw' {
        # Measured in fzf: a window of 120x30 has a preview pane of 47x19.
        $poster = Get-TestLayout
        $poster.Rows, $poster.Columns, $poster.TextWidth | Should -Be 14, 19, 26
        $still = Get-TestLayout -Kind 'Still'
        $still.Rows, $still.Columns | Should -Be 9, 32
        foreach ($kind in 'Poster', 'Still') {
            foreach ($size in @(100, 24), @(120, 60), @(250, 70), @(100, 90)) {
                $layout = Get-TestLayout -Kind $kind -Width $size[0] -Height $size[1]
                $layout.Columns | Should -BeLessOrEqual ([math]::Floor(($size[0] - 5) * 0.45) - 4)
                $layout.Rows | Should -BeLessOrEqual ([math]::Floor(($size[1] - 1) * 0.8) - 9)
            }
        }
    }

    It 'shows no image when <Case>' -ForEach @(
        @{ Case = 'the window is narrow'; Width = 90; Height = 40 }
        @{ Case = 'the window is low'; Width = 150; Height = 20 }
    ) {
        Get-TestLayout -Width $Width -Height $Height | Should -BeNullOrEmpty
    }

    It 'shows no image when posters are off, or the terminal or fzf cannot' {
        $script:Jf.Config.ShowPosters = $false
        Get-TestLayout | Should -BeNullOrEmpty
        (Get-JfImageQuery).enableImages | Should -BeFalse
        $script:Jf.Config.ShowPosters = $true
        (Get-JfImageQuery).enableImageTypes | Should -Be 'Primary'
        $script:Jf.Poster = $null
        Mock Get-JfTerminalInfo { [pscustomobject]@{ Sixel = $false; CellWidth = 10; CellHeight = 20 } }
        Get-TestLayout | Should -BeNullOrEmpty
        Get-TestLayout | Should -BeNullOrEmpty
        Should -Invoke Get-JfTerminalInfo -Times 1 -Exactly
        $script:Jf.Poster = $null
        $script:Jf.FzfVersion = [version]'0.65'
        Get-TestLayout | Should -BeNullOrEmpty
        Should -Invoke Get-JfTerminalInfo -Times 1 -Exactly
    }

    It 'compiles in the background once, and gives up quietly if that fails' {
        Mock Get-JfTerminalInfo { [pscustomobject]@{ Sixel = $true; CellWidth = 10; CellHeight = 20 } }
        $script:Jf.Poster = $null
        Test-JfPoster | Should -BeTrue
        $script:Jf.Poster.Type.Name | Should -Be 'JfPosterLoader'
        Mock Get-JfPosterSource { 'this is not C#' }
        $script:Jf.Poster = $null
        Test-JfPoster | Should -BeFalse
        Test-JfPoster | Should -BeFalse
    }

    It 'picks the image: <Case>' -ForEach @(
        @{ Case = 'movie'; Kind = 'Poster'; Item = @{ Id = 'm'; Type = 'Movie'; ImageTags = @{ Primary = 't1' } }; Expected = 'm t1' }
        @{ Case = 'episode in a mixed list'; Kind = 'Poster'; Item = @{ Id = 'e'; Type = 'Episode'; ImageTags = @{ Primary = 't1' }; SeriesId = 's'; SeriesPrimaryImageTag = 't2' }; Expected = 's t2' }
        @{ Case = 'episode of a series without a poster'; Kind = 'Poster'; Item = @{ Id = 'e'; Type = 'Episode'; ImageTags = @{ Primary = 't1' }; SeriesId = 's' }; Expected = 'e t1' }
        @{ Case = 'episode in its season'; Kind = 'Still'; Item = @{ Id = 'e'; Type = 'Episode'; ImageTags = @{ Primary = 't1' }; SeriesId = 's'; SeriesPrimaryImageTag = 't2' }; Expected = 'e t1' }
        @{ Case = 'episode without a scene'; Kind = 'Still'; Item = @{ Id = 'e'; Type = 'Episode'; ImageTags = @{}; SeriesId = 's'; SeriesPrimaryImageTag = 't2' }; Expected = '' }
        @{ Case = 'season without a poster'; Kind = 'Poster'; Item = @{ Id = 'x'; Type = 'Season'; ImageTags = @{}; SeriesId = 's'; SeriesPrimaryImageTag = 't2' }; Expected = 's t2' }
        @{ Case = 'nothing at all'; Kind = 'Poster'; Item = @{ Id = 'm'; Type = 'Movie' }; Expected = '' }
    ) {
        $url = Get-JfPosterUrl -Item ([pscustomobject]$Item) -Layout (Get-TestLayout -Kind $Kind)
        if (-not $Expected) { $url | Should -BeExactly ''; return }
        $id, $tag = $Expected.Split(' ')
        $url | Should -BeLike "https://jf.example.test/jellyfin/Items/$id/Images/Primary``?*"
        $url | Should -Match "[?&]tag=$tag(&|$)"
        $url | Should -Match '[?&]format=Png'
        $url | Should -Not -Match $script:Jf.Token
    }

    It 'wraps "<Text>" at <Width>' -ForEach @(
        @{ Text = 'one two three'; Width = 8; Expected = 'one two|three' }
        @{ Text = 'abcdefghij kl'; Width = 4; Expected = 'abcd|efgh|ij|kl' }
        @{ Text = ''; Width = 5; Expected = '' }
    ) {
        @(Split-JfText -Text $Text -Width $Width) -join '|' | Should -BeExactly $Expected
    }

    It 'puts the facts beside a poster, and everything below a still' {
        $esc = [char]27
        $text = "$esc[1mA film with quite a long title (2019)$esc[0m`n20m`n`nFirst.`n`nSecond."
        $layout = Get-TestLayout
        $lines = (Format-JfPosterText -Text $text -Layout $layout).Split("`n")
        $margin = ' ' * ($layout.Columns + 2)
        $lines[0] | Should -BeExactly "$margin$esc[1mA film with quite a long$esc[0m"
        $lines[1] | Should -BeExactly "$margin$esc[1mtitle (2019)$esc[0m"
        $lines[2] | Should -BeExactly "${margin}20m"
        $lines[3..($layout.Rows - 1)] -join '' | Should -BeExactly ''
        $lines[$layout.Rows..($lines.Count - 1)] | Should -Be ' ', 'First.', '', 'Second.'

        $layout = Get-TestLayout -Kind 'Still'
        $lines = (Format-JfPosterText -Text $text -Layout $layout).Split("`n")
        $lines[0..($layout.Rows - 1)] -join '' | Should -BeExactly ''
        $lines[$layout.Rows] | Should -BeExactly ' '
        $lines[($layout.Rows + 1)..($lines.Count - 1)] -join "`n" | Should -BeExactly $text
    }

    It 'keeps the image in place while the text scrolls, and lets fzf hear about new posters' {
        $with = @(Get-JfFzfArgument -Prompt 'x' -Preview -PosterRows 14 -Version '0.73.1')
        $with | Should -Contain '--listen=fzf.sock'
        ($with | Where-Object { $_ -like '--preview-window=*' }) | Should -BeLike '--preview-window=right,45%,wrap-word,noinfo,~15,<40(*'
        ($with | Where-Object { $_ -like '--preview=*' }) | Should -Match 'now'
        $without = @(Get-JfFzfArgument -Prompt 'x' -Preview -Version '0.73.1') -join ' '
        $without | Should -Not -Match 'listen|noinfo|~|now'
    }

    Context 'loading' {
        BeforeAll {
            $script:png = Get-TestPng -Colour @(255, 0, 0), @(0, 255, 0) -Width 20 -Height 30
            $web = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
            $web.Start()
            $port = $web.LocalEndpoint.Port
            $asked = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
            $webJob = Start-ThreadJob -ScriptBlock {
                $web = $using:web; $png = $using:png; $asked = $using:asked
                while ($true) {
                    try { $client = $web.AcceptTcpClient() } catch { return }
                    try {
                        $stream = $client.GetStream()
                        $reader = [System.IO.StreamReader]::new($stream)
                        $id = $reader.ReadLine().Split('/')[2]
                        while ($reader.ReadLine()) { $null = 0 }
                        $asked.Enqueue($id)
                        $code = if ($id -like 'gone*') { '404 Not Found' } else { '200 OK' }
                        $body = if ($id -like 'gone*') { [byte[]]::new(0) } elseif ($id -like 'odd*') { [byte[]]::new(50) } else { $png }
                        $head = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $code`r`nContent-Length: $($body.Length)`r`nConnection: close`r`n`r`n")
                        $stream.Write($head, 0, $head.Length)
                        $stream.Write($body, 0, $body.Length)
                    }
                    catch { $null = $_ }
                    $client.Dispose()
                }
            }
            function Wait-Test { param([scriptblock]$Until) for ($i = 0; $i -lt 200 -and -not (& $Until); $i++) { Start-Sleep -Milliseconds 20 }; & $Until }
        }
        AfterAll {
            $web.Stop()
            $webJob | Remove-Job -Force
        }
        BeforeEach {
            $script:Jf.Poster.Client = Get-JfHttpClient
            $folder = New-JfTempFolder
            $asked.Clear()
            $run = [guid]::NewGuid().ToString('N')   # the loader remembers posters by address
            0..39 | ForEach-Object { [System.IO.File]::WriteAllText("$folder/$_.txt", "a`nb`n `nabout $_") }
            $layout = [pscustomobject]@{ Rows = 2 }
            function Get-TestUrl { param([string[]]$Id) foreach ($i in $Id) { if ($i) { "http://127.0.0.1:$port/Items/$i/Images?$run" } else { '' } } }
            function Test-Drawn { param([int]$Row) [System.IO.File]::ReadAllText("$folder/$Row.txt").Contains("$([char]27)P0;1;q") }
        }
        AfterEach {
            Remove-Item -LiteralPath $folder -Recurse -Force
        }

        It 'loads around the cursor, follows it, and tells fzf when the shown one is ready' {
            $ear = [System.Net.Sockets.Socket]::new('Unix', 'Stream', 'Unspecified')
            $ear.Bind([System.Net.Sockets.UnixDomainSocketEndPoint]::new([System.IO.Path]::Combine($folder, 'fzf.sock')))
            $ear.Listen(10)
            $ear.ReceiveTimeout = 5000
            [System.IO.File]::WriteAllText("$folder/now", "0`r`n")
            $loader = Open-JfPosterLoader -Folder $folder -Url (Get-TestUrl (0..39)) -Layout $layout -First 0
            try {
                foreach ($row in 0, 30) {
                    if ($row) { [System.IO.File]::WriteAllText("$folder/now", "$row`r`n") }
                    $call = $ear.AcceptAsync()
                    $call.Wait(5000) | Should -BeTrue
                    $buffer = [byte[]]::new(500)
                    $size = $call.Result.Receive($buffer)
                    [System.Text.Encoding]::ASCII.GetString($buffer, 0, $size) | Should -BeLike 'POST /*refresh-preview'
                    $null = $call.Result.Send([byte[]](79, 75))
                    $call.Result.Dispose()
                    Test-Drawn $row | Should -BeTrue
                }
                Wait-Test { (Test-Drawn 38) -and (Test-Drawn 28) } | Should -BeTrue
            }
            finally {
                $loader.Dispose()
                $ear.Dispose()
            }
            $lines = [System.IO.File]::ReadAllText("$folder/30.txt").Split("`n")
            $lines.Count | Should -Be 4
            $lines[0, 1, 3] | Should -Be 'a', 'b', 'about 30'
            $lines[2] | Should -Match '^\e_G\e\[2A\eP0;1;q"1;1;20;30.*\e\\ $'
            Test-Drawn 20 | Should -BeFalse
            @($asked | Group-Object | Where-Object Count -GT 1).Count | Should -Be 0
        }

        It 'leaves the text alone when there is no usable image, and loads the rest' {
            $loader = Open-JfPosterLoader -Folder $folder -Url (Get-TestUrl 'gone', '', 'odd', 'fine') -Layout $layout -First 0
            try { Wait-Test { Test-Drawn 3 } | Should -BeTrue }
            finally { $loader.Dispose() }
            foreach ($i in 0..2) { [System.IO.File]::ReadAllText("$folder/$i.txt") | Should -BeExactly "a`nb`n `nabout $i" }
        }

        It 'has a poster ready at once the second time' {
            $urls = @(Get-TestUrl 'again')
            $loader = Open-JfPosterLoader -Folder $folder -Url $urls -Layout $layout -First 0
            $null = Wait-Test { Test-Drawn 0 }
            $loader.Dispose()
            [System.IO.File]::WriteAllText("$folder/0.txt", "a`nb`n `nnew")
            $loader = Open-JfPosterLoader -Folder $folder -Url $urls -Layout $layout -First 0
            Test-Drawn 0 | Should -BeTrue
            $loader.Dispose()
            @($asked).Count | Should -Be 1
        }

        It 'works through the menu, and cleans up' {
            Mock Get-JfWindowSize { [pscustomobject]@{ Width = 120; Height = 30 } }
            Mock Invoke-JfFzf {
                $script:menuFolder = $Folder
                $script:menuArguments = $Argument
                for ($i = 0; $i -lt 200 -and -not [System.IO.File]::ReadAllText("$Folder/0.txt").Contains('P0;1;q'); $i++) { Start-Sleep -Milliseconds 20 }
                $script:menuText = 0, 1 | ForEach-Object { [System.IO.File]::ReadAllText("$Folder/$_.txt") }
                [pscustomobject]@{ ExitCode = 130; Line = @() }
            }
            $script:Jf.ServerUrl = "http://127.0.0.1:$port"
            $list = @([pscustomobject]@{ Id = "menu$run"; Type = 'Movie'; ImageTags = @{ Primary = 't' } }, [pscustomobject]@{ Id = 'none'; Type = 'Movie' })
            $null = Select-JfItem -Items $list -Label { 'x' } -Preview { param($item) "about $($item.Id)" } -Image Poster
            $script:menuText[0] | Should -Match '(?s)about.*menu.*\eP0;1;q'
            $script:menuText[1] | Should -BeExactly 'about none'
            $script:menuArguments | Should -Contain '--listen=fzf.sock'
            Test-Path -LiteralPath $script:menuFolder | Should -BeFalse

            Mock Invoke-JfFzf { $script:menuArguments = $Argument; [pscustomobject]@{ ExitCode = 130; Line = @() } }
            $null = Select-JfItem -Items $list[1] -Label { 'x' } -Preview { 'text' } -Image Poster
            $script:menuArguments | Should -Not -Contain '--listen=fzf.sock'
        }
    }
}

Describe 'Numbered lists without fzf' {
    BeforeEach {
        Initialize-TestState
        $items = @(1..45 | ForEach-Object { [pscustomobject]@{ Id = "id$_" } })
        $label = { param($item) $item.Id }
        $script:answers = [System.Collections.Generic.Queue[string]]::new()
        Mock Read-Host { $script:answers.Dequeue() }
        Mock Show-JfLine { }
        Mock Show-JfWarning { }
    }

    It 'returns the item for a single number' {
        $script:answers.Enqueue('4')
        $pick = Select-JfItem -Items $items -Label $label
        $pick.Items.Count | Should -Be 1
        $pick.Items[0].Id | Should -Be 'id4'
        $pick.Index | Should -Be 3
    }

    It 'takes the start item for an empty answer' {
        $script:answers.Enqueue('')
        (Select-JfItem -Items $items -Label $label -StartIndex 21).Items[0].Id | Should -Be 'id22'
    }

    It 'pages, rejects bad input and goes back' {
        foreach ($a in 'n', 'n', 'n', 'p', '999', 'abc', '1,2', 'b') { $script:answers.Enqueue($a) }
        Select-JfItem -Items $items -Label $label | Should -BeNullOrEmpty
        $script:answers.Count | Should -Be 0
        Should -Invoke Show-JfWarning -Times 3 -Exactly
    }

    It 'accepts several numbers with -Multi' {
        $script:answers.Enqueue('2, 5-7,6')
        (Select-JfItem -Items $items -Label $label -Multi).Items.Id | Should -Be @('id2', 'id5', 'id6', 'id7')
    }

    It 'q leaves every menu' {
        $script:answers.Enqueue('q')
        { Select-JfItem -Items $items -Label $label } | Should -Throw -ExceptionType ([JfQuitException])
    }
}

Describe 'Seasons, start position and libraries' {
    BeforeEach { Initialize-TestState }

    It 'sorts seasons that only have a name by their number, after the numbered ones' {
        $names = '10 - Water Seven', '1 - Reverse Mountain', 'Extras', '2 - Whiskey Peak'
        $seasons = @($names | ForEach-Object { [pscustomobject]@{ Name = $_ } })
        (ConvertTo-JfSeasonOrder $seasons).Name | Should -Be @('1 - Reverse Mountain', '2 - Whiskey Peak', '10 - Water Seven', 'Extras')
        $numbered = @([pscustomobject]@{ Name = 'Specials'; IndexNumber = 0 }, [pscustomobject]@{ Name = 'Season 1'; IndexNumber = 1 }, [pscustomobject]@{ Name = '3 odd' })
        (ConvertTo-JfSeasonOrder $numbered).Name | Should -Be @('Specials', 'Season 1', '3 odd')
        @(ConvertTo-JfSeasonOrder @()).Count | Should -Be 0
    }

    It 'starts at the first item that is not fully watched, skipping Specials' {
        $watched = [pscustomobject]@{ Type = 'Season'; IndexNumber = 1; UserData = [pscustomobject]@{ Played = $true } }
        $open = [pscustomobject]@{ Type = 'Season'; IndexNumber = 2; UserData = [pscustomobject]@{ Played = $false } }
        $specials = [pscustomobject]@{ Type = 'Season'; IndexNumber = 0; UserData = [pscustomobject]@{ Played = $false } }
        Get-JfStartIndex @($specials, $watched, $open) | Should -Be 2
        Get-JfStartIndex @($watched, $watched) | Should -Be 0
        Get-JfStartIndex @() | Should -Be 0
    }

    It 'loads a library page by page and never lets collections replace movies' {
        $script:calls = [System.Collections.Generic.List[object]]::new()
        Mock Show-JfStatus { }
        Mock Invoke-JfApi {
            $script:calls.Add($Query.Clone())
            $left = [math]::Min(500, 1100 - $Query.startIndex)
            [pscustomobject]@{ TotalRecordCount = 1100; Items = @(1..$left | ForEach-Object { [pscustomobject]@{ Id = $_ } }) }
        }
        @(Get-JfLibraryItem -Library ([pscustomobject]@{ Id = 'lib'; Name = 'Films' })).Count | Should -Be 1100
        $script:calls.startIndex | Should -Be @(0, 500, 1000)
        $script:calls[0].collapseBoxSetItems | Should -BeFalse
    }

    It 'hides libraries jf cannot play and keeps mixed ones' {
        Mock Invoke-JfApi {
            [pscustomobject]@{ Items = @(
                    [pscustomobject]@{ Name = 'Films'; CollectionType = 'movies' }, [pscustomobject]@{ Name = 'Music'; CollectionType = 'music' }
                    [pscustomobject]@{ Name = 'Mixed' }, [pscustomobject]@{ Name = 'Shows'; CollectionType = 'tvshows' }) }
        }
        @(Get-JfLibrary).Name | Should -Be @('Films', 'Mixed', 'Shows')
    }

    It 'leaves out Specials when ShowSpecials is off' {
        Mock Invoke-JfApi { [pscustomobject]@{ Items = @([pscustomobject]@{ Name = 'S0'; IndexNumber = 0 }, [pscustomobject]@{ Name = 'S1'; IndexNumber = 1 }) } }
        @(Get-JfSeason -SeriesId 'x').Count | Should -Be 2
        $script:Jf.Config.ShowSpecials = $false
        @(Get-JfSeason -SeriesId 'x').Name | Should -Be @('S1')
    }
}

Describe 'Navigation' {
    BeforeEach {
        Initialize-TestState
        Mock Show-JfStatus { }
        Mock Show-JfWarning { }
        $series = [pscustomobject]@{ Id = 'show'; Type = 'Series'; Name = 'Show' }
        $seasons = @([pscustomobject]@{ Id = 's1'; Type = 'Season'; IndexNumber = 1 }, [pscustomobject]@{ Id = 's2'; Type = 'Season'; IndexNumber = 2 })
    }

    It 'goes back one level at a time and restores the cursor' {
        Mock Get-JfSeason { $seasons }
        Mock Get-JfEpisode { [pscustomobject]@{ Id = 'e1'; Type = 'Episode'; IndexNumber = 1 } }
        $script:seen = [System.Collections.Generic.List[string]]::new()
        Mock Select-JfItem {
            $script:seen.Add("$Prompt@$StartIndex")
            if ($script:seen.Count -eq 1) { return [pscustomobject]@{ Key = ''; Index = 1; Items = @($Items[1]) } }
        }
        Invoke-JfNavigation -Start (Get-JfItemScreen $series)
        $dot = $script:Jf.Sym.Dot
        $script:seen | Should -Be @('Show@0', "Show $dot Season 2@0", 'Show@1')
    }

    It 'skips the season list for a single season' {
        Mock Get-JfSeason { $seasons[0] }
        (Get-JfItemScreen $series).Name | Should -Be 'Episodes'
    }

    It 'shows an API error inside a menu and goes back one level' {
        Mock Invoke-JfScreen {
            if ($Screen.Name -eq 'Bad') { throw [JfException]::new('Server is gone.') }
            $script:visits++
            if ($script:visits -eq 1) { return @{ Name = 'Bad' } }
        }
        $script:visits = 0
        Invoke-JfNavigation -Start @{ Name = 'Main' }
        $script:visits | Should -Be 2
        Should -Invoke Show-JfWarning -Times 1 -Exactly -ParameterFilter { $Text -eq 'Server is gone.' }
    }

    It 'lets an error on the first screen end the run' {
        Mock Invoke-JfScreen { throw [JfException]::new('Server is gone.') }
        { Invoke-JfNavigation -Start @{ Name = 'Main' } } | Should -Throw 'Server is gone.'
    }

    It 'opens a single search hit directly and lists several' {
        Mock Get-JfSeason { $seasons }
        Mock Get-JfSearchResult { $series }
        (Get-JfSearchScreen -Term 'show').Name | Should -Be 'Seasons'
        Mock Get-JfSearchResult { $series; $series }
        (Get-JfSearchScreen -Term 'show').Name | Should -Be 'Items'
        Mock Get-JfSearchResult { }
        Get-JfSearchScreen -Term 'show' | Should -BeNullOrEmpty
    }
}

Describe 'Resume decision' {
    It '<Mode>, position <Position>, played <Played>, from start <FromStart>: <Expected>' -ForEach @(
        @{ Mode = 'Ask'; Position = 100; Played = $false; FromStart = $false; Expected = 'Ask' }
        @{ Mode = 'Always'; Position = 100; Played = $false; FromStart = $false; Expected = 'Resume' }
        @{ Mode = 'Never'; Position = 100; Played = $false; FromStart = $false; Expected = 'Start' }
        @{ Mode = 'Ask'; Position = 100; Played = $false; FromStart = $true; Expected = 'Start' }
        @{ Mode = 'Always'; Position = 100; Played = $false; FromStart = $true; Expected = 'Start' }
        @{ Mode = 'Ask'; Position = 0; Played = $false; FromStart = $false; Expected = 'Start' }
        @{ Mode = 'Always'; Position = 100; Played = $true; FromStart = $false; Expected = 'Start' }
    ) {
        Get-JfResumeDecision -Position $Position -Played $Played -Mode $Mode -FromStart:$FromStart | Should -BeExactly $Expected
    }

    Context 'asking' {
        BeforeEach {
            Initialize-TestState
            $script:Jf.Run = @{ ResumeMode = 'Ask' }
            $item = [pscustomobject]@{ Type = 'Movie'; Name = 'Film'; UserData = [pscustomobject]@{ PlaybackPositionTicks = 7540000000; Played = $false } }
        }

        It 'offers to resume first, then to start over' {
            Mock Select-JfItem { $script:offered = @($Items.Text); [pscustomobject]@{ Key = ''; Index = 0; Items = @($Items[0]) } }
            Read-JfStartPosition -Item $item | Should -Be 7540000000
            $script:offered | Should -Be @('Resume from 12:34', 'Start from the beginning')
            Mock Select-JfItem { [pscustomobject]@{ Key = ''; Index = 1; Items = @($Items[1]) } }
            Read-JfStartPosition -Item $item | Should -Be 0
        }

        It 'cancels on Esc, which is different from starting at 0' {
            Mock Select-JfItem { }
            $null -eq (Read-JfStartPosition -Item $item) | Should -BeTrue
            $null -eq (Read-JfStartPosition -Item $item -FromStart) | Should -BeFalse
        }
    }
}

Describe 'Playback info and versions' {
    BeforeEach {
        Initialize-TestState
        $script:Jf.Sym = Get-JfSymbolSet -Ascii $true
        $item = [pscustomobject]@{ Id = 'item1'; Type = 'Movie'; Name = 'Film' }
        $hd = [pscustomobject]@{ Id = 'hd'; Name = 'Film'; Container = 'mkv'; Size = 4509715661; MediaStreams = @([pscustomobject]@{ Type = 'Video'; Index = 0; Width = 1920; Height = 800 }) }
        $uhd = [pscustomobject]@{ Id = 'uhd'; Name = 'Film 4K' }
    }

    It 'uses a single version without asking' {
        Mock Invoke-JfApi { [pscustomobject]@{ PlaySessionId = 'ps1'; MediaSources = @($hd) } }
        Mock Select-JfItem { }
        $playback = Get-JfPlaybackInfo -Item $item
        $playback.Source.Id | Should -Be 'hd'
        $playback.PlaySessionId | Should -Be 'ps1'
        Should -Invoke Select-JfItem -Times 0 -Exactly
    }

    It 'asks when there are several versions, and can be cancelled' {
        Mock Invoke-JfApi { [pscustomobject]@{ PlaySessionId = 'ps1'; MediaSources = @($hd, $uhd) } }
        Mock Select-JfItem { [pscustomobject]@{ Key = ''; Index = 1; Items = @($Items[1]) } }
        (Get-JfPlaybackInfo -Item $item).Source.Id | Should -Be 'uhd'
        Mock Select-JfItem { }
        Get-JfPlaybackInfo -Item $item | Should -BeNullOrEmpty
    }

    It 'explains when there is nothing to play' {
        Mock Invoke-JfApi { [pscustomobject]@{ MediaSources = @() } }
        { Get-JfPlaybackInfo -Item $item } | Should -Throw "*no playable file*"
        Mock Invoke-JfApi { [pscustomobject]@{ MediaSources = @(); ErrorCode = 'NotAllowed' } }
        { Get-JfPlaybackInfo -Item $item } | Should -Throw '*NotAllowed*'
    }

    It 'labels versions by name, resolution, container and size' {
        Format-JfSourceLabel $hd | Should -BeExactly 'Film - 1080p - mkv - 4.2 GB'
        Format-JfSourceLabel $uhd | Should -BeExactly 'Film 4K'
    }

    It 'names <Width>x<Height> <Name>' -ForEach @(
        @{ Width = 3840; Height = 1600; Name = '4K' }, @{ Width = 1440; Height = 1080; Name = '1080p' }
        @{ Width = 1280; Height = 528; Name = '720p' }, @{ Width = 720; Height = 576; Name = '576p' }, @{ Width = 0; Height = 0; Name = '' }
    ) { Get-JfResolution -Width $Width -Height $Height | Should -BeExactly $Name }
}

Describe 'Subtitle choice' {
    BeforeAll {
        function Get-TestSubtitle {
            param([int]$Index, [string]$Language, [switch]$External, [switch]$Forced, [string]$Codec = 'subrip')
            [pscustomobject]@{ Type = 'Subtitle'; Index = $Index; Language = $Language; Codec = $Codec; IsExternal = [bool]$External; IsForced = [bool]$Forced; DisplayTitle = "$Language sub" }
        }
        # As on a real server: external files come first in the list, but mpv numbers them last.
        $mixed = [pscustomobject]@{ Id = 'ms1'; MediaStreams = @(
                (Get-TestSubtitle -Index 0 -Language 'hun' -External), [pscustomobject]@{ Type = 'Video'; Index = 1 }
                (Get-TestSubtitle -Index 3 -Language 'eng' -Forced), (Get-TestSubtitle -Index 4 -Language 'eng')) }
        $embedded = [pscustomobject]@{ Id = 'ms1'; MediaStreams = @((Get-TestSubtitle -Index 2 -Language 'eng')) }
    }
    BeforeEach { Initialize-TestState }

    It 'with SubtitleLanguages "<Languages>" picks <Expected>' -ForEach @(
        @{ Languages = 'hun'; Expected = '--sid=3' }
        @{ Languages = 'hu'; Expected = '--sid=3' }
        @{ Languages = 'eng'; Expected = '--sid=2' }
        @{ Languages = 'jpn, eng'; Expected = '--sid=2' }
        @{ Languages = 'jpn'; Expected = '--sid=no' }
    ) {
        $script:Jf.Config.SubtitleLanguages = $Languages
        @(Get-JfSubtitleArgument -ItemId 'i1' -Source $mixed)[-1] | Should -BeExactly $Expected
    }

    It 'leaves the choice to mpv without a preference' {
        $arguments = @(Get-JfSubtitleArgument -ItemId 'i1' -Source $mixed)
        $arguments.Count | Should -Be 1
        $arguments[0] | Should -BeLike '--sub-files-append=edl://*'
    }

    It 'leaves the choice to --slang when there are no external files' {
        $script:Jf.Config.SubtitleLanguages = 'hun, eng'
        @(Get-JfSubtitleArgument -ItemId 'i1' -Source $embedded) | Should -Be @('--slang=hun,eng')
    }

    It 'passes title, language and address with their lengths in bytes' {
        ConvertTo-JfEdlValue "k$([char]0xFC)ls$([char]0x151)" | Should -BeExactly "%7%k$([char]0xFC)ls$([char]0x151)"
        $url = 'https://jf.example.test/jellyfin/Videos/i1/ms1/Subtitles/0/0/Stream.srt'
        @(Get-JfSubtitleArgument -ItemId 'i1' -Source $mixed)[0] |
            Should -BeExactly "--sub-files-append=edl://!no_clip;!track_meta,title=%7%hun sub,lang=%3%hun;%$($url.Length)%$url"
    }

    It 'prefers the address the server gives and skips formats it cannot send' {
        $given = Get-TestSubtitle -Index 0 -Language 'hun' -External
        $given | Add-Member DeliveryUrl '/Videos/x/Stream.ass'
        Get-JfSubtitleUrl -ItemId 'i1' -Source $mixed -Stream $given | Should -BeExactly 'https://jf.example.test/jellyfin/Videos/x/Stream.ass'
        $image = [pscustomobject]@{ Id = 'ms1'; MediaStreams = @((Get-TestSubtitle -Index 0 -Language 'hun' -External -Codec 'dvdsub')) }
        @(Get-JfSubtitleArgument -ItemId 'i1' -Source $image).Count | Should -Be 0
    }

    It 'treats <A> and <B> as the same language' -ForEach @(
        @{ A = 'hu'; B = 'hun' }, @{ A = 'ger'; B = 'deu' }, @{ A = 'fr'; B = 'fre' }, @{ A = 'pt-BR'; B = 'por' }
    ) { ConvertTo-JfLanguageCode $A | Should -BeExactly (ConvertTo-JfLanguageCode $B) }
}

Describe 'mpv arguments' {
    BeforeEach {
        Initialize-TestState
        Mock Get-JfCaFile { 'C:\temp\ca.pem' }
        $playback = [pscustomobject]@{ Url = (Get-JfStreamUrl -ItemId 'i1' -Source ([pscustomobject]@{ Id = 'ms1' })); Subtitles = @('--slang=eng') }
        $episode = [pscustomobject]@{ Id = 'i1'; Type = 'Episode'; Name = 'The "Pilot", part 1'; SeriesName = 'Show'; ParentIndexNumber = 1; IndexNumber = 3 }
    }

    It 'writes the start position with a dot, even where the decimal separator is a comma' {
        $before = [cultureinfo]::CurrentCulture
        try {
            [cultureinfo]::CurrentCulture = [cultureinfo]::GetCultureInfo('hu-HU')
            $arguments = @(Get-JfMpvArgument -Item $episode -Playback $playback -StartTicks 7543400000)
        }
        finally { [cultureinfo]::CurrentCulture = $before }
        $arguments | Should -Contain '--start=754.34'
        @(Get-JfMpvArgument -Item $episode -Playback $playback) -match '^--start' | Should -BeNullOrEmpty
    }

    It 'sends the token in one header and never in an address' {
        $arguments = @(Get-JfMpvArgument -Item $episode -Playback $playback)
        $arguments | Should -Contain "--http-header-fields-append=Authorization: MediaBrowser Token=`"$($script:Jf.Token)`""
        @($arguments | Where-Object { $_.Contains($script:Jf.Token) }).Count | Should -Be 1
        $arguments[-2, -1] | Should -Be @('--', 'https://jf.example.test/jellyfin/Videos/i1/stream?static=true&mediaSourceId=ms1')
    }

    It 'titles the window with show, episode code and title' {
        $dash = $script:Jf.Sym.Dash
        @(Get-JfMpvArgument -Item $episode -Playback $playback)[0] | Should -BeExactly "--force-media-title=Show $dash S01E03 $dash The `"Pilot`", part 1"
        Get-JfMediaTitle ([pscustomobject]@{ Type = 'Movie'; Name = 'Film'; ProductionYear = 2019 }) | Should -BeExactly 'Film (2019)'
    }

    It 'checks certificates on https, unless -Insecure is used' {
        $arguments = @(Get-JfMpvArgument -Item $episode -Playback $playback)
        $arguments | Should -Contain '--tls-verify=yes'
        if ($IsWindows) { $arguments | Should -Contain '--tls-ca-file=C:\temp\ca.pem' }
        $script:Jf.Insecure = $true
        $arguments = @(Get-JfMpvArgument -Item $episode -Playback $playback)
        $arguments | Should -Contain '--tls-verify=no'
        $arguments | Should -Not -Contain '--tls-verify=yes'
        $script:Jf.Insecure = $false
        $script:Jf.ServerUrl = 'http://nas:8096'
        @(Get-JfMpvArgument -Item $episode -Playback $playback) -match 'tls' | Should -BeNullOrEmpty
    }

    It 'keeps resume points out of mpv, and puts MpvExtraArgs last so they win' {
        $script:Jf.Config.MpvExtraArgs = @('--fs', '--keep-open=yes')
        $script:Jf.Config.AudioLanguages = 'jpn, eng'
        $arguments = @(Get-JfMpvArgument -Item $episode -Playback $playback -IpcPath 'pipe-1' -LogFile 'log-1')
        foreach ($expected in '--save-position-on-quit=no', '--resume-playback=no', '--ytdl=no', '--alang=jpn,eng', '--input-ipc-server=pipe-1', '--log-file=log-1') {
            $arguments | Should -Contain $expected
        }
        $arguments.IndexOf('--keep-open=yes') | Should -BeGreaterThan $arguments.IndexOf('--keep-open=no')
        $arguments[-4, -3] | Should -Be @('--fs', '--keep-open=yes')
    }

    It 'gives every playback its own control channel' {
        Get-JfIpcPath | Should -Not -Be (Get-JfIpcPath)
        if ($IsWindows) { Get-JfIpcPath | Should -Match '^\\\\\.\\pipe\\jf-cli-[0-9a-f]{32}$' }
    }
}

Describe 'Playing' {
    BeforeEach {
        Initialize-TestState
        $script:Jf.Run = @{ ResumeMode = 'Ask' }
        Mock Show-JfWarning { }
        Mock Show-JfSuccess { }
        $item = [pscustomobject]@{ Id = 'i1'; Type = 'Movie'; Name = 'Film' }
        $playback = [pscustomobject]@{ Source = [pscustomobject]@{ Id = 'ms1' }; PlaySessionId = 'ps1'; PlayMethod = 'DirectPlay' }
    }

    It 'explains a failed stream with status <Status>' -ForEach @(
        @{ Status = 403; Text = '*refused the stream (403)*' }, @{ Status = 404; Text = '*cannot find the file*' }
        @{ Status = 503; Text = '*had an error*' }, @{ Status = 0; Text = '*could not be reached*' }, @{ Status = 200; Text = '*mpv could not open it*' }
    ) {
        $code = $Status
        Mock Invoke-WebRequest {
            if ($code -eq 0) { throw [System.Net.Http.HttpRequestException]::new('no route') }
            if ($code -ge 400) { throw (Get-TestHttpError $code) }
            [pscustomobject]@{ StatusCode = $code }
        }
        Get-JfPlaybackProblem -ExitCode 2 -Url 'https://jf.example.test/x' | Should -BeLike $Text
        Get-JfPlaybackProblem -ExitCode 1 -Url 'https://jf.example.test/x' | Should -BeLike '*MpvExtraArgs*'
    }

    It 'warns when mpv exits with code <Code>: <Warns>' -ForEach @(@{ Code = 0; Warns = 0 }, @{ Code = 2; Warns = 1 }) {
        $exit = $Code
        Mock Get-JfMpvPath { 'mpv' }
        Mock Get-JfMpvArgument { '--', 'https://jf.example.test/x' }
        Mock Get-JfPlaybackProblem { 'Because.' }
        Mock Get-JfSegment { }
        Mock Start-JfMpv {
            $info = [System.Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
            foreach ($a in '-NoProfile', '-Command', "exit $exit") { $info.ArgumentList.Add($a) }
            $info.UseShellExecute = $false
            [System.Diagnostics.Process]::Start($info)
        }
        Invoke-JfPlayer -Item $item -Playback $playback
        Should -Invoke Show-JfWarning -Times $Warns -Exactly
    }

    It 'says so when the server has no intro times: <Name>' -ForEach @(
        @{ Name = 'episode without any times'; Type = 'Episode'; Parts = @(); Mode = 'Ask'; Says = $true }
        @{ Name = 'episode with only credits'; Type = 'Episode'; Parts = @('credits'); Mode = 'Auto'; Says = $true }
        @{ Name = 'episode with an intro'; Type = 'Episode'; Parts = @('intro', 'credits'); Mode = 'Ask'; Says = $false }
        @{ Name = 'skipping intros is off'; Type = 'Episode'; Parts = @(); Mode = 'Off'; Says = $false }
        @{ Name = 'a film'; Type = 'Movie'; Parts = @(); Mode = 'Ask'; Says = $false }
    ) {
        $found = @($Parts | ForEach-Object { [pscustomobject]@{ Name = $_; Mode = 'Ask'; Start = 0L; End = 900000000L; Done = $false } })
        $script:Jf.Config.SkipIntro = $Mode
        $item.Type = $Type
        Mock Get-JfMpvPath { 'mpv' }
        Mock Get-JfMpvArgument { '--', 'https://jf.example.test/x' }
        Mock Get-JfSegment { $found }
        Mock Start-JfMpv { throw 'far enough' }
        { Invoke-JfPlayer -Item $item -Playback $playback } | Should -Throw 'far enough'
        Should -Invoke Show-JfSuccess -Times 1 -Exactly -ParameterFilter { ($Text -like '*no intro times from the server*') -eq $Says }
    }

    It 'removes the token from the log it keeps and deletes the original' {
        $raw = Join-Path $TestDrive 'raw.log'
        Set-Content -LiteralPath $raw -Value "option 'http-header-fields-append' = 'Authorization: MediaBrowser Token=`"$($script:Jf.Token)`"'"
        $keep = $env:TEMP; $env:TEMP = $TestDrive; $keepTmp = $env:TMP; $env:TMP = $TestDrive; $keepDir = $env:TMPDIR; $env:TMPDIR = $TestDrive
        try { $kept = Save-JfMpvLog -Path $raw }
        finally { $env:TEMP = $keep; $env:TMP = $keepTmp; $env:TMPDIR = $keepDir }
        $kept | Should -BeLike "*jf-cli-mpv.log"
        Get-Content -LiteralPath $kept -Raw | Should -Not -Match $script:Jf.Token
        Test-Path -LiteralPath $raw | Should -BeFalse
    }

    It 'plays with fresh data from the server, and not at all when cancelled' {
        Mock Get-JfItem { [pscustomobject]@{ Id = 'i1'; Type = 'Movie'; Name = 'Fresh'; UserData = [pscustomobject]@{ PlaybackPositionTicks = 900 } } }
        Mock Get-JfPlaybackInfo { $playback }
        Mock Invoke-JfPlayer { [pscustomobject]@{ Played = $false; Finished = $false; Ticks = 0 } }
        Mock Select-JfItem { }
        Show-JfPlayScreen (Get-JfPlayScreen -Item $item) | Should -BeNullOrEmpty
        Should -Invoke Invoke-JfPlayer -Times 0 -Exactly
        Show-JfPlayScreen (Get-JfPlayScreen -Item $item -FromStart) | Should -BeNullOrEmpty
        Should -Invoke Invoke-JfPlayer -Times 1 -Exactly -ParameterFilter { $Item.Name -eq 'Fresh' -and $StartTicks -eq 0 }
    }

    It 'says how to install mpv when it is missing' {
        Mock Find-JfTool { }
        { Get-JfMpvPath } | Should -Throw 'mpv was not found. Install it with:*'
    }
}

Describe 'Following mpv' {
    BeforeEach { Initialize-TestState }

    It 'keeps the last good position when mpv stops sending one' {
        $state = Get-JfPlayerState -StartTicks 50
        $state.Position | Should -Be 50
        $state.Started | Should -BeFalse
        foreach ($line in @(
                '{"data":null,"request_id":0,"error":"success"}'
                '{"event":"property-change","id":1,"name":"time-pos"}'
                '{"event":"property-change","id":3,"name":"duration","data":2621.64}'
                '{"event":"property-change","id":1,"name":"time-pos","data":754.34}'
                '{"event":"property-change","id":2,"name":"pause","data":true}'
                'not json', '', '[1,2]', '{"event":"something-new"}'
                '{"event":"property-change","id":1,"name":"time-pos","data":null}'
                '{"event":"end-file","reason":"quit","playlist_entry_id":1}'
            )) { Update-JfPlayerState -State $state -Line $line }
        $state.Started | Should -BeTrue
        $state.Position | Should -Be 7543400000
        $state.Duration | Should -Be 26216400000
        $state.Paused | Should -BeTrue
        $state.EndReason | Should -Be 'quit'
    }

    It 'at <At> s of <Length> s, end reason "<Reason>": finished <Finished>, ended early <Early>' -ForEach @(
        @{ At = 754; Length = 2621; Reason = 'quit'; Finished = $false; Early = $false }
        @{ At = 2618; Length = 2621; Reason = 'quit'; Finished = $true; Early = $false }
        @{ At = 2600; Length = 2621; Reason = 'eof'; Finished = $true; Early = $false }
        @{ At = 600; Length = 2621; Reason = 'eof'; Finished = $false; Early = $true }
        @{ At = 600; Length = 2621; Reason = 'error'; Finished = $false; Early = $true }
        @{ At = 3; Length = 6; Reason = 'quit'; Finished = $false; Early = $false }
        @{ At = 90; Length = 0; Reason = 'eof'; Finished = $true; Early = $false }
    ) {
        $state = Get-JfPlayerState
        $state.Started = $true
        $state.Position = $At * 10000000L
        $state.EndReason = $Reason
        $end = Get-JfStopPosition -State $state -RunTime ($Length * 10000000L)
        $end.Finished | Should -Be $Finished
        $end.EndedEarly | Should -Be $Early
        $expected = if ($Finished) { [math]::Max($At, $Length) } else { $At }
        $end.Ticks | Should -Be ($expected * 10000000L)
    }

    It 'never counts a video that did not start as finished' {
        $state = Get-JfPlayerState -StartTicks 26200000000
        $state.EndReason = 'error'
        $end = Get-JfStopPosition -State $state -RunTime 26216400000
        $end.Finished | Should -BeFalse
        $end.Ticks | Should -Be 26200000000
    }

    It 'talks over a named pipe without blocking' -Skip:(-not $IsWindows) {
        $path = Get-JfIpcPath
        $server = [System.IO.Pipes.NamedPipeServerStream]::new(($path -replace '^\\\\\.\\pipe\\', ''), 'InOut', 1, 'Byte', 'Asynchronous', 4096, 4096)
        $ipc = $null
        try {
            $null = $server.WaitForConnectionAsync()
            $ipc = Connect-JfMpv -IpcPath $path -Process ([System.Diagnostics.Process]::GetCurrentProcess())
            $ipc | Should -Not -BeNullOrEmpty
            Read-JfMpvLine -Ipc $ipc -TimeoutMs 50 | Should -BeNullOrEmpty
            $ipc.Closed | Should -BeFalse
            # A read is still pending now; sending must work anyway.
            Send-JfMpvCommand -Ipc $ipc -Command 'observe_property', 1, 'time-pos' | Should -BeTrue
            $reader = [System.IO.StreamReader]::new($server)
            $reader.ReadLine() | Should -BeExactly '{"command":["observe_property",1,"time-pos"]}'
            $bytes = [System.Text.Encoding]::UTF8.GetBytes("{`"a`":1}`n{`"b`":2}`n")
            $server.Write($bytes, 0, $bytes.Length)
            Read-JfMpvLine -Ipc $ipc -TimeoutMs 2000 | Should -BeExactly '{"a":1}'
            Read-JfMpvLine -Ipc $ipc -TimeoutMs 2000 | Should -BeExactly '{"b":2}'
            $server.Dispose()
            Read-JfMpvLine -Ipc $ipc -TimeoutMs 2000 | Should -BeNullOrEmpty
            $ipc.Closed | Should -BeTrue
            Send-JfMpvCommand -Ipc $ipc -Command 'quit' | Should -BeFalse
        }
        finally {
            $server.Dispose()
            if ($ipc) { $ipc.Stream.Dispose() }
        }
    }
}

Describe 'Reporting to Jellyfin' {
    BeforeEach {
        Initialize-TestState
        $script:Jf.UserId = 'u1'
        $script:Jf.Run = @{ ResumeMode = 'Ask'; NoSync = $false }
        $item = [pscustomobject]@{ Id = 'i1'; Type = 'Episode'; Name = 'Pilot'; SeasonId = 's1'; SeriesId = 'show1'; RunTimeTicks = 26216400000 }
        $playback = [pscustomobject]@{ Source = [pscustomobject]@{ Id = 'ms1'; RunTimeTicks = 26216400000 }; PlaySessionId = 'ps1'; PlayMethod = 'DirectPlay' }
        $session = Get-JfPlaySession -Item $item -Playback $playback -StartTicks 100
        $state = Get-JfPlayerState -StartTicks 100
        $script:sent = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-JfApi { $script:sent.Add([pscustomobject]@{ Method = $Method; Path = $Path; Body = $Body }) }
        Mock Show-JfWarning { }
        Mock Show-JfSuccess { }
        Mock Show-JfLine { }
    }

    It 'reports nothing until the video really plays, then start, interval and pause' {
        Sync-JfPlayback -Session $session -State $state
        $script:sent.Count | Should -Be 0

        $state.Started = $true
        $state.Position = 200
        Sync-JfPlayback -Session $session -State $state
        Sync-JfPlayback -Session $session -State $state   # not due yet
        $script:sent.Path | Should -Be @('/Sessions/Playing')
        $body = $script:sent[0].Body
        $body.ItemId, $body.MediaSourceId, $body.PlaySessionId, $body.PlayMethod | Should -Be @('i1', 'ms1', 'ps1', 'DirectPlay')
        $body.PositionTicks | Should -Be 100
        $body.CanSeek | Should -BeTrue

        $state.Paused = $true
        Sync-JfPlayback -Session $session -State $state   # pause changed: at once
        $script:sent[1].Path | Should -Be '/Sessions/Playing/Progress'
        $script:sent[1].Body.IsPaused | Should -BeTrue
        $script:sent[1].Body.PositionTicks | Should -Be 200

        $session.IntervalMs = 0
        Sync-JfPlayback -Session $session -State $state   # interval passed
        $script:sent.Count | Should -Be 3
    }

    It 'survives failing reports and warns only once' {
        Mock Invoke-JfApi { throw [JfException]::new('The server could not be reached.') }
        $state.Started = $true
        $session.IntervalMs = 0
        1..4 | ForEach-Object { Sync-JfPlayback -Session $session -State $state }
        Should -Invoke Invoke-JfApi -Times 4 -Exactly -ParameterFilter { $NoReauth }
        Should -Invoke Show-JfWarning -Times 1 -Exactly
    }

    It 'leaves marking as watched to the server when the stop report arrives' {
        Complete-JfPlayback -Session $session -End ([pscustomobject]@{ Ticks = 26216400000; Finished = $true; EndedEarly = $false })
        $script:sent.Path | Should -Be @('/Sessions/Playing/Stopped')
        $script:sent[0].Body.PositionTicks | Should -Be 26216400000
        $script:sent[0].Body.ContainsKey('IsPaused') | Should -BeFalse
    }

    It 'marks as watched itself only if the stop report fails at the end' {
        Mock Invoke-JfApi { throw [JfException]::new('The server had an error.') } -ParameterFilter { $Path -like '*/Stopped' }
        Complete-JfPlayback -Session $session -End ([pscustomobject]@{ Ticks = 5; Finished = $true; EndedEarly = $false })
        $script:sent.Path | Should -Be @('/UserPlayedItems/i1')
        Should -Invoke Show-JfWarning -Times 0 -Exactly
        $script:sent.Clear()
        Complete-JfPlayback -Session $session -End ([pscustomobject]@{ Ticks = 5; Finished = $false; EndedEarly = $false })
        $script:sent.Count | Should -Be 0
        Should -Invoke Show-JfWarning -Times 1 -Exactly
    }

    Context 'a whole playback' {
        BeforeEach {
            Mock Get-JfMpvPath { 'mpv' }
            Mock Get-JfMpvArgument { '--', 'https://jf.example.test/x' }
            Mock Get-JfSegment { }
            Mock Start-JfMpv { [System.Diagnostics.Process]::GetCurrentProcess() }
        }

        It 'sends the last position even when jf is interrupted' {
            Mock Watch-JfMpv {
                $State.Started = $true
                $State.Position = 7543400000
                $Session.Started = $true
                throw 'interrupted'
            }
            { Invoke-JfPlayer -Item $item -Playback $playback } | Should -Throw 'interrupted'
            $script:sent.Path | Should -Be @('/Sessions/Playing/Stopped')
            $script:sent[0].Body.PositionTicks | Should -Be 7543400000
        }

        It 'sends nothing with -NoSync' {
            $script:Jf.Run.NoSync = $true
            Mock Watch-JfMpv { $script:gotSession = $null -ne $Session; $State.Started = $true; throw 'done' }
            { Invoke-JfPlayer -Item $item -Playback $playback } | Should -Throw 'done'
            $script:gotSession | Should -BeFalse
            $script:sent.Count | Should -Be 0
        }

        It 'sends no stop report for a video that never started' {
            Mock Watch-JfMpv { throw 'failed to open' }
            { Invoke-JfPlayer -Item $item -Playback $playback -StartTicks 100 } | Should -Throw 'failed to open'
            $script:sent.Count | Should -Be 0
        }
    }

    It 'updates the episode, season and series in the open lists' {
        $lists = @{
            Episodes = @([pscustomobject]@{ Id = 'i1'; UserData = [pscustomobject]@{ Played = $false } }, [pscustomobject]@{ Id = 'i2'; UserData = [pscustomobject]@{ Played = $false } })
            Seasons  = @([pscustomobject]@{ Id = 's1' })
        }
        $script:Jf.Nav.Push(@{ Name = 'Main' })
        $script:Jf.Nav.Push(@{ Name = 'Seasons'; Items = $lists.Seasons })
        $script:Jf.Nav.Push(@{ Name = 'Episodes'; Items = $lists.Episodes })
        Mock Invoke-JfApi {
            $script:askedFor = $Query.ids
            [pscustomobject]@{ Items = @(
                    [pscustomobject]@{ Id = 'i1'; UserData = [pscustomobject]@{ Played = $true } }
                    [pscustomobject]@{ Id = 's1'; UserData = [pscustomobject]@{ UnplayedItemCount = 21 } }) }
        }
        Update-JfScreenItem -Item $item
        $script:askedFor | Should -Be @('i1', 's1', 'show1')
        $lists.Episodes[0].UserData.Played | Should -BeTrue
        $lists.Episodes[1].UserData.Played | Should -BeFalse
        $lists.Seasons[0].UserData.UnplayedItemCount | Should -Be 21
        Mock Invoke-JfApi { throw [JfException]::new('gone') }
        { Update-JfScreenItem -Item $item } | Should -Not -Throw
    }
}

Describe 'Episode order and ranges' {
    BeforeAll {
        function Get-TestEpisode {
            param([string]$Id, [object]$Season, [object]$Number, [hashtable]$More = @{})
            $data = @{ Id = $Id; Type = 'Episode'; Name = "Title $Id"; SeriesId = 'show'; SeriesName = 'Show'; SeasonId = "s$Season"; UserData = [pscustomobject]@{ Played = $false } }
            if ($null -ne $Season) { $data.ParentIndexNumber = $Season }
            if ($null -ne $Number) { $data.IndexNumber = $Number }
            foreach ($key in $More.Keys) { $data[$key] = $More[$key] }
            [pscustomobject]$data
        }
        $plain = @((Get-TestEpisode -Id 'a1' -Season 1 -Number 1), (Get-TestEpisode -Id 'a2' -Season 1 -Number 2), (Get-TestEpisode -Id 'b1' -Season 2 -Number 1), (Get-TestEpisode -Id 'b2' -Season 2 -Number 2))
        $inline = @((Get-TestEpisode -Id 'a1' -Season 1 -Number 1), (Get-TestEpisode -Id 'x1' -Season 0 -Number 1), (Get-TestEpisode -Id 'a2' -Season 1 -Number 2), (Get-TestEpisode -Id 'x2' -Season 0 -Number 2))
    }
    BeforeEach { Initialize-TestState }

    It 'finds the neighbours of <Id>: <Before> and <After>' -ForEach @(
        @{ Id = 'a1'; Before = ''; After = 'a2' }, @{ Id = 'a2'; Before = 'a1'; After = 'b1' }
        @{ Id = 'b1'; Before = 'a2'; After = 'b2' }, @{ Id = 'b2'; Before = 'b1'; After = '' }, @{ Id = 'gone'; Before = ''; After = '' }
    ) {
        $around = Get-JfNeighbour -Items $plain -Id $Id
        "$(Get-JfProp $around.Previous 'Id')" | Should -Be $Before
        "$(Get-JfProp $around.Next 'Id')" | Should -Be $After
    }

    It 'includes Specials only when shown and placed between episodes, or when watching one' {
        (Get-JfNeighbour -Items $inline -Id 'a1' -ShowSpecials $true).Next.Id | Should -Be 'x1'
        (Get-JfNeighbour -Items $inline -Id 'a1' -ShowSpecials $false).Next.Id | Should -Be 'a2'
        (Get-JfNeighbour -Items $inline -Id 'a2' -ShowSpecials $true).Next | Should -BeNullOrEmpty
        (Get-JfNeighbour -Items $inline -Id 'a2' -ShowSpecials $false).Previous.Id | Should -Be 'a1'
        (Get-JfNeighbour -Items $inline -Id 'x1' -ShowSpecials $false).Next.Id | Should -Be 'a2'
        (Get-JfNeighbour -Items @() -Id 'x1').Next | Should -BeNullOrEmpty
    }

    It 'puts seasons that only have a name in number order' {
        $named = @('10 - Water', '1 - Reverse', '2 - Whiskey' | ForEach-Object { Get-TestEpisode -Id "e$_" -Season $null -Number 1 -More @{ SeasonId = $_; SeasonName = $_ } })
        @(ConvertTo-JfEpisodeOrder $named).SeasonName | Should -Be @('1 - Reverse', '2 - Whiskey', '10 - Water')
        @(ConvertTo-JfEpisodeOrder $inline).Id | Should -Be @('a1', 'x1', 'a2', 'x2')
        @(ConvertTo-JfEpisodeOrder @()).Count | Should -Be 0
    }

    It 'selects <Text>: <Ids>' -ForEach @(
        @{ Text = '2'; Ids = @('e2') }, @{ Text = '2-4'; Ids = @('e2', 'e3') }, @{ Text = '4'; Ids = @('e3') }
        @{ Text = '5-'; Ids = @('e5', 'e6') }, @{ Text = '9'; Ids = @() }
    ) {
        $items = @((Get-TestEpisode -Id 'e1' -Season 1 -Number 1), (Get-TestEpisode -Id 'e2' -Season 1 -Number 2), (Get-TestEpisode -Id 'e3' -Season 1 -Number 3 -More @{ IndexNumberEnd = 4 }), (Get-TestEpisode -Id 'odd' -Season 1 -Number $null), (Get-TestEpisode -Id 'e5' -Season 1 -Number 5), (Get-TestEpisode -Id 'e6' -Season 1 -Number 6))
        @(Select-JfEpisodeRange -Items $items -Range (ConvertFrom-JfEpisodeRange $Text) | ForEach-Object Id) | Should -Be $Ids
    }

    Context '-Season and -Episode' {
        BeforeEach {
            Mock Show-JfStatus { }
            Mock Show-JfLine { }
            $series = [pscustomobject]@{ Id = 'show'; Type = 'Series'; Name = 'Show' }
            Mock Get-JfSeason { [pscustomobject]@{ Id = 's1'; Name = 'Season 1'; IndexNumber = 1 }; [pscustomobject]@{ Id = 's2'; Name = '2 - Second' }; [pscustomobject]@{ Id = 's3'; Name = 'Season 3'; IndexNumber = 3 } }
            Mock Get-JfEpisode { if ($SeasonId) { $plain | Where-Object SeasonId -EQ $SeasonId } else { $plain } }
        }

        It 'opens the season, also one that only has its number in the name' {
            $script:Jf.Run = @{ Season = 2; EpisodeRange = $null }
            $screen = Get-JfItemScreen $series
            $screen.Name | Should -Be 'Episodes'
            $screen.Season.Id | Should -Be 's2'
            # Only the first series that is opened gets the shortcut.
            (Get-JfItemScreen $series).Name | Should -Be 'Seasons'
        }

        It 'queues a range of a season' {
            $script:Jf.Run = @{ Season = 1; EpisodeRange = (ConvertFrom-JfEpisodeRange '1-2') }
            $screen = Get-JfItemScreen $series
            $screen.Name | Should -Be 'Play'
            $screen.Queue.Id | Should -Be @('a1', 'a2')
        }

        It 'asks for the season when the episode number is not unique, then plays it' {
            $script:Jf.Run = @{ Season = $null; EpisodeRange = (ConvertFrom-JfEpisodeRange '2') }
            $screen = Get-JfItemScreen $series
            $screen.Name | Should -Be 'Seasons'
            $screen.Items.Id | Should -Be @('s1', 's2')
            Mock Select-JfItem { [pscustomobject]@{ Key = ''; Index = 1; Items = @($Items[1]) } }
            (Show-JfSeasonScreen $screen).Queue.Id | Should -Be @('b2')
            (Show-JfSeasonScreen $screen).Name | Should -Be 'Episodes'
        }

        It 'explains a season or episode that does not exist' {
            $script:Jf.Run = @{ Season = 9; EpisodeRange = $null }
            { Get-JfItemScreen $series } | Should -Throw 'Show has no season 9. It has: 1, 2, 3.'
            $script:Jf.Run = @{ Season = 1; EpisodeRange = (ConvertFrom-JfEpisodeRange '7') }
            { Get-JfItemScreen $series } | Should -Throw 'Show, Season 1, has no episode 7. It has episodes 1 to 2.'
            $script:Jf.Run = @{ Season = 3; EpisodeRange = (ConvertFrom-JfEpisodeRange '7-') }
            { Get-JfItemScreen $series } | Should -Throw 'Show, Season 3, has no episode 7 or later.'
        }

        It 'ignores movies in the search' {
            $script:Jf.Run = @{ Season = 1; EpisodeRange = $null }
            Mock Get-JfSearchResult { [pscustomobject]@{ Id = 'm'; Type = 'Movie'; Name = 'Show the movie' }; $series }
            (Get-JfSearchScreen -Term 'show').Season.Id | Should -Be 's1'
        }
    }

    Context 'after playing' {
        BeforeEach {
            $script:Jf.Run = @{ ResumeMode = 'Never'; NoSync = $false }
            Mock Show-JfLine { }
            Mock Show-JfWarning { }
            Mock Update-JfScreenItem { }
            Mock Get-JfItem { $plain | Where-Object Id -EQ $Id }
            Mock Get-JfPlaybackInfo { [pscustomobject]@{ Source = [pscustomobject]@{ Id = 'ms' }; PlaySessionId = 'ps' } }
            Mock Get-JfEpisode { $plain }
            $script:finished = $true
            Mock Invoke-JfPlayer { [pscustomobject]@{ Played = $true; Finished = $script:finished; Ticks = 1 } }
            $script:choose = ''
            $script:menus = [System.Collections.Generic.List[object]]::new()
            Mock Select-JfItem {
                $script:menus.Add(@($Items.Text))
                for ($i = 0; $i -lt $Items.Count; $i++) { if ($script:choose -and $Items[$i].Text -like $script:choose) { return [pscustomobject]@{ Key = ''; Index = $i; Items = @($Items[$i]) } } }
            }
        }

        It 'offers next first, then replay and previous, and follows the choice' {
            $script:choose = 'Next:*'
            $screen = Get-JfPlayScreen -Item $plain[1]
            (Show-JfPlayScreen $screen).Stay | Should -BeTrue
            $dash = $script:Jf.Sym.Dash
            $script:menus[0] | Should -Be @("Next: S02E01 $dash Title b1", 'Replay', "Previous: S01E01 $dash Title a1", 'Pick episode', 'Search something else', 'Main menu', 'Quit')
            $screen.Queue.Id | Should -Be 'b1'
        }

        It 'replays from the start and quits' {
            $screen = Get-JfPlayScreen -Item $plain[3]
            $script:choose = 'Replay'
            (Show-JfPlayScreen $screen).Stay | Should -BeTrue
            $screen.FromStart | Should -BeTrue
            $script:menus[0][0] | Should -Be 'Replay'
            $script:choose = 'Quit'
            { Show-JfPlayScreen $screen } | Should -Throw -ExceptionType ([JfQuitException])
        }

        It 'has a shorter menu after a movie' {
            Mock Get-JfItem { [pscustomobject]@{ Id = 'm'; Type = 'Movie'; Name = 'Film' } }
            Show-JfPlayScreen (Get-JfPlayScreen -Item ([pscustomobject]@{ Id = 'm' })) | Should -BeNullOrEmpty
            $script:menus[0] | Should -Be @('Replay', 'Search something else', 'Main menu', 'Quit')
        }

        It 'plays a queue without menus in between, unless one is stopped early' {
            $screen = Get-JfPlayScreen -Item $plain[0..2]
            (Show-JfPlayScreen $screen).Stay | Should -BeTrue
            $script:menus.Count | Should -Be 0
            $script:finished = $false
            $script:choose = 'Continue with*'
            (Show-JfPlayScreen $screen).Stay | Should -BeTrue
            $screen.Position | Should -Be 2
            $script:choose = ''
            Show-JfPlayScreen $screen | Should -BeNullOrEmpty
            $script:menus.Count | Should -Be 2
            $script:menus[1][0] | Should -BeLike 'Next: S02E02*'
        }

        It 'plays the next episode by itself with AutoplayNext, only after a finished one' {
            $script:Jf.Config.AutoplayNext = $true
            Mock Show-JfCountdown { $true }
            $screen = Get-JfPlayScreen -Item $plain[0]
            (Show-JfPlayScreen $screen).Stay | Should -BeTrue
            $screen.Queue.Id | Should -Be 'a2'
            $script:menus.Count | Should -Be 0
            Mock Show-JfCountdown { $false }
            Show-JfPlayScreen $screen | Should -BeNullOrEmpty
            $script:menus.Count | Should -Be 1
            $script:finished = $false
            Show-JfPlayScreen $screen | Should -BeNullOrEmpty
            Should -Invoke Show-JfCountdown -Times 2 -Exactly
        }

        It 'asks if you are still watching after a number of episodes in a row' {
            $script:Jf.Config.AutoplayNext = $true
            $script:Jf.Config.StillWatchingAfter = 2
            Mock Show-JfCountdown { $true }
            $screen = Get-JfPlayScreen -Item $plain[0]
            (Show-JfPlayScreen $screen).Stay | Should -BeTrue
            $screen.InRow | Should -Be 1
            $script:choose = 'Next:*'
            (Show-JfPlayScreen $screen).Stay | Should -BeTrue
            Should -Invoke Show-JfCountdown -Times 1 -Exactly
            Should -Invoke Show-JfLine -Times 1 -Exactly -ParameterFilter { $Text -like 'Are you still watching?*' }
            $screen.InRow | Should -Be 0   # an answer starts the count again
        }

        It 'counts down, and stops when a key is pressed' {
            Mock Wait-JfKey { }
            Show-JfCountdown -Seconds 3 6>$null | Should -BeTrue
            Should -Invoke Wait-JfKey -Times 3 -Exactly
            Mock Wait-JfKey { [ConsoleKeyInfo]::new('x', 'X', $false, $false, $false) }
            Show-JfCountdown -Seconds 3 6>$null | Should -BeFalse
        }

        It 'Pick episode opens the lists at the episode just played, wherever it was started from' {
            Mock Get-JfSeason { [pscustomobject]@{ Id = 's1'; IndexNumber = 1 }; [pscustomobject]@{ Id = 's2'; IndexNumber = 2 } }
            Mock Get-JfEpisode { if ($SeasonId) { $plain | Where-Object SeasonId -EQ $SeasonId } else { $plain } }
            $script:Jf.Nav.Push(@{ Name = 'Main' })
            $script:Jf.Nav.Push(@{ Name = 'Feed'; Kind = 'NextUp' })
            $screen = Get-JfPlayScreen -Item $plain[3]
            $script:Jf.Nav.Push($screen)
            $script:choose = 'Pick episode'
            $path = (Show-JfPlayScreen $screen).Reset
            $path.Name | Should -Be @('Main', 'Feed', 'Seasons', 'Episodes')
            $path[2].Index | Should -Be 1
            $path[3].Index | Should -Be 1
            $path[3].Items.Id | Should -Be @('b1', 'b2')
        }

        It 'replaces the whole stack when a screen asks for it' {
            $script:visited = [System.Collections.Generic.List[string]]::new()
            Mock Invoke-JfScreen {
                $script:visited.Add($Screen.Name)
                if ($Screen.Name -eq 'Play') { return @{ Reset = @(@{ Name = 'Main' }, @{ Name = 'Search' }) } }
            }
            Invoke-JfNavigation -Start @{ Name = 'Play' }
            $script:visited | Should -Be @('Play', 'Search', 'Main')
        }
    }

    Context 'ctrl-w' {
        BeforeEach {
            $script:Jf.Run = @{ NoSync = $false }
            $script:sent = [System.Collections.Generic.List[string]]::new()
            Mock Invoke-JfApi { $script:sent.Add("$Method $Path") }
            Mock Update-JfScreenItem { }
            Mock Show-JfWarning { }
            $seen = Get-TestEpisode -Id 'seen' -Season 1 -Number 1 -More @{ UserData = [pscustomobject]@{ Played = $true } }
            $new = Get-TestEpisode -Id 'new' -Season 1 -Number 2
        }

        It 'marks what is unwatched, or unmarks when everything is watched' {
            Switch-JfWatched -Item $new
            Switch-JfWatched -Item $seen
            Switch-JfWatched -Item $seen, $new
            $script:sent | Should -Be @('POST /UserPlayedItems/new', 'DELETE /UserPlayedItems/seen', 'POST /UserPlayedItems/new')
        }

        It 'changes nothing with -NoSync' {
            $script:Jf.Run.NoSync = $true
            Switch-JfWatched -Item $new
            $script:sent.Count | Should -Be 0
            Should -Invoke Show-JfWarning -Times 1 -Exactly
        }

        It 'keeps the list open at the same place' {
            Mock Select-JfItem { [pscustomobject]@{ Key = 'ctrl-w'; Index = 1; Items = @($Items[1]) } }
            $screen = @{ Name = 'Episodes'; Series = [pscustomobject]@{ Id = 'show'; Name = 'Show' }; Season = $null; Items = @($seen, $new); Index = 0 }
            (Show-JfEpisodeScreen $screen).Stay | Should -BeTrue
            $screen.Index | Should -Be 1
            $script:sent | Should -Be @('POST /UserPlayedItems/new')
        }

        It 'asks before marking a whole series, and never unmarks one' {
            Mock Select-JfItem { [pscustomobject]@{ Key = 'ctrl-w'; Index = 0; Items = @($Items[0]) } }
            $script:answer = $false
            Mock Confirm-JfChoice { $script:answer }
            $screen = @{ Name = 'Items'; Title = 'Shows'; Index = 0; Items = @([pscustomobject]@{ Id = 'show'; Type = 'Series'; Name = 'Show'; UserData = [pscustomobject]@{ Played = $false; UnplayedItemCount = 22 } }) }
            (Show-JfItemScreen $screen).Stay | Should -BeTrue
            $script:sent.Count | Should -Be 0
            $script:answer = $true
            $null = Show-JfItemScreen $screen
            $script:sent | Should -Be @('POST /UserPlayedItems/show')
            $screen.Items[0].UserData.Played = $true
            $null = Show-JfItemScreen $screen
            $script:sent.Count | Should -Be 1
            Should -Invoke Confirm-JfChoice -Times 2 -Exactly -ParameterFilter { $DefaultNo -and $Yes -like '*22 unwatched episodes*' }
        }
    }

    Context 'home lists' {
        BeforeEach {
            $script:Jf.Run = @{ Season = $null; EpisodeRange = $null }
            Mock Show-JfStatus { }
            Mock Show-JfWarning { }
        }

        It 'counts new episodes, not seasons, for a series in Recently added' {
            Mock Invoke-JfApi { [pscustomobject]@{ Id = 'show'; Type = 'Series'; Name = 'Show'; ChildCount = 3 }; [pscustomobject]@{ Id = 'm'; Type = 'Movie'; Name = 'Film' } }
            $list = @(Get-JfFeed -Kind Latest)
            $list.Count | Should -Be 2
            Format-JfItemLabel $list[0] | Should -BeLike '*3 new episodes*'
            Format-JfItemLabel $list[0] | Should -Not -BeLike '*season*'
            Should -Invoke Invoke-JfApi -Times 1 -Exactly -ParameterFilter { $Path -eq '/Items/Latest' -and "$($Query.includeItemTypes)" -eq 'Movie Episode' }
        }

        It 'resumes something that is being watched again from Continue watching' {
            $script:Jf.Run.ResumeMode = 'Always'
            $again = [pscustomobject]@{ Id = 'm'; Type = 'Movie'; Name = 'Film'; RunTimeTicks = 1000; UserData = [pscustomobject]@{ Played = $true; PlaybackPositionTicks = 500 } }
            Mock Invoke-JfApi { [pscustomobject]@{ Items = @($again.PSObject.Copy()) } }
            Mock Get-JfItem { $again.PSObject.Copy() }
            Mock Get-JfPlaybackInfo { [pscustomobject]@{ Source = $null; PlaySessionId = '' } }
            Mock Invoke-JfPlayer { $script:from = $StartTicks; [pscustomobject]@{ Played = $false; Finished = $false; Ticks = 0 } }
            $item = @(Get-JfFeed -Kind Continue)[0]
            Format-JfItemLabel $item -WithSeries | Should -BeLike '*50%*'
            $null = Show-JfPlayScreen (Get-JfPlayScreen -Item $item)
            $script:from | Should -Be 500
            # Everywhere else, a watched item simply plays from the start.
            $null = Show-JfPlayScreen (Get-JfPlayScreen -Item $again)
            $script:from | Should -Be 0
        }

        It 'explains an empty <Kind> list and goes back' -ForEach @(@{ Kind = 'Continue' }, @{ Kind = 'NextUp' }, @{ Kind = 'Latest' }) {
            Mock Invoke-JfApi { if ($Path -ne '/Items/Latest') { [pscustomobject]@{ Items = @() } } }
            Show-JfFeedScreen @{ Name = 'Feed'; Kind = $Kind } | Should -BeNullOrEmpty
            Should -Invoke Show-JfWarning -Times 1 -Exactly
        }

        It 'plays an episode directly and stays on it when the list changes' {
            Mock Get-JfFeed { $plain }
            $script:at = -1
            Mock Select-JfItem { $script:at = $StartIndex; [pscustomobject]@{ Key = ''; Index = 2; Items = @($Items[2]) } }
            $screen = @{ Name = 'Feed'; Kind = 'Continue' }
            $next = Show-JfFeedScreen $screen
            $next.Name | Should -Be 'Play'
            $next.Queue.Id | Should -Be 'b1'
            Mock Get-JfFeed { $plain[2], $plain[0], $plain[1] }
            $null = Show-JfFeedScreen $screen
            $script:at | Should -Be 0
        }

        It 'starts with <Kind> from the command line' -ForEach @(@{ Kind = 'Continue' }, @{ Kind = 'NextUp' }, @{ Kind = 'Latest' }) {
            $script:Jf.Run = @{ Download = $false; Quality = 'original'; Browse = $false; Query = ''; Continue = $false; NextUp = $false; Latest = $false }
            $script:Jf.Run[$Kind] = $true
            (Get-JfFirstScreen).Kind | Should -Be $Kind
        }
    }
}

Describe 'Quality' {
    BeforeEach { Initialize-TestState }

    It 'reads <Text> as <Bits> bits per second' -ForEach @(
        @{ Text = 'original'; Bits = 0 }, @{ Text = '4M'; Bits = 4000000 }, @{ Text = '1500k'; Bits = 1500000 }
        @{ Text = '2.5m'; Bits = 2500000 }, @{ Text = '3000000'; Bits = 3000000 }
    ) {
        $before = [cultureinfo]::CurrentCulture
        try {
            [cultureinfo]::CurrentCulture = [cultureinfo]::GetCultureInfo('hu-HU')
            ConvertFrom-JfQuality $Text | Should -Be $Bits
        }
        finally { [cultureinfo]::CurrentCulture = $before }
    }

    It 'explains <Text>' -ForEach @(@{ Text = '4'; Hint = '*Did you mean 4M?' }, @{ Text = 'high'; Hint = 'Invalid -Quality*' }) {
        { ConvertFrom-JfQuality $Text } | Should -Throw $Hint
    }

    It 'shows <Bits> as <Text>' -ForEach @(@{ Bits = 4000000; Text = '4 Mbit/s' }, @{ Bits = 1500000; Text = '1.5 Mbit/s' }, @{ Bits = 900000; Text = '900 kbit/s' }) {
        Format-JfBitrate $Bits | Should -BeExactly $Text
    }

    It 'removes the token from <Url>' -ForEach @(
        @{ Url = '/a.m3u8?ApiKey=abc'; Clean = '/a.m3u8' }, @{ Url = '/a.m3u8?x=1&ApiKey=abc&y=2'; Clean = '/a.m3u8?x=1&y=2' }
        @{ Url = '/a.m3u8?api_key=abc&y=2'; Clean = '/a.m3u8?y=2' }, @{ Url = '/a.m3u8?y=2&ApiKey=abc'; Clean = '/a.m3u8?y=2' }, @{ Url = '/a'; Clean = '/a' }
    ) { Remove-JfUrlToken $Url | Should -BeExactly $Clean }

    Context 'a converted stream' {
        BeforeEach {
            $script:Jf.Run = @{ Bitrate = 2000000 }
            $item = [pscustomobject]@{ Id = 'i1'; Type = 'Movie'; Name = 'Film' }
            $script:source = [pscustomobject]@{
                Id = 'ms1'; DefaultAudioStreamIndex = 1; DefaultSubtitleStreamIndex = 4
                TranscodingUrl = '/videos/i1/master.m3u8?MediaSourceId=ms1&ApiKey=aaaabbbbccccddddeeeeffff00001111&VideoCodec=h264'
                MediaStreams = @(
                    [pscustomobject]@{ Type = 'Audio'; Index = 1; Language = 'hun' }, [pscustomobject]@{ Type = 'Audio'; Index = 2; Language = 'jpn' }
                    [pscustomobject]@{ Type = 'Subtitle'; Index = 3; Language = 'hun'; Codec = 'subrip'; IsTextSubtitleStream = $true; DeliveryMethod = 'External'; DeliveryUrl = '/Videos/i1/ms1/Subtitles/3/0/Stream.srt?ApiKey=aaaabbbbccccddddeeeeffff00001111' }
                    [pscustomobject]@{ Type = 'Subtitle'; Index = 4; Language = 'eng'; Codec = 'subrip'; IsTextSubtitleStream = $true; DeliveryMethod = 'External'; DeliveryUrl = '/Videos/i1/ms1/Subtitles/4/0/Stream.srt' }
                    [pscustomobject]@{ Type = 'Subtitle'; Index = 5; Language = 'ger'; Codec = 'PGSSUB'; IsTextSubtitleStream = $false; DeliveryMethod = 'Encode' }
                )
            }
            $script:bodies = [System.Collections.Generic.List[object]]::new()
            Mock Invoke-JfApi { $script:bodies.Add($Body); [pscustomobject]@{ PlaySessionId = 'ps2'; MediaSources = @($script:source) } }
        }

        It 'asks for the bitrate and keeps the token out of every address' {
            $playback = Get-JfPlaybackInfo -Item $item
            $playback.PlayMethod | Should -Be 'Transcode'
            $playback.PlaySessionId | Should -Be 'ps2'
            $playback.Url | Should -BeExactly 'https://jf.example.test/jellyfin/videos/i1/master.m3u8?MediaSourceId=ms1&VideoCodec=h264'
            "$($playback.Subtitles)" | Should -Not -Match $script:Jf.Token
            $script:bodies[1].MaxStreamingBitrate | Should -Be 2000000
            $script:bodies[1].EnableDirectPlay | Should -BeFalse
            (Get-JfPlaySession -Item $item -Playback $playback).PlayMethod | Should -Be 'Transcode'
        }

        It 'with audio "<Audio>" and subtitles "<Subs>" uses audio <Stream>, burns in <Burn>, shows <Sid>' -ForEach @(
            @{ Audio = ''; Subs = ''; Stream = 1; Burn = -1; Sid = '--sid=2' }        # what the server suggests
            @{ Audio = 'jpn,hun'; Subs = 'hu'; Stream = 2; Burn = -1; Sid = '--sid=1' }
            @{ Audio = 'fre'; Subs = 'fre'; Stream = 1; Burn = -1; Sid = '--sid=no' }
            @{ Audio = 'jpn'; Subs = 'ger'; Stream = 2; Burn = 5; Sid = '--sid=no' }   # a picture subtitle
        ) {
            $script:Jf.Config.AudioLanguages = $Audio
            $script:Jf.Config.SubtitleLanguages = $Subs
            $playback = Get-JfPlaybackInfo -Item $item
            $script:bodies[1].AudioStreamIndex | Should -Be $Stream
            $script:bodies[1].SubtitleStreamIndex | Should -Be $Burn
            $playback.Subtitles[-1] | Should -BeExactly $Sid
            @($playback.Subtitles -like '--sub-files-append=*').Count | Should -Be 2
        }

        It 'explains when the server will not convert' {
            $script:source.TranscodingUrl = $null
            { Get-JfPlaybackInfo -Item $item } | Should -Throw '*may not be allowed to transcode*'
        }

        It 'plays the original without -Quality' {
            $script:Jf.Run.Bitrate = 0
            $playback = Get-JfPlaybackInfo -Item $item
            $playback.PlayMethod | Should -Be 'DirectPlay'
            $playback.Url | Should -BeLike '*/Videos/i1/stream?static=true*'
            $script:bodies.Count | Should -Be 1
        }
    }
}

Describe 'Downloads' {
    BeforeAll {
        # A tiny web server on this machine: answers each request by its item id.
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $port = $listener.LocalEndpoint.Port
        $server = Start-ThreadJob -ScriptBlock {
            $listener = $using:listener
            while ($true) {
                try { $client = $listener.AcceptTcpClient() } catch { return }
                $stream = $client.GetStream()
                $reader = [System.IO.StreamReader]::new($stream)
                $first = $reader.ReadLine()
                $auth = ''
                while ($line = $reader.ReadLine()) { if ($line -like 'Authorization:*') { $auth = $line } }
                $id = $first.Split('/')[2]
                $data = [byte[]]::new(3000000)
                $code = switch ($id) { 'forbidden' { '403 Forbidden' } 'gone' { '404 Not Found' } default { '200 OK' } }
                if ($auth -notlike '*Token="*') { $code = '401 Unauthorized' }
                if ($code -notlike '200*') { $data = [byte[]]::new(0) }
                $head = "HTTP/1.1 $code`r`nContent-Length: $($data.Length)`r`nConnection: close`r`nContent-Disposition: attachment; filename=`"some.file.MKV`"`r`n`r`n"
                $bytes = [System.Text.Encoding]::ASCII.GetBytes($head)
                try {
                    $stream.Write($bytes, 0, $bytes.Length)
                    $send = if ($id -in 'broken', 'slow') { 1000000 } else { $data.Length }
                    $stream.Write($data, 0, $send)
                    if ($id -eq 'slow') { Start-Sleep -Seconds 2 }
                }
                catch { $null = $_ }
                $client.Dispose()
            }
        }
        function Get-TestDownload {
            param([string]$Id, [string]$Name = $Id)
            [pscustomobject]@{ Id = $Id; Type = 'Movie'; Name = $Name; ProductionYear = 2020 }
        }
    }
    AfterAll {
        $listener.Stop()
        $server | Remove-Job -Force
    }
    BeforeEach {
        Initialize-TestState
        $script:Jf.ServerUrl = "http://127.0.0.1:$port"
        $script:Jf.Config.DownloadDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:Jf.Run = @{}
        $movies = Join-Path $script:Jf.Config.DownloadDir 'Movies'
        Mock Get-JfItem { Get-TestDownload $Id }
        Mock Show-JfProgress { }
        Mock Show-JfWarning { $script:warnings.Add($Text) }
        $script:warnings = [System.Collections.Generic.List[string]]::new()
        $script:lines = [System.Collections.Generic.List[string]]::new()
        Mock Show-JfLine { $script:lines.Add($Text) }
        Mock Show-JfSuccess { $script:lines.Add($Text) }
        Mock Show-JfStatus { }
    }

    It 'saves files under their real name, and skips them the second time' {
        Invoke-JfDownload -Items (Get-TestDownload 'a'), (Get-TestDownload 'b') | Should -Be 0
        (Get-ChildItem -LiteralPath $movies).Name | Should -Be @('a (2020).mkv', 'b (2020).mkv')
        (Get-Item -LiteralPath (Join-Path $movies 'a (2020).mkv')).Length | Should -Be 3000000
        $script:lines | Should -Contain '2 files downloaded (6 MB).'
        $written = (Get-Item -LiteralPath (Join-Path $movies 'a (2020).mkv')).LastWriteTimeUtc
        Invoke-JfDownload -Items (Get-TestDownload 'a'), (Get-TestDownload 'c') | Should -Be 0
        $script:lines | Should -Contain '1 file downloaded (3 MB), 1 already there.'
        (Get-Item -LiteralPath (Join-Path $movies 'a (2020).mkv')).LastWriteTimeUtc | Should -Be $written
        Invoke-JfDownload -Items (Get-TestDownload 'a') | Should -Be 0
        $script:lines | Should -Contain '1 already there.'
    }

    It 'replaces a file of the wrong size' {
        $null = New-Item -ItemType Directory -Path $movies -Force
        Set-Content -LiteralPath (Join-Path $movies 'a (2020).mkv') -Value 'half'
        Invoke-JfDownload -Items (Get-TestDownload 'a') | Should -Be 0
        (Get-Item -LiteralPath (Join-Path $movies 'a (2020).mkv')).Length | Should -Be 3000000
    }

    It 'leaves nothing behind when the connection breaks, and goes on with the next' {
        Invoke-JfDownload -Items (Get-TestDownload 'broken'), (Get-TestDownload 'gone'), (Get-TestDownload 'b') | Should -Be 2
        (Get-ChildItem -LiteralPath $movies).Name | Should -Be @('b (2020).mkv')
        $script:warnings[0] | Should -BeLike '*connection was lost*'
        $script:warnings[1] | Should -BeLike '*Not found (404)*'
    }

    It 'explains a missing permission once and stops' {
        Invoke-JfDownload -Items (Get-TestDownload 'forbidden'), (Get-TestDownload 'a') | Should -Be 2
        $script:warnings.Count | Should -Be 1
        $script:warnings[0] | Should -BeLike '*Allow media downloads*'
        Test-Path -LiteralPath $movies | Should -BeFalse
    }

    It 'stops at Ctrl+C and removes the unfinished file' {
        Mock Test-JfStopKey { $true }
        Invoke-JfDownload -Items (Get-TestDownload 'slow'), (Get-TestDownload 'a') | Should -Be 0
        @(Get-ChildItem -LiteralPath $movies -ErrorAction SilentlyContinue).Count | Should -Be 0
        $script:lines[-1] | Should -BeLike '*the rest was cancelled.'
    }

    It 'blames the folder, not the connection, when it cannot write there' {
        $null = New-Item -ItemType Directory -Path (Join-Path $movies 'a (2020).mkv.part') -Force
        Invoke-JfDownload -Items (Get-TestDownload 'a') | Should -Be 1
        $script:warnings[0] | Should -BeLike '*Cannot write to*'
        $script:Jf.Config.DownloadDir = Join-Path $TestDrive 'a-file'
        Set-Content -LiteralPath $script:Jf.Config.DownloadDir -Value 'x'
        Invoke-JfDownload -Items (Get-TestDownload 'b') | Should -Be 1
        $script:warnings[1] | Should -BeLike '*Cannot write to*'
    }

    It 'gives up when nothing arrives' {
        $cancel = [System.Threading.CancellationTokenSource]::new()
        $task = [System.Threading.Tasks.Task]::Delay(20000, $cancel.Token)
        { Wait-JfTransfer -Task $task -Cancel $cancel -StallSeconds 1 } | Should -Throw '*sent nothing for 1 seconds*'
        $task.IsCanceled | Should -BeTrue
    }

    It 'refuses a file that does not fit' {
        { Test-JfFreeSpace -Folder $TestDrive -Bytes ([long]::MaxValue) } | Should -Throw 'Not enough space*'
        { Test-JfFreeSpace -Folder $TestDrive -Bytes 1 } | Should -Not -Throw
    }

    It 'makes <Text> safe as <Name>' -ForEach @(
        @{ Text = 'Born Again: Part 1/2?'; Name = 'Born Again Part 12' }, @{ Text = 'The End...'; Name = 'The End' }, @{ Text = '..'; Name = 'Untitled' }
        @{ Text = 'con'; Name = '_con' }, @{ Text = '..\..\evil'; Name = '....evil' }, @{ Text = ' a   b '; Name = 'a b' }, @{ Text = 'Concert'; Name = 'Concert' }
    ) { ConvertTo-JfFileName $Text | Should -BeExactly $Name }

    It 'files <Case> under <Path>' -ForEach @(
        @{ Case = 'an episode'; Path = 'Show A/Season 01/S01E03 - Pilot'; Item = @{ Type = 'Episode'; SeriesName = 'Show: A'; ParentIndexNumber = 1; IndexNumber = 3; Name = 'Pilot' } }
        @{ Case = 'a special'; Path = 'Show/Specials/S00E01 - Extra'; Item = @{ Type = 'Episode'; SeriesName = 'Show'; ParentIndexNumber = 0; IndexNumber = 1; Name = 'Extra' } }
        @{ Case = 'a named season'; Path = 'Show/13 - Arc/E443 - Start'; Item = @{ Type = 'Episode'; SeriesName = 'Show'; SeasonName = '13 - Arc'; IndexNumber = 443; Name = 'Start' } }
        @{ Case = 'an unknown number'; Path = 'Show/Season 02/Odd'; Item = @{ Type = 'Episode'; SeriesName = 'Show'; ParentIndexNumber = 2; Name = 'Odd' } }
        @{ Case = 'a movie'; Path = 'Movies/Film (2019)'; Item = @{ Type = 'Movie'; Name = 'Film'; ProductionYear = 2019 } }
        @{ Case = 'a movie without a year'; Path = 'Movies/Film'; Item = @{ Type = 'Movie'; Name = 'Film' } }
    ) {
        $expected = [System.IO.Path]::Combine([string[]](@($script:Jf.Config.DownloadDir) + $Path.Split('/')))
        Get-JfDownloadPath ([pscustomobject]$Item) | Should -BeExactly $expected
    }

    It 'expands ~ in the download folder' {
        $script:Jf.Config.DownloadDir = '~/Videos/jf-cli'
        Get-JfDownloadFolder | Should -BeExactly ([System.IO.Path]::Combine($HOME, 'Videos', 'jf-cli'))
    }

    It 'falls back to the container for the extension' {
        Get-JfDownloadExtension -Disposition $null -Container 'mov,mp4,m4a' | Should -Be 'mp4'
        Get-JfDownloadExtension -Disposition $null -Container 'avi' | Should -Be 'avi'
        Get-JfDownloadExtension -Disposition ([pscustomobject]@{ FileName = '"no extension"' }) -Container '' | Should -Be 'mkv'
    }

    It 'downloads instead of playing with -Download, and with ctrl-d' {
        $script:Jf.Run = @{ Download = $true }
        (Get-JfPlayScreen -Item (Get-TestDownload 'a')).Name | Should -Be 'Download'
        $script:Jf.Run = @{ Download = $false }
        Mock Select-JfItem { [pscustomobject]@{ Key = 'ctrl-d'; Index = 0; Items = @($Items) } }
        $episodes = @{ Name = 'Episodes'; Series = [pscustomobject]@{ Id = 's'; Name = 'Show' }; Season = $null; Index = 0; Items = @((Get-TestDownload 'a'), (Get-TestDownload 'b')) }
        (Show-JfEpisodeScreen $episodes).Queue.Id | Should -Be @('a', 'b')
        (Show-JfItemScreen @{ Name = 'Items'; Title = 'x'; Index = 0; Items = @((Get-TestDownload 'a')) }).Name | Should -Be 'Download'
        (Show-JfItemScreen @{ Name = 'Items'; Title = 'x'; Index = 0; Items = @([pscustomobject]@{ Id = 's'; Type = 'Series'; Name = 'Show' }) }).Stay | Should -BeTrue
    }

    It 'fails the run when a direct download failed' {
        Mock Invoke-JfDownload { 2 }
        $script:Jf.Nav.Push(@{ Name = 'Download' })
        { Show-JfDownloadScreen @{ Queue = @(1, 2) } } | Should -Throw '2 downloads failed.'
        $script:Jf.Nav.Push(@{ Name = 'Download' })
        Show-JfDownloadScreen @{ Queue = @(1, 2) } | Should -BeNullOrEmpty
    }
}

Describe 'Settings' {
    BeforeEach {
        Initialize-TestState
        $script:Jf.Run = @{ ResumeMode = 'Ask' }
        $script:Jf.ConfigPath = Join-Path $TestDrive ("settings-{0}.json" -f [guid]::NewGuid().ToString('N'))
        Mock Show-JfLine { }
        Mock Show-JfWarning { }
        $script:answers = [System.Collections.Generic.Queue[string]]::new()
        Mock Read-Host { $script:answers.Dequeue() }
        $script:pickKey = ''
        Mock Select-JfItem {
            $list = @($Items)
            for ($i = 0; $i -lt $list.Count; $i++) { if ((Get-JfProp $list[$i] 'Key') -eq $script:pickKey) { return [pscustomobject]@{ Key = ''; Index = $i; Items = @($list[$i]) } } }
        } -ParameterFilter { $Prompt -eq 'Settings' }
        function Get-TestSetting { param([string]$Key) Get-JfSettingList | Where-Object Key -EQ $Key }
    }

    It 'offers every preference of the config' {
        $internal = 'ServerUrl', 'UserId', 'UserName', 'DeviceId', 'AccessToken', 'TokenProtection', 'Volume'
        $expected = @((Get-JfDefaultConfig).Keys | Where-Object { $_ -notin $internal } | Sort-Object)
        @((Get-JfSettingList).Key | Where-Object { $_ } | Sort-Object) | Should -Be $expected
        foreach ($setting in Get-JfSettingList) {
            Format-JfSetting $setting | Should -Not -BeNullOrEmpty
            if ($setting.Key) { Get-JfSettingText $setting | Should -Not -BeNullOrEmpty -Because $setting.Text }
            # The explanations have their own column in the desktop interface.
            $setting.Help.Length | Should -BeIn (1..56) -Because $setting.Text
        }
        (Get-JfSettingList)[-1].Kind | Should -Be 'SignOut'
        (Get-JfSettingList -For Lists).Key | Should -Not -Contain 'AccentColor'
        (Get-JfSettingList -For Desktop).Key | Should -Not -Contain 'FzfExtraArgs'
    }

    It 'switches to the desktop interface at once, but not where it cannot work' {
        $script:pickKey = 'Interface'
        $script:Jf.Run.Query = 'old search'
        Mock Select-JfItem { [pscustomobject]@{ Key = ''; Index = 1; Items = @($Items[1]) } } -ParameterFilter { $Prompt -eq 'Interface' }
        Mock Get-JfDesktopProblem { 'No pictures here.' }
        (Show-JfSettingScreen @{ Name = 'Settings' }).Stay | Should -BeTrue
        $script:Jf.Config.Interface | Should -Be 'Lists'
        Should -Invoke Show-JfWarning -Times 1 -Exactly
        Mock Get-JfDesktopProblem { '' }
        { Show-JfSettingScreen @{ Name = 'Settings' } } | Should -Throw -ExceptionType ([JfQuitException])
        $script:Jf.NextInterface | Should -Be 'Desktop'
        $script:Jf.Run.Query | Should -Be ''
        (Read-JfConfig -Path $script:Jf.ConfigPath).Interface | Should -Be 'Desktop'
    }

    It 'applies a new quality to this run' {
        $script:Jf.Run.Bitrate = 0L
        Save-JfSetting -Key 'Quality' -Value '4M'
        $script:Jf.Run.Bitrate | Should -Be 4000000
    }

    It 'flips a switch, applies it at once and saves it' {
        $script:pickKey = 'AsciiOnly'
        (Show-JfSettingScreen @{ Name = 'Settings' }).Stay | Should -BeTrue
        $script:Jf.Sym.Check | Should -Be '+'
        (Read-JfConfig -Path $script:Jf.ConfigPath).AsciiOnly | Should -BeTrue
        $null = Show-JfSettingScreen @{ Name = 'Settings' }
        (Read-JfConfig -Path $script:Jf.ConfigPath).AsciiOnly | Should -BeFalse
    }

    It 'changes the resume mode for this run too' {
        $script:pickKey = 'ResumeMode'
        Mock Select-JfItem { [pscustomobject]@{ Key = ''; Index = 1; Items = @($Items[1]) } } -ParameterFilter { $Prompt -eq 'Resume partly watched' }
        $null = Show-JfSettingScreen @{ Name = 'Settings' }
        $script:Jf.Run.ResumeMode | Should -Be 'Always'
        (Read-JfConfig -Path $script:Jf.ConfigPath).ResumeMode | Should -Be 'Always'
    }

    It 'asks again until <Key> is valid: <Good>' -ForEach @(
        @{ Key = 'SyncIntervalSeconds'; Bad = '0', '99', 'x'; Good = '15'; Value = 15 }
        @{ Key = 'AutoplayCountdownSeconds'; Bad = '-1', '61'; Good = '0'; Value = 0 }
        @{ Key = 'SubtitleSize'; Bad = '20', '400'; Good = '110%'; Value = 110 }
        @{ Key = 'StillWatchingAfter'; Bad = @('51'); Good = '3'; Value = 3 }
        @{ Key = 'SubtitleLanguages'; Bad = 'hungarian', 'hun;eng'; Good = 'hun, en, pt-BR'; Value = 'hun,en,pt-BR' }
        @{ Key = 'MpvPath'; Bad = @('C:\no\such\mpv.exe'); Good = [Environment]::ProcessPath; Value = [Environment]::ProcessPath }
        @{ Key = 'DownloadDir'; Bad = @(); Good = 'D:\Films'; Value = 'D:\Films' }
    ) {
        foreach ($answer in @($Bad) + $Good) { $script:answers.Enqueue($answer) }
        $script:pickKey = $Key
        $null = Show-JfSettingScreen @{ Name = 'Settings' }
        $script:answers.Count | Should -Be 0
        (Read-JfConfig -Path $script:Jf.ConfigPath)[$Key] | Should -BeExactly $Value
        Should -Invoke Show-JfWarning -Times $Bad.Count -Exactly
    }

    It 'keeps a value on an empty answer and restores the default on -' {
        $script:Jf.Config.SyncIntervalSeconds = 30
        $script:answers.Enqueue('')
        Read-JfSetting (Get-TestSetting 'SyncIntervalSeconds') | Should -BeNullOrEmpty
        $script:answers.Enqueue('-')
        (Read-JfSetting (Get-TestSetting 'SyncIntervalSeconds')).Value | Should -Be 10
    }

    It 'reads lists of options, one per line' {
        foreach ($answer in '--fs', '--title=a b', '') { $script:answers.Enqueue($answer) }
        $new = Read-JfSetting (Get-TestSetting 'MpvExtraArgs')
        $new.Value | Should -Be @('--fs', '--title=a b')
        Save-JfSetting -Key 'MpvExtraArgs' -Value $new.Value
        (Read-JfConfig -Path $script:Jf.ConfigPath).MpvExtraArgs | Should -Be @('--fs', '--title=a b')
        $script:answers.Enqueue('-')
        $new = Read-JfSetting (Get-TestSetting 'MpvExtraArgs')
        Save-JfSetting -Key 'MpvExtraArgs' -Value $new.Value
        @((Read-JfConfig -Path $script:Jf.ConfigPath).MpvExtraArgs).Count | Should -Be 0
        $script:answers.Enqueue('')
        Read-JfSetting (Get-TestSetting 'MpvExtraArgs') | Should -BeNullOrEmpty
    }

    It 'does not save fzf options that fzf rejects' {
        $script:Jf.FzfPath = Find-JfTool -Name fzf
        if (-not $script:Jf.FzfPath) { Set-ItResult -Skipped -Because 'fzf is not installed'; return }
        foreach ($answer in '--no-such-option', '') { $script:answers.Enqueue($answer) }
        Read-JfSetting (Get-TestSetting 'FzfExtraArgs') | Should -BeNullOrEmpty
        Should -Invoke Show-JfWarning -Times 1 -Exactly
        foreach ($answer in '--color=light', '') { $script:answers.Enqueue($answer) }
        (Read-JfSetting (Get-TestSetting 'FzfExtraArgs')).Value | Should -Be @('--color=light')
    }

    It 'signs out only after a yes' {
        Mock Select-JfItem { $i = @($Items.Kind).IndexOf('SignOut'); [pscustomobject]@{ Key = ''; Index = $i; Items = @($Items[$i]) } } -ParameterFilter { $Prompt -eq 'Settings' }
        Mock Invoke-JfLogout { }
        Mock Confirm-JfChoice { $false }
        (Show-JfSettingScreen @{ Name = 'Settings' }).Stay | Should -BeTrue
        Should -Invoke Invoke-JfLogout -Times 0 -Exactly
        Mock Confirm-JfChoice { $true }
        { Show-JfSettingScreen @{ Name = 'Settings' } } | Should -Throw -ExceptionType ([JfQuitException])
        Should -Invoke Invoke-JfLogout -Times 1 -Exactly
    }

    Context 'switching server' {
        BeforeEach {
            $script:Jf.UserName = 'Old'
            $script:Jf.Config.ServerUrl = $script:Jf.ServerUrl
            $script:Jf.Config.AccessToken = 'protected-old'
            Mock Request-JfServerUrl {
                $script:tokenAtSwitch = "$($script:Jf.Token)$($script:Jf.Config.AccessToken)"
                $script:Jf.ServerUrl = 'https://new.example.test'
                $script:Jf.Config.ServerUrl = 'https://new.example.test'
            }
            Mock Confirm-JfSession { }
            $script:calls = [System.Collections.Generic.List[string]]::new()
            Mock Invoke-JfApi { $script:calls.Add("$Path $($script:Jf.ServerUrl) $($script:Jf.Token)") }
        }

        It 'never shows the old token to the new server, and revokes it on the old one' {
            Mock Invoke-JfLogin { $script:Jf.Token = 'new-token'; $script:Jf.Config.AccessToken = 'protected-new' }
            Switch-JfServer
            $script:tokenAtSwitch | Should -BeExactly ''
            $script:calls | Should -Be @('/Sessions/Logout https://jf.example.test/jellyfin aaaabbbbccccddddeeeeffff00001111')
            $script:Jf.ServerUrl | Should -Be 'https://new.example.test'
            $script:Jf.Token | Should -Be 'new-token'
            $script:Jf.Config.AccessToken | Should -Be 'protected-new'
        }

        It 'keeps the old server when signing in fails' {
            Mock Invoke-JfLogin { throw [JfException]::new('Sign-in cancelled.') }
            { Switch-JfServer } | Should -Throw 'Sign-in cancelled.'
            $script:Jf.ServerUrl | Should -Be 'https://jf.example.test/jellyfin'
            $script:Jf.Token | Should -Be 'aaaabbbbccccddddeeeeffff00001111'
            $saved = Read-JfConfig -Path $script:Jf.ConfigPath
            $saved.ServerUrl | Should -Be 'https://jf.example.test/jellyfin'
            $saved.AccessToken | Should -Be 'protected-old'
            $script:calls.Count | Should -Be 0
        }

        It 'refuses while JF_SERVER or JF_TOKEN decides' {
            $script:Jf.TokenFromEnv = $true
            { Switch-JfServer } | Should -Throw '*JF_TOKEN is set*'
        }
    }
}

Describe 'Skipping intros and credits' {
    BeforeEach {
        Initialize-TestState
        $item = [pscustomobject]@{ Id = 'i1'; Type = 'Episode'; Name = 'Pilot' }
        $script:commands = [System.Collections.Generic.List[string]]::new()
        Mock Send-JfMpvCommand { $script:commands.Add(($Command -join ' ')); $true }
        function Get-TestPart { param([string]$Mode = 'Ask', [int]$From = 100, [int]$To = 160, [string]$Name = 'intro') [pscustomobject]@{ Name = $Name; Mode = $Mode; Start = $From * 10000000L; End = $To * 10000000L; Done = $false } }
        function Get-TestSkip { param([object[]]$Part) @{ Segments = $Part; Current = $null; Clock = $null; HasKey = $false } }
        # Has mpv report a position, as it does many times a second.
        function Send-TestPosition {
            param([double]$Second)
            Update-JfPlayerState -State $state -Line ('{"event":"property-change","name":"time-pos","data":' + $Second.ToString([cultureinfo]::InvariantCulture) + '}')
            Sync-JfSkip -Ipc @{} -State $state -Skip $skip
        }
        $state = Get-JfPlayerState
    }

    It 'reads the parts from the server, in order, with the setting of each' {
        Mock Invoke-JfApi {
            [pscustomobject]@{ Items = @(
                    [pscustomobject]@{ Type = 'Outro'; StartTicks = 9000000000; EndTicks = 99000000000 }
                    [pscustomobject]@{ Type = 'Intro'; StartTicks = 1000000000; EndTicks = 1600000000 }
                    [pscustomobject]@{ Type = 'Recap'; StartTicks = 0; EndTicks = 900000000 }
                    [pscustomobject]@{ Type = 'Commercial'; StartTicks = 2000000000; EndTicks = 3000000000 }
                    [pscustomobject]@{ Type = 'Intro'; StartTicks = 4000000000; EndTicks = 4010000000 }
                )
            }
        }
        $script:Jf.Config.SkipIntro = 'Auto'
        $script:Jf.Config.SkipRecap = 'Off'
        $parts = @(Get-JfSegment -Item $item -RunTime 10000000000)
        $parts.Name | Should -Be @('intro', 'credits')
        $parts.Mode | Should -Be @('Auto', 'Ask')
        $parts[1].End | Should -Be 10000000000   # never past the end of the file
    }

    It 'does not ask the server when nothing should be skipped, and plays on when asking fails' {
        Mock Invoke-JfApi { throw [JfException]::new('Not found.', 404) }
        @(Get-JfSegment -Item $item).Count | Should -Be 0
        Should -Invoke Invoke-JfApi -Times 1 -Exactly
        foreach ($key in 'SkipIntro', 'SkipRecap', 'SkipCredits') { $script:Jf.Config[$key] = 'Off' }
        @(Get-JfSegment -Item $item).Count | Should -Be 0
        Should -Invoke Invoke-JfApi -Times 1 -Exactly
    }

    It 'skips by itself once, and shows the button to someone who goes back' {
        $skip = Get-TestSkip (Get-TestPart -Mode Auto)
        Send-TestPosition 99
        $script:commands.Count | Should -Be 0
        Send-TestPosition 100.2
        $script:commands | Should -Be @('seek 160 absolute+exact', 'show-text Skipped the intro 2000')
        $state.Position | Should -Be 1600000000
        Send-TestPosition 100.3   # still on its way when jf skipped
        $state.Position | Should -Be 1600000000
        Send-TestPosition 160.1
        $script:commands.Count | Should -Be 2
        $state.SkipClock = $null   # three seconds later
        Send-TestPosition 120
        @($script:commands -like 'seek*').Count | Should -Be 1
        @($script:commands -like 'osd-overlay 1 ass-events*Skip intro*Enter*').Count | Should -Be 1
    }

    It 'shows a button and skips on Enter' {
        $skip = Get-TestSkip (Get-TestPart)
        Send-TestPosition 101
        Send-TestPosition 102
        @($script:commands -like 'seek*').Count | Should -Be 0
        @($script:commands -like 'define-section jf-skip ENTER*').Count | Should -Be 1
        @($script:commands -like 'enable-section jf-skip').Count | Should -Be 1
        $script:commands.Clear()
        Update-JfPlayerState -State $state -Line '{"event":"client-message","args":["jf-skip"]}'
        Send-TestPosition 103
        $script:commands | Should -Be @('seek 160 absolute+exact', 'show-text Skipped the intro 2000', 'disable-section jf-skip', 'osd-overlay 1 none ')
    }

    It 'keeps the button clear of the controls of mpv, and in front of them' {
        $skip = Get-TestSkip (Get-TestPart)
        Send-TestPosition 101
        $button = @($script:commands -like 'osd-overlay 1 ass-events*')
        $button.Count | Should -Be 1
        $button[0] | Should -Match 'Enter\\N\{\\fs110\\bord0\}\\h 0 720 2000 False False$'   # ModernX and mpv's own controls use 1000
    }

    It 'hides the button after ten seconds, but Enter works until the part ends' {
        $skip = Get-TestSkip (Get-TestPart)
        Send-TestPosition 101
        $skip.Clock = [pscustomobject]@{ ElapsedMilliseconds = 10001 }
        $script:commands.Clear()
        Send-TestPosition 112
        $script:commands | Should -Be @('osd-overlay 1 none ')
        Send-TestPosition 161
        $script:commands[1] | Should -Be 'disable-section jf-skip'
        $script:commands.Count | Should -Be 2
    }

    It 'goes from a skipped recap straight into the intro' {
        $skip = Get-TestSkip (Get-TestPart -Mode Auto -From 0 -To 121 -Name 'recap'), (Get-TestPart -Mode Auto -From 117 -To 144)
        Send-TestPosition 0.1
        Send-TestPosition 121
        @($script:commands -like 'seek*') | Should -Be @('seek 121 absolute+exact', 'seek 144 absolute+exact')
    }

    It 'counts an episode as finished when its credits are skipped to the end' {
        $skip = Get-TestSkip (Get-TestPart -Mode Auto -From 3230 -To 3971 -Name 'credits')
        Send-TestPosition 3231   # 81%, too early for Jellyfin's own rule
        Update-JfPlayerState -State $state -Line '{"event":"end-file","reason":"eof"}'
        $end = Get-JfStopPosition -State $state -RunTime 39710000000
        $end.Finished | Should -BeTrue
        $end.EndedEarly | Should -BeFalse
    }
}

Describe 'Settings for the player' {
    BeforeEach {
        Initialize-TestState
        $script:Jf.Run = @{ ResumeMode = 'Ask'; Bitrate = 0L }
        $script:Jf.ConfigPath = Join-Path $TestDrive ("player-{0}.json" -f [guid]::NewGuid().ToString('N'))
        Mock Get-JfCaFile { 'ca.pem' }   # the real one writes a file
        $item = [pscustomobject]@{ Id = 'i1'; Type = 'Movie'; Name = 'Film' }
        $playback = [pscustomobject]@{ Url = 'https://jf.example.test/x'; Subtitles = @('--sid=2') }
    }

    It 'adds nothing to mpv by default' {
        @(Get-JfMpvArgument -Item $item -Playback $playback) -match '^--(fullscreen|volume|sub-scale|sid=no)' | Should -BeNullOrEmpty
    }

    It 'passes them on to mpv, in any culture' {
        $script:Jf.Config.Fullscreen = $true
        $script:Jf.Config.ShowSubtitles = $false
        $script:Jf.Config.SubtitleSize = 125
        $script:Jf.Config.Volume = 60
        $before = [cultureinfo]::CurrentCulture
        try {
            [cultureinfo]::CurrentCulture = 'hu-HU'
            $arguments = @(Get-JfMpvArgument -Item $item -Playback $playback)
        }
        finally { [cultureinfo]::CurrentCulture = $before }
        foreach ($one in '--fullscreen=yes', '--sub-scale=1.25', '--volume=60', '--sid=no') { $arguments | Should -Contain $one }
        $arguments.IndexOf('--sid=no') | Should -BeGreaterThan $arguments.IndexOf('--sid=2')
        $script:Jf.Config.RememberVolume = $false
        @(Get-JfMpvArgument -Item $item -Playback $playback) -match '^--volume' | Should -BeNullOrEmpty
    }

    It 'keeps the volume only if it was changed, and leaves other settings in the file alone' {
        Save-JfConfig -Config $script:Jf.Config -Path $script:Jf.ConfigPath
        $other = Read-JfConfig -Path $script:Jf.ConfigPath
        $other.AutoplayNext = $true   # changed in another window meanwhile
        Save-JfConfig -Config $other -Path $script:Jf.ConfigPath
        $state = Get-JfPlayerState
        Save-JfVolume -State $state
        Update-JfPlayerState -State $state -Line '{"event":"property-change","name":"volume","data":100.0}'
        Save-JfVolume -State $state
        (Read-JfConfig -Path $script:Jf.ConfigPath).Volume | Should -Be -1
        Update-JfPlayerState -State $state -Line '{"event":"property-change","name":"volume","data":61.6}'
        Save-JfVolume -State $state
        $saved = Read-JfConfig -Path $script:Jf.ConfigPath
        $saved.Volume | Should -Be 62
        $saved.AutoplayNext | Should -BeTrue
    }

    It 'replaces impossible values from the config file and says so' {
        Mock Show-JfWarning { }
        $config = Get-JfDefaultConfig
        $config.SkipIntro = 'Sometimes'
        $config.SubtitleSize = 5
        $config.Quality = 'fast'
        $config.AccentColor = 'purple'
        Confirm-JfConfig -Config $config
        $config.SkipIntro | Should -Be 'Ask'
        $config.SubtitleSize | Should -Be 100
        $config.Quality | Should -Be 'original'
        $config.AccentColor | Should -Be 'purple'
        Should -Invoke Show-JfWarning -Times 3 -Exactly
        $config.Quality = '3M'
        Confirm-JfConfig -Config $config
        $config.Quality | Should -Be '3M'
        Get-JfSettingText (Get-JfSettingList | Where-Object Key -EQ 'Quality') -Value '3M' | Should -Be '3 Mbit/s'
    }

    It 'hides the description and picture of an unwatched episode only' {
        $script:Jf.Config.HideSpoilers = $true
        $layout = [pscustomobject]@{ Kind = 'Still'; MaxWidth = 100; MaxHeight = 100 }
        $data = @{ Id = 'e1'; Type = 'Episode'; Name = 'Pilot'; Overview = 'The butler did it.'; SeriesId = 's1'; SeriesPrimaryImageTag = 'ts'; ImageTags = [pscustomobject]@{ Primary = 'te' } }
        $new = [pscustomobject]$data
        $seen = [pscustomobject]($data + @{ UserData = [pscustomobject]@{ Played = $true } })
        Get-JfPreviewText $new | Should -Not -Match 'butler'
        Get-JfPreviewText $new | Should -Match 'is hidden until'
        Get-JfPosterUrl -Item $new -Layout $layout | Should -Match '/Items/s1/'
        Get-JfPreviewText $seen | Should -Match 'butler'
        Get-JfPosterUrl -Item $seen -Layout $layout | Should -Match '/Items/e1/'
        $script:Jf.Config.HideSpoilers = $false
        Get-JfPreviewText $new | Should -Match 'butler'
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

    It 'a plain run with a saved token opens the main menu without asking to sign in' {
        Mock Invoke-JfLogin { }
        Mock Select-JfItem { $script:menu = @($Items.Text) }
        $null = Invoke-JfMain 6>&1
        Should -Invoke Invoke-JfLogin -Times 0 -Exactly
        $script:menu | Should -Be @('Continue watching', 'Next up', 'Search', 'Browse library', 'Recently added', 'Settings', 'Quit')
        (Read-JfConfig -Path $env:JF_CONFIG).UserId | Should -Be 'user-1'
    }

    Context 'with the desktop interface' {
        BeforeEach {
            $config = Read-JfConfig -Path $env:JF_CONFIG
            $config.Interface = 'Desktop'
            Save-JfConfig -Config $config -Path $env:JF_CONFIG
            Mock Get-JfDesktopProblem { '' }
            Mock Invoke-JfNavigation { }
        }

        It 'hands over to it, with a search or without' {
            $null = Invoke-JfMain 6>&1
            $script:Jf.NextInterface | Should -Be 'Desktop'
            $null = Invoke-JfMain -Query 'one', 'piece' 6>&1
            $script:Jf.NextInterface | Should -Be 'Desktop'
            $script:Jf.Run.Query | Should -Be 'one piece'
            Should -Invoke Invoke-JfNavigation -Times 0
        }

        It 'uses the lists for <Name>' -ForEach @(
            @{ Name = '-Continue'; Option = @{ Continue = $true } }, @{ Name = '-Trace'; Option = @{ Trace = $true } }
            @{ Name = '-Interface Lists'; Option = @{ Interface = 'Lists' } }
        ) {
            $null = Invoke-JfMain @Option 6>&1
            $script:Jf.NextInterface | Should -Be ''
            Should -Invoke Invoke-JfNavigation -Times 1 -Exactly
        }

        It 'falls back to the lists where it cannot work' {
            Mock Get-JfDesktopProblem { 'No pictures here.' }
            Mock Show-JfWarning { }
            $null = Invoke-JfMain 6>&1
            $script:Jf.NextInterface | Should -Be ''
            Should -Invoke Show-JfWarning -Times 1 -Exactly -ParameterFilter { $Text -like 'No pictures here.*lists instead.' }
        }

        It 'refuses -Interface Desktop together with an option for the lists' {
            { Invoke-JfMain -Interface Desktop -NextUp } | Should -Throw '*cannot be combined with -NextUp*'
        }

        It 'passes on the options that both need' {
            $option = Get-JfInterfaceOption -Bound @{ Quality = '4M'; NoSync = $true; Interface = 'Desktop'; Server = 'x' }
            @($option.Keys | Sort-Object) | Should -Be @('NoSync', 'Quality')
        }
    }

    It 'takes the quality from the settings, unless -Quality or -Download is given' {
        $config = Read-JfConfig -Path $env:JF_CONFIG
        $config.Quality = '2M'
        Save-JfConfig -Config $config -Path $env:JF_CONFIG
        Mock Invoke-JfNavigation { }
        foreach ($case in @(@{ Option = @{}; Bits = 2000000 }, @{ Option = @{ Quality = 'original' }; Bits = 0 }, @{ Option = @{ Quality = '4M' }; Bits = 4000000 }, @{ Option = @{ Download = $true }; Bits = 0 })) {
            $option = $case.Option
            $null = Invoke-JfMain @option 6>&1
            $script:Jf.Run.Bitrate | Should -Be $case.Bits
        }
    }

    It '-Login alone signs in, reports the tools and stops' {
        Mock Invoke-JfLogin { }
        Mock Select-JfItem { }
        $text = (Invoke-JfMain -Login 6>&1 | ForEach-Object { "$_" }) -join "`n"
        $text | Should -Match 'Ready\. Run jf'
        Should -Invoke Invoke-JfLogin -Times 1 -Exactly
        Should -Invoke Select-JfItem -Times 0 -Exactly
    }

    It 'a search without matches ends with a friendly message' {
        Mock Get-JfSearchResult { }
        { Invoke-JfMain -Query 'no', 'such', 'show' 6>$null } | Should -Throw "Nothing found for 'no such show'."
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
