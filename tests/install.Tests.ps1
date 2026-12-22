#Requires -Version 7.4
# Pester 5 tests for install.ps1. They use temporary folders and a test registry key: your
# profile, your PATH and your installed programs are not touched.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '',
    Justification = 'Pester: variables set in setup blocks are read in It blocks.')]
param()

BeforeDiscovery { $notWindows = -not $IsWindows }

Describe 'install.ps1' -Skip:$notWindows {
    BeforeAll {
        . "$PSScriptRoot/../install.ps1"
        $e = [char]0xE9
        $savedUser = $env:USERPROFILE
        $savedPath = $env:Path
    }

    BeforeEach {
        $script:lines = [System.Collections.Generic.List[string]]::new()
        Mock Show-Line { $script:lines.Add($Text) }
        $script:JfScript = Join-Path $TestDrive 'app\jf.ps1'
        $script:Launcher = Join-Path $TestDrive 'bin\jf.cmd'
        $script:ExitCode = 0
    }

    AfterEach {
        $env:USERPROFILE = $savedUser
        $env:Path = $savedPath
    }

    Context 'the file itself' {
        It 'is plain ASCII and valid in Windows PowerShell 5.1' {
            $path = (Resolve-Path "$PSScriptRoot/../install.ps1").Path
            [IO.File]::ReadAllText($path) | Should -Not -Match '[^\x00-\x7F]'
            $check = '$e = $null; $t = $null; $null = [Management.Automation.Language.Parser]::ParseFile($env:JF_TEST_FILE, [ref]$t, [ref]$e); @($e).Count'
            $env:JF_TEST_FILE = $path
            try { powershell.exe -NoProfile -Command $check | Should -Be '0' }
            finally { $env:JF_TEST_FILE = $null }
        }

        It 'has help with examples' {
            $help = Get-Help "$PSScriptRoot/../install.ps1" -Full
            $help.Synopsis | Should -BeLike 'Sets up jf*'
            @($help.examples.example).Count | Should -Be 3
        }
    }

    Context 'launcher' {
        It 'starts jf.ps1 with every argument, and survives an accent in the user name' {
            $env:USERPROFILE = "C:\Users\Ren$e"
            $text = Get-LauncherText -JfPath "c:\users\ren$e\my apps\jf.ps1"
            $text | Should -Match ([regex]::Escape('pwsh -NoLogo -NoProfile -File "%USERPROFILE%\my apps\jf.ps1" %*'))
            $text | Should -Not -Match '[^\x00-\x7F]'
        }

        It 'does not mistake a similar folder for the user folder, and escapes percent signs' {
            $env:USERPROFILE = 'C:\Users\Ann'
            Get-LauncherText -JfPath 'C:\Users\Anna\50%\jf.ps1' | Should -BeLike '*"C:\Users\Anna\50%%\jf.ps1"*'
        }

        It 'refuses a folder that Command Prompt cannot read' {
            { Get-LauncherText -JfPath "D:\s${e}ries\jf.ps1" } | Should -Throw '*special letters*'
        }

        It 'really passes arguments with spaces and accents on' {
            $env:USERPROFILE = "$TestDrive"
            $folder = Split-Path $script:JfScript
            $null = New-Item -ItemType Directory -Path $folder -Force
            Set-Content -LiteralPath $script:JfScript -Value 'param([string]$Query, [Alias("e")][string]$Episode) "$($Query.Length)|$Query|$Episode" | Set-Content "$PSScriptRoot\seen.txt" -Encoding utf8; exit 3'
            Save-Launcher
            & $script:Launcher "caf$e & more" -e 5-8
            $LASTEXITCODE | Should -Be 3
            Get-Content -LiteralPath "$folder\seen.txt" -Encoding utf8 | Should -Be "11|caf$e & more|5-8"
        }

        It 'never replaces another program called jf' {
            $null = New-Item -ItemType Directory -Path (Split-Path $script:Launcher) -Force
            Set-Content -LiteralPath $script:Launcher -Value '@jfrog.exe %*'
            { Save-Launcher } | Should -Throw '*belongs to another program*'
            Mock Save-ProfileAlias { $false }
            $null = Uninstall-Jf
            Get-Content -LiteralPath $script:Launcher | Should -Be '@jfrog.exe %*'
        }

        It 'warns when another jf is on PATH' {
            $other = Join-Path $TestDrive 'other'
            $null = New-Item -ItemType Directory -Path $other -Force
            Set-Content -LiteralPath "$other\jf.cmd" -Value '@rem'
            Remove-Item -LiteralPath $script:Launcher -ErrorAction SilentlyContinue
            $env:Path = "$other;$env:Path"
            Save-Launcher
            $script:lines -join "`n" | Should -BeLike "*also called jf*$other\jf.cmd*"
        }
    }

    Context 'PATH' {
        BeforeAll { $testKey = "Software\jf-cli-test-$([guid]::NewGuid().ToString('N'))" }
        AfterEach { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($testKey, $false) }

        It 'finds a folder whatever its case, quotes, variables or trailing backslash' {
            $env:USERPROFILE = 'C:\Users\Ann'
            foreach ($value in 'c:\users\ann\.local\bin\', '"C:\Users\Ann\.local\bin"', '%USERPROFILE%\.local\bin') {
                Test-PathFolder -Folder 'C:\Users\Ann\.local\bin' -PathValue "C:\x;$value;", $null | Should -BeTrue
            }
            Test-PathFolder -Folder 'C:\Users\Ann\.local\bin' -PathValue 'C:\Users\Ann\.local\bin2', '' | Should -BeFalse
        }

        It 'adds the folder once and keeps variables in other entries' {
            $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($testKey)
            $key.SetValue('Path', '%SystemRoot%\x;C:\y;', 'ExpandString')
            Add-UserPath -Folder 'C:\jf test\bin' -KeyName $testKey | Should -BeTrue
            Add-UserPath -Folder 'C:\jf test\bin' -KeyName $testKey | Should -BeFalse
            $key.GetValue('Path', '', 'DoNotExpandEnvironmentNames') | Should -Be '%SystemRoot%\x;C:\y;C:\jf test\bin'
            $key.GetValueKind('Path') | Should -Be 'ExpandString'
            $key.Dispose()
        }

        It 'works when the user has no PATH yet' {
            Add-UserPath -Folder 'C:\jf test\bin' -KeyName $testKey | Should -BeTrue
            $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($testKey)
            $key.GetValue('Path') | Should -Be 'C:\jf test\bin'
            $key.Dispose()
        }
    }

    Context 'profile' {
        It 'finds the same file as PowerShell 7' {
            Get-ProfilePath | Should -Be (Join-Path (Split-Path $PROFILE.CurrentUserAllHosts) 'Microsoft.PowerShell_profile.ps1')
        }

        It 'adds the alias, changes nothing the second time, and removes it without a trace' {
            foreach ($text in '', "# mine`r`nSet-Alias ll ls`r`n", "# mine`nSet-Alias ll ls`n") {
                $once = Edit-ProfileText -Text $text -JfPath "C:\it's\jf.ps1"
                $once | Should -BeLike "*Set-Alias jf 'C:\it''s\jf.ps1'*"
                Edit-ProfileText -Text $once -JfPath "C:\it's\jf.ps1" | Should -BeExactly $once
                Edit-ProfileText -Text $once | Should -BeExactly $text
            }
        }

        It 'updates an older line where it stands and drops duplicates' {
            $text = "a`r`nSet-Alias -Name jf `"C:\old\jf.ps1`"`r`nb`r`nSet-Alias jf C:\older\jf.ps1"
            Edit-ProfileText -Text $text -JfPath 'C:\new\jf.ps1' |
                Should -BeExactly "a`r`n# jf: terminal Jellyfin player`r`nSet-Alias jf 'C:\new\jf.ps1'`r`nb`r`n"
        }

        It 'leaves other aliases alone' {
            $text = "Set-Alias player 'C:\jf\jf.ps1'`n#Set-Alias jf 'C:\jf\jf.ps1'`n"
            Edit-ProfileText -Text $text | Should -BeExactly $text
        }

        It 'keeps the encoding of the file: <Name>' -ForEach @(
            @{ Name = 'UTF-8'; Encoding = [Text.UTF8Encoding]::new($false) }
            @{ Name = 'UTF-8 with BOM'; Encoding = [Text.UTF8Encoding]::new($true) }
            @{ Name = 'UTF-16'; Encoding = [Text.UnicodeEncoding]::new() }
        ) {
            $file = Join-Path $TestDrive 'enc\profile.ps1'
            $null = New-Item -ItemType Directory -Path (Split-Path $file) -Force
            [IO.File]::WriteAllText($file, "# caf$e`r`n", $Encoding)
            $before = [IO.File]::ReadAllBytes($file)
            Save-ProfileAlias -Path $file -JfPath 'C:\app\jf.ps1' | Should -BeTrue
            [Convert]::ToHexString([IO.File]::ReadAllBytes($file)) | Should -BeLike "$([Convert]::ToHexString($before))*"
            Save-ProfileAlias -Path $file | Should -BeTrue
            [IO.File]::ReadAllBytes($file) | Should -Be $before
        }

        It 'does not touch a profile it cannot read exactly, or one that uses jf for something else' {
            $file = Join-Path $TestDrive 'odd-profile.ps1'
            [IO.File]::WriteAllBytes($file, [byte[]](0x23, 0x20, 0xE9, 0x0A))
            Save-ProfileAlias -Path $file -JfPath 'C:\app\jf.ps1' | Should -BeFalse
            [IO.File]::ReadAllBytes($file) | Should -Be ([byte[]](0x23, 0x20, 0xE9, 0x0A))
            foreach ($text in "Set-Alias jf jfrog.exe`r`n", "function jf { 1 }`r`n") {
                [IO.File]::WriteAllText($file, $text)
                Save-ProfileAlias -Path $file -JfPath 'C:\app\jf.ps1' | Should -BeFalse
                [IO.File]::ReadAllText($file) | Should -BeExactly $text
            }
            $script:lines.Count | Should -Be 3
        }

        It 'creates the profile when there is none, but not to uninstall' {
            $file = Join-Path $TestDrive 'new\profile.ps1'
            Save-ProfileAlias -Path $file | Should -BeFalse
            Test-Path -LiteralPath $file | Should -BeFalse
            Save-ProfileAlias -Path $file -JfPath 'C:\app\jf.ps1' | Should -BeTrue
            Get-Content -LiteralPath $file | Select-Object -Last 1 | Should -Be "Set-Alias jf 'C:\app\jf.ps1'"
        }
    }

    Context 'programs' {
        BeforeEach { Mock Start-Process { } }

        It 'agrees with jf about where mpv and fzf are' {
            $script:JfScript = (Resolve-Path "$PSScriptRoot/../jf.ps1").Path
            $status = @(Get-ToolStatus -Tool 'mpv', 'fzf')
            $status.Name | Should -Be 'mpv', 'fzf'
            foreach ($tool in $status) { $tool.Install.Count | Should -BeGreaterThan 0 }
            Get-Command -Name Find-JfTool -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        }

        It 'installs only after a yes: "<Answer>"' -ForEach @(
            @{ Answer = 'y'; Runs = 2 }, @{ Answer = ' Yes '; Runs = 2 }
            @{ Answer = ''; Runs = 0 }, @{ Answer = 'n'; Runs = 0 }, @{ Answer = 'yolo'; Runs = 0 }
        ) {
            Mock Read-Host { $Answer }
            Invoke-InstallCommand -Name 'mpv' -Command 'scoop bucket add extras', 'scoop install mpv' | Should -Be ($Runs -gt 0)
            Should -Invoke Start-Process -Times $Runs -Exactly
        }

        It 'does not ask when it has no command to run' {
            Mock Read-Host { 'y' }
            Invoke-InstallCommand -Name 'mpv' -Command 'Install mpv and put it on PATH.' | Should -BeFalse
            Should -Invoke Read-Host -Times 0 -Exactly
            Should -Invoke Start-Process -Times 0 -Exactly
        }

        It 'asks nothing when everything is there, and carries on without mpv after a no' {
            Mock Read-Host { 'n' }
            Mock Get-ToolStatus { foreach ($t in $Tool) { [pscustomobject]@{ Name = $t; Path = "C:\$t.exe"; Install = @("scoop install $t") } } }
            Install-Tool
            Should -Invoke Read-Host -Times 0 -Exactly
            Mock Get-ToolStatus { foreach ($t in $Tool) { [pscustomobject]@{ Name = $t; Path = $null; Install = @("scoop install $t") } } }
            Install-Tool
            Should -Invoke Read-Host -Times 2 -Exactly
            $script:lines -join "`n" | Should -BeLike '*cannot play anything until mpv is installed*'
        }

        It 'looks again after installing' {
            $script:ready = $false
            Mock Read-Host { 'y' }
            Mock Start-Process { $script:ready = $true }
            Mock Get-ToolStatus { foreach ($t in $Tool) { [pscustomobject]@{ Name = $t; Path = $(if ($script:ready) { "C:\$t.exe" }); Install = @("scoop install $t") } } }
            Install-Tool
            $script:lines | Should -Contain 'mpv: C:\mpv.exe'
        }
    }

    Context 'choosing the look' {
        BeforeEach {
            $savedConfig = $env:JF_CONFIG
            $env:JF_CONFIG = Join-Path $TestDrive "look-$([guid]::NewGuid().ToString('N'))\config.json"
            $script:JfScript = (Resolve-Path "$PSScriptRoot/../jf.ps1").Path
            Mock Get-DesktopProblem { '' }
            function Get-TestLook { if (Test-Path -LiteralPath $env:JF_CONFIG) { (Get-Content -LiteralPath $env:JF_CONFIG -Raw | ConvertFrom-Json).Interface } else { 'no file' } }
        }
        AfterEach { $env:JF_CONFIG = $savedConfig }

        It 'saves the answer "<Answer>" as <Look>' -ForEach @(
            @{ Answer = '2'; Look = 'Desktop' }, @{ Answer = ' Desktop '; Look = 'Desktop' }, @{ Answer = 'd'; Look = 'Desktop' }
            @{ Answer = '1'; Look = 'no file' }, @{ Answer = ''; Look = 'no file' }   # lists is what jf does anyway
        ) {
            Mock Read-Host { $Answer }
            Select-Interface
            Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -like '*`[1`]' }
            Get-TestLook | Should -Be $Look
            $script:lines[-1] | Should -BeLike "look: $(if ($Look -eq 'Desktop') { 'desktop' } else { 'lists' }).*Settings*"
        }

        It 'offers the current look, keeps it on Enter, and leaves the other settings alone' {
            $null = New-Item -ItemType Directory -Path (Split-Path $env:JF_CONFIG) -Force
            Set-Content -LiteralPath $env:JF_CONFIG -Value '{ "ServerUrl": "https://jf.example.test", "Interface": "Desktop", "AutoplayNext": true, "Future": 7 }'
            $before = Get-Content -LiteralPath $env:JF_CONFIG -Raw
            Mock Read-Host { '' }
            Select-Interface
            Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -like '*`[2`]' }
            Get-Content -LiteralPath $env:JF_CONFIG -Raw | Should -BeExactly $before
            Mock Read-Host { '1' }
            Select-Interface
            $after = Get-Content -LiteralPath $env:JF_CONFIG -Raw | ConvertFrom-Json
            $after.Interface | Should -Be 'Lists'
            $after.ServerUrl | Should -Be 'https://jf.example.test'
            $after.AutoplayNext | Should -BeTrue
            $after.Future | Should -Be 7
        }

        It 'asks again after something else' {
            $script:answers = [System.Collections.Generic.Queue[string]]::new([string[]]('3', 'posters', '2'))
            Mock Read-Host { $script:answers.Dequeue() }
            Select-Interface
            Should -Invoke Read-Host -Times 3 -Exactly
            @($script:lines -eq 'Please type 1 or 2.').Count | Should -Be 2
            Get-TestLook | Should -Be 'Desktop'
        }

        It 'does not ask with -Interface, and keeps the current look when nobody can answer' {
            Mock Read-Host { throw 'PowerShell is in NonInteractive mode.' }
            Select-Interface -Choice 'Desktop'
            Should -Invoke Read-Host -Times 0 -Exactly
            Select-Interface
            Get-TestLook | Should -Be 'Desktop'
        }

        It 'says when this terminal cannot show pictures, but saves the choice' {
            Mock Get-DesktopProblem { 'The desktop interface needs a terminal that can show images.' }
            Select-Interface -Choice 'Desktop'
            $script:lines[-1] | Should -BeLike '*can show images. Without that, jf shows the lists.'
            Get-TestLook | Should -Be 'Desktop'
            Select-Interface -Choice 'Lists'
            Should -Invoke Get-DesktopProblem -Times 1 -Exactly
        }
    }

    Context 'the whole run' {
        It 'installs, repeats, follows a moved folder and uninstalls' {
            $env:USERPROFILE = "$TestDrive"
            $file = Join-Path $TestDrive 'whole\profile.ps1'
            Mock Install-Tool { }
            Mock Get-ProfilePath { $file }
            Mock Add-UserPath { $true }
            Mock Select-Interface { }
            foreach ($name in 'one', 'two') {
                $script:JfScript = Join-Path $TestDrive "$name\jf.ps1"
                $null = New-Item -ItemType Directory -Path (Split-Path $script:JfScript) -Force
                Set-Content -LiteralPath $script:JfScript -Value 'param([Alias("v")][switch]$Version) if ($Version) { "jf-cli 9.9" }'
                $mark = Join-Path $TestDrive "$name\jf-desktop.ps1:Zone.Identifier"
                Set-Content -LiteralPath (Join-Path $TestDrive "$name\jf-desktop.ps1") -Value '1'
                [IO.File]::WriteAllText($mark, "[ZoneTransfer]`r`nZoneId=3")   # as a browser marks downloads
                1..2 | ForEach-Object { Invoke-Installer -Interface 'Desktop' | Should -Contain 'Done. Open a new terminal tab and type: jf' }
                $script:ExitCode | Should -Be 0
                [IO.File]::Exists($mark) | Should -BeFalse
                [IO.File]::ReadAllText($script:Launcher) | Should -BeLike "*%USERPROFILE%\$name\jf.ps1*"
                @(Get-Content -LiteralPath $file | Where-Object { $_ -like 'Set-Alias jf*' }) | Should -Be "Set-Alias jf '$($script:JfScript)'"
            }
            Should -Invoke Select-Interface -Times 4 -Exactly -ParameterFilter { $Choice -eq 'Desktop' }
            $null = Invoke-Installer -Uninstall
            Should -Invoke Select-Interface -Times 4 -Exactly
            Test-Path -LiteralPath $script:Launcher | Should -BeFalse
            Get-Content -LiteralPath $file -Raw | Should -BeNullOrEmpty
            Test-Path -LiteralPath $script:JfScript | Should -BeTrue
        }

        It 'says so when jf does not start' {
            $null = New-Item -ItemType Directory -Path (Split-Path $script:Launcher) -Force
            Set-Content -LiteralPath $script:Launcher -Value '@echo jf.ps1 cannot be loaded because running scripts is disabled on this system'
            Test-Installation | Should -BeFalse
            $script:lines -join "`n" | Should -BeLike '*did not start*Set-ExecutionPolicy -Scope CurrentUser RemoteSigned*'
        }

        It 'stops without jf.ps1' {
            $script:JfScript = Join-Path $TestDrive 'nowhere\jf.ps1'
            { Invoke-Installer } | Should -Throw '*jf.ps1 is missing*'
        }
    }
}
