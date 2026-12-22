#Requires -Version 7.4
# Pester 5 tests for the pages of jf-desktop.ps1, the interface that looks like Jellyfin's
# desktop app. Run from the repository root:
#   Invoke-Pester ./tests
# The terminal, the picture loader and the server are replaced by stand-ins.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '',
    Justification = 'Pester: variables set in setup blocks are read in It blocks.')]
param()

BeforeAll {
    . "$PSScriptRoot/../jf-desktop.ps1"
    $e = [char]27

    # Stands in for the terminal: keys come from a queue, and what is written is kept.
    if (-not ('JfDeskFake' -as [type])) {
        Add-Type -TypeDefinition @'
using System.Collections.Generic; using System.Text;
public static class JfDeskFake
{
    public static readonly Queue<object> Keys = new Queue<object>();
    public static readonly StringBuilder Text = new StringBuilder();
    public static int Pictures;
    public static object Read() { return Keys.Count > 0 ? Keys.Dequeue() : null; }
    public static void Write(string text) { Text.Append(text); }
    public static void Write(byte[] data) { Pictures++; }
    public static void Start() { }
    public static void Stop() { }
}
public class JfDeskFakeLoader
{
    public HashSet<string> Done = new HashSet<string>();
    public string[] Wanted = new string[0];
    public void Want(string[] names) { Wanted = names; }
    public byte[] Get(string name) { return Done.Contains(name) ? new byte[] { 1 } : null; }
    public bool Has(string name) { return Done.Contains(name); }
}
'@
    }

    function Get-TestKey {
        param([string]$Key, [char]$Char = [char]0, [switch]$Control, [switch]$Shift, [string]$Kind = 'Key', [int]$X, [int]$Y)
        [pscustomobject]@{ Kind = $Kind; Key = $Key; Char = $Char; Control = [bool]$Control; Shift = [bool]$Shift; Alt = $false; X = $X; Y = $Y }
    }

    function Send-TestKey {
        param([object[]]$Key)
        foreach ($one in $Key) { Invoke-JfDeskKey -Page $script:Desk.Pages[-1] -Key $(if ($one -is [string]) { Get-TestKey $one } else { $one }) }
    }

    function Get-TestItem {
        param([string]$Type = 'Movie', [string]$Name = 'Title', [string]$Id = [guid]::NewGuid().ToString('N'), [hashtable]$More = @{})
        [pscustomobject](@{ Type = $Type; Name = $Name; Id = $Id } + $More)
    }

    function Initialize-TestDesk {
        param([int]$Width = 120, [int]$Height = 40)
        Initialize-JfState
        $script:Jf.ServerUrl = 'https://jf.example.test/jellyfin'
        $script:Jf.Token = 'aaaabbbbccccddddeeeeffff00001111'
        $script:Jf.DeviceId = 'device-1'
        $script:Jf.UserId = 'user-1'
        $script:Jf.UserName = 'Tester'
        $script:Jf.ConfigPath = Join-Path $TestDrive 'desk-config.json'
        $script:Jf.Run = @{ Bitrate = 0; NoSync = $false; ResumeMode = 'Always'; Download = $false }
        Initialize-JfDesk
        $desk = $script:Desk
        $desk.Console = [JfDeskFake]
        $desk.Loader = [JfDeskFakeLoader]::new()
        [JfDeskFake]::Keys.Clear()
        $null = [JfDeskFake]::Text.Clear()
        [JfDeskFake]::Pictures = 0
        $script:TestWindow = $Width, $Height
        $null = Sync-JfDeskWindow
        $library = Get-TestItem -Type 'CollectionFolder' -Name 'Films' -Id 'lib1'
        $desk.Libraries = @($library)
        $desk.Tabs = @(
            @{ Id = 'Home'; Kind = 'Home'; Title = 'Home' }
            @{ Id = 'Library-lib1'; Kind = 'Library'; Title = 'Films'; Library = $library }
            @{ Id = 'Search'; Kind = 'Search'; Title = 'Search' }
        )
        $desk.Active = $true
    }

    # What the terminal shows, without colours and movements.
    function Get-TestText { [JfDeskFake]::Text.ToString() -replace "$e\[[0-9;?]*[A-Za-z]", ' ' }

    function Invoke-TestLoad {
        param([hashtable]$Page)
        while ($Page.Load.Count -gt 0) { & $Page.Load.Dequeue() $Page }
    }
}

Describe 'Dot-sourcing jf-desktop.ps1' {
    It 'does not start the app' { $script:DeskIsMain | Should -BeFalse }

    It 'keeps the options apart from the parameters of jf.ps1' {
        $script:DeskOption.Count | Should -Be 0   # none was given
        $script:DeskOption.GetType().Name | Should -Be 'Hashtable'
    }

    It 'has unique function names that jf.ps1 does not use, except for those it replaces on purpose' {
        $names = foreach ($file in 'jf.ps1', 'jf-desktop.ps1') {
            $tree = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path "$PSScriptRoot/../$file"), [ref]$null, [ref]$null)
            , @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false).Name)
        }
        @($names[1] | Group-Object | Where-Object Count -GT 1).Count | Should -Be 0
        $both = @($names[1] | Where-Object { $_ -in $names[0] } | Sort-Object)
        $both | Should -Be @(@($script:DeskOriginal.Keys) + 'Get-JfImageQuery' | Sort-Object)
    }

    It 'has help for the script and each parameter' {
        $help = Get-Help (Resolve-Path "$PSScriptRoot/../jf-desktop.ps1").Path -Full
        $help.Synopsis | Should -BeLike 'The desktop interface of jf*'
        @($help.parameters.parameter).Count | Should -Be 5
        foreach ($parameter in $help.parameters.parameter) { $parameter.description.Text | Should -Not -BeNullOrEmpty }
    }
}

Describe 'Messages from jf.ps1' {
    BeforeAll { Mock Get-JfDeskWindow { $script:TestWindow } }
    BeforeEach { Initialize-TestDesk }

    It 'shows a warning on the bottom line, without the token' {
        Show-JfWarning "Failed with token $($script:Jf.Token)"
        $text = Get-TestText
        $text | Should -Match 'Failed with token'
        $text | Should -Not -Match $script:Jf.Token
        $script:Desk.IsWarning | Should -BeTrue
    }

    It 'uses the original functions while no page is open' {
        $script:Desk.Active = $false
        Mock Write-Host { }
        Show-JfWarning 'Outside'
        Should -Invoke Write-Host
        [JfDeskFake]::Text.Length | Should -Be 0
    }

    It 'never starts a sign-in on top of a page' {
        { Invoke-JfLogin } | Should -Throw '*sign-in has expired*'
    }

    It 'asks its questions in a dialog' {
        [JfDeskFake]::Keys.Enqueue((Get-TestKey 'DownArrow'))
        [JfDeskFake]::Keys.Enqueue((Get-TestKey 'Enter'))
        $picked = Select-JfItem -Items 'one', 'two' -Label { param($x) "Version $x" } -Prompt 'Version'
        $picked.Items | Should -Be 'two'
        $picked.Index | Should -Be 1
    }

    It 'returns nothing when a question is cancelled' {
        [JfDeskFake]::Keys.Enqueue((Get-TestKey 'Escape'))
        Select-JfItem -Items 'one', 'two' -Label { param($x) $x } | Should -BeNullOrEmpty
    }
}

Describe 'Sizes' {
    BeforeAll { $cell = [pscustomobject]@{ Sixel = $true; CellWidth = 10; CellHeight = 20 } }

    It 'keeps posters in shape: two wide, three high' {
        $size = Get-JfDeskSize -Width 180 -Height 50 -Cell $cell
        ($size.Poster.Columns * 10) / ($size.Poster.Rows * 20) | Should -BeGreaterThan 0.64
        ($size.Poster.Columns * 10) / ($size.Poster.Rows * 20) | Should -BeLessThan 0.72
    }

    It 'fits a detail page and a row of posters in the smallest window' {
        $size = Get-JfDeskSize -Width 80 -Height 24 -Cell $cell
        $size.Hero.Rows + 1 | Should -BeLessOrEqual $size.Room
        $size.Poster.Rows + 6 | Should -BeLessOrEqual $size.Room
        $size.Backdrop.Columns | Should -BeLessOrEqual 34
        80 - $size.Hero.Columns - 10 - $size.Backdrop.Columns | Should -BeGreaterThan 15
    }

    It 'does not grow without end' {
        (Get-JfDeskSize -Width 500 -Height 200 -Cell $cell).Poster.Rows | Should -Be 16
    }
}

Describe 'Texts' {
    BeforeAll { Initialize-JfDesk }

    It 'makes "<Text>" exactly <Width> wide' -ForEach @(
        @{ Text = 'Short'; Width = 10 }, @{ Text = 'A title that is too long'; Width = 10 }, @{ Text = ''; Width = 4 }
        @{ Text = [string][char]0x65E5 + [char]0x672C + [char]0x8A9E + [char]0x65E5; Width = 7 }, @{ Text = 'exact'; Width = 5 }
    ) {
        Get-JfTextWidth (Format-JfDeskText -Text $Text -Width $Width) | Should -Be $Width
        Get-JfTextWidth (Format-JfDeskText -Text $Text -Width $Width -Center) | Should -Be $Width
    }

    It 'returns nothing for no room' { Format-JfDeskText -Text 'x' -Width 0 | Should -Be '' }

    It 'names an episode in a mixed list by its series, but not on the page of that series' {
        $episode = Get-TestItem -Type Episode -Name 'Pilot' -More @{ SeriesName = 'Show'; ParentIndexNumber = 1; IndexNumber = 2 }
        Get-JfDeskCaption $episode | Should -Be 'Show', 'S01E02 Pilot'
        Get-JfDeskCaption $episode -InSeries | Should -Be 'Pilot', 'S01E02'
    }

    It 'shows the years of a series' {
        $dash = [char]0x2013
        (Get-JfDeskCaption (Get-TestItem -Type Series -More @{ ProductionYear = 2015; Status = 'Ended'; EndDate = [datetime]'2019-12-22' }))[1] | Should -Be "2015 $dash 2019"
        (Get-JfDeskCaption (Get-TestItem -Type Series -More @{ ProductionYear = 2024; Status = 'Continuing' }))[1] | Should -Be "2024 $dash Present"
        (Get-JfDeskCaption (Get-TestItem -Type Series -More @{ ProductionYear = 2024; Status = 'Ended'; EndDate = '2024-11-29T00:00:00Z' }))[1] | Should -Be '2024'
        (Get-JfDeskCaption (Get-TestItem -Type Series))[1] | Should -Be ''
    }

    It 'marks watched items and counts unwatched episodes' {
        Get-JfDeskBadge (Get-TestItem -More @{ UserData = [pscustomobject]@{ Played = $true } }) | Should -Be " $([char]0x2713) "
        Get-JfDeskBadge (Get-TestItem -Type Series -More @{ UserData = [pscustomobject]@{ UnplayedItemCount = 12; Played = $false } }) | Should -Be ' 12 '
        Get-JfDeskBadge (Get-TestItem) | Should -Be ''
        Get-JfDeskBadge (Get-TestItem -Type CollectionFolder) | Should -Be ''
    }

    It 'never breaks a fact over two lines' {
        $movie = Get-TestItem -More @{ ProductionYear = 2012; RunTimeTicks = 85800000000; CommunityRating = 7.3; OfficialRating = 'HU-16' }
        $lines = @(Get-JfDeskFact -Item $movie -Width 38)
        $lines.Count | Should -Be 2
        $lines[0] | Should -BeLike '2012*2h 23m*7.3*HU-16'
        $lines[1] | Should -BeLike 'Ends at*'
        @(Get-JfDeskFact -Item $movie -Width 200).Count | Should -Be 1
    }

    It 'shortens a long description to the lines there are' {
        $lines = @(Get-JfDeskStory -Item (Get-TestItem -More @{ Overview = 'word ' * 100 }) -Width 30 -Lines 3)
        $lines.Count | Should -Be 3
        $lines[2] | Should -BeLike "*$([char]0x2026)*"
        @(Get-JfDeskStory -Item (Get-TestItem) -Width 30 -Lines 3).Count | Should -Be 0
    }

    It 'lists the credits' {
        $people = @(
            [pscustomobject]@{ Name = 'Dora'; Type = 'Director' }
            foreach ($n in 1..7) { [pscustomobject]@{ Name = "Actor$n"; Type = 'Actor' } }
        )
        Get-JfDeskCredit -Item (Get-TestItem -More @{ People = $people }) | Should -Be 'Director  Dora', 'Starring  Actor1, Actor2, Actor3, Actor4, Actor5'
        @(Get-JfDeskCredit -Item (Get-TestItem)).Count | Should -Be 0
    }
}

Describe 'Choosing pictures' {
    BeforeAll {
        Mock Get-JfDeskWindow { $script:TestWindow }
        $shape = [pscustomobject]@{ Rows = 10; Columns = 14 }
        $episode = Get-TestItem -Type Episode -Id 'ep1' -More @{
            SeriesId = 'ser1'; SeriesPrimaryImageTag = 'sp'; ImageTags = [pscustomobject]@{ Primary = 'own' }
            ParentThumbItemId = 'ser1'; ParentThumbImageTag = 'pt'; ParentBackdropItemId = 'ser1'; ParentBackdropImageTags = @('pb')
        }
    }
    BeforeEach { Initialize-TestDesk }

    It 'takes <Expected> for <Kind>' -ForEach @(
        @{ Kind = 'Poster'; Expected = '/Items/ser1/Images/Primary' }, @{ Kind = 'Wide'; Expected = '/Items/ser1/Images/Thumb' }
        @{ Kind = 'Still'; Expected = '/Items/ep1/Images/Primary' }, @{ Kind = 'Backdrop'; Expected = '/Items/ser1/Images/Backdrop/0' }
    ) {
        $name = Get-JfDeskPicture -Item $episode -Kind $Kind -Shape $shape
        $name | Should -BeLike "$Kind|140|200|0|https://jf.example.test/jellyfin$Expected*"
        $name | Should -Not -Match $script:Jf.Token
    }

    It 'returns nothing for an item without pictures' {
        Get-JfDeskPicture -Item (Get-TestItem) -Kind Poster -Shape $shape | Should -Be ''
    }

    It 'asks for another picture when the progress bar changes' {
        $movie = Get-TestItem -Id 'm1' -More @{ ImageTags = [pscustomobject]@{ Primary = 't' }; RunTimeTicks = 1000; UserData = [pscustomobject]@{ PlaybackPositionTicks = 400; Played = $false } }
        Get-JfDeskPicture -Item $movie -Kind Poster -Shape $shape | Should -BeLike 'Poster|140|200|40|*'
        $movie.UserData.PlaybackPositionTicks = 600
        Get-JfDeskPicture -Item $movie -Kind Poster -Shape $shape | Should -BeLike 'Poster|140|200|60|*'
    }
}

Describe 'Scrolling' {
    It 'moves a row no further than needed' {
        Get-JfDeskOffset -Index 3 -Offset 0 -Visible 5 -Count 20 | Should -Be 0
        Get-JfDeskOffset -Index 5 -Offset 0 -Visible 5 -Count 20 | Should -Be 1
        Get-JfDeskOffset -Index 2 -Offset 6 -Visible 5 -Count 20 | Should -Be 2
        Get-JfDeskOffset -Index 0 -Offset 9 -Visible 5 -Count 3 | Should -Be 0
    }

    It 'moves a page no further than needed to show the focus whole' {
        Get-JfDeskTop -Height 10, 10, 10, 10 -Focus 1 -Top 0 -Room 25 | Should -Be 0
        Get-JfDeskTop -Height 10, 10, 10, 10 -Focus 2 -Top 0 -Room 25 | Should -Be 1
        Get-JfDeskTop -Height 10, 10, 10, 10 -Focus 1 -Top 3 -Room 25 | Should -Be 1
        Get-JfDeskTop -Height 40, 40 -Focus 1 -Top 0 -Room 25 | Should -Be 1
    }
}

Describe 'Moving the focus' {
    BeforeAll { Mock Get-JfDeskWindow { $script:TestWindow } }
    BeforeEach {
        Initialize-TestDesk
        $items = @(foreach ($n in 1..20) { Get-TestItem -Name "Movie $n" -Id "m$n" })
        $page = Get-JfDeskPage -Kind 'Home' -Id 'Home' -Part @(
            Get-JfDeskPart -Name 'A' -Kind Row -Title 'A' -Items $items
            Get-JfDeskPart -Name 'Empty' -Kind Row -Title 'Empty'
            Get-JfDeskPart -Name 'B' -Kind Grid -Title 'B' -Items $items
        )
        $script:Desk.Pages.Add($page)
        $per = Get-JfDeskPerBand $page.Parts[2]
    }

    It 'stays within a row' {
        Move-JfDeskFocus -Page $page -To Left
        $page.Parts[0].Index | Should -Be 0
        Move-JfDeskFocus -Page $page -To End
        Move-JfDeskFocus -Page $page -To Right
        $page.Parts[0].Index | Should -Be 19
    }

    It 'skips empty rows, and walks a wall line by line' {
        Move-JfDeskFocus -Page $page -To Down
        $page.At | Should -Be 2
        Move-JfDeskFocus -Page $page -To Down
        $page.Parts[2].Index | Should -Be $per
        Move-JfDeskFocus -Page $page -To Up
        Move-JfDeskFocus -Page $page -To Up
        $page.At | Should -Be 0
    }

    It 'reaches the last, shorter line of a wall and stops there' {
        $page.At = 2
        $page.Parts[2].Index = $per - 1
        foreach ($n in 1..10) { Move-JfDeskFocus -Page $page -To Down }
        $page.Parts[2].Index | Should -Be 19
        $page.At | Should -Be 2
    }

    It 'goes from the first row to the tabs and back' {
        Move-JfDeskFocus -Page $page -To Up
        $page.At | Should -Be -1
        Move-JfDeskFocus -Page $page -To Right
        $script:Desk.TabAt | Should -Be 1
        Move-JfDeskFocus -Page $page -To Down
        $page.At | Should -Be 0
    }

    It 'survives every move on every part, also without items' {
        $empty = Get-JfDeskPage -Kind 'Library' -Id 'x' -Part @(Get-JfDeskPart -Name 'All' -Kind Grid)
        foreach ($to in 'Up', 'Down', 'Left', 'Right', 'PageUp', 'PageDown', 'Home', 'End') {
            $empty.At = 0
            $empty.Parts[0].Index = 0
            { Move-JfDeskFocus -Page $empty -To $to } | Should -Not -Throw
            $empty.Parts[0].Index | Should -Be 0
        }
    }

    It 'jumps to a letter, ignoring The' {
        $list = 'Alien', 'The Batman', 'Crank' | ForEach-Object { Get-TestItem -Name $_ }
        Get-JfDeskJump -Items $list -Letter 'b' | Should -Be 1
        Get-JfDeskJump -Items $list -Letter 'z' | Should -Be -1
        Get-JfDeskJump -Items @() -Letter 'a' | Should -Be -1
    }
}

Describe 'Drawing a page' {
    BeforeAll { Mock Get-JfDeskWindow { $script:TestWindow } }
    BeforeEach {
        Initialize-TestDesk
        $items = @(foreach ($n in 1..60) { Get-TestItem -Name "Movie $n" -Id "m$n" -More @{ ProductionYear = 2000 + $n; ImageTags = [pscustomobject]@{ Primary = "t$n" } } })
        $page = Get-JfDeskPage -Kind 'Library' -Id 'Library-lib1' -Item $script:Desk.Libraries[0] -Part @(Get-JfDeskPart -Name 'All' -Kind Grid -Title 'Films' -Items $items)
        $script:Desk.Pages.Add($page)
        Show-JfDeskPage -Page $page
    }

    It 'shows titles, years, the tabs, the keys and the place in the list' {
        $text = Get-TestText
        foreach ($part in 'Movie 1', '2001', 'Films', 'Search', 'enter open', '1 of 60', 'Tester') { $text | Should -Match $part }
    }

    It 'asks for the pictures on the screen first, then for the next line' {
        $wanted = $script:Desk.Loader.Wanted
        $wanted[0] | Should -BeLike '*/Items/m1/*'
        $seen = @(foreach ($record in $script:Desk.Records) { $record.Slots }).Count
        $wanted.Count | Should -Be ($seen + (Get-JfDeskPerBand $page.Parts[0]))
    }

    It 'draws each picture once, and none again when only the focus moves' {
        foreach ($name in $script:Desk.Loader.Wanted) { $null = $script:Desk.Loader.Done.Add($name) }
        $script:Desk.Paint = [pscustomobject]
        Mock Get-JfDeskBadge { '' }
        foreach ($record in $script:Desk.Records) { foreach ($slot in $record.Slots) { $slot.AllRows = $slot.Rows } }
        while (Sync-JfDeskImage -Milliseconds 50) { }
        $count = @(foreach ($record in $script:Desk.Records) { $record.Slots }).Count
        [JfDeskFake]::Pictures | Should -Be $count
        Move-JfDeskFocus -Page $page -To Right
        Show-JfDeskPage -Page $page
        Sync-JfDeskImage -Milliseconds 50 | Should -BeFalse
        [JfDeskFake]::Pictures | Should -Be $count
    }

    It 'lets the terminal scroll' {
        $null = [JfDeskFake]::Text.Clear()
        foreach ($n in 1..3) { Move-JfDeskFocus -Page $page -To Down }
        Show-JfDeskPage -Page $page
        [JfDeskFake]::Text.ToString() | Should -Match "$e\[3;39r$e\[\d+S$e\[r"
    }

    It 'never writes below the bottom line' {
        $lines = [regex]::Matches([JfDeskFake]::Text.ToString(), "$e\[(\d+);\d+H") | ForEach-Object { [int]$_.Groups[1].Value }
        ($lines | Measure-Object -Maximum).Maximum | Should -Be 40
    }

    It 'asks for a larger window instead of drawing' {
        $script:TestWindow = 70, 20
        Sync-JfDeskWindow | Should -BeTrue
        $null = [JfDeskFake]::Text.Clear()
        Show-JfDeskPage -Page $page
        Get-TestText | Should -Match 'at least 80 by 24, it is 70 by 20'
        $script:Desk.Records.Count | Should -Be 0
    }

    It 'draws everything again after the window changed' {
        $script:TestWindow = 160, 50
        Sync-JfDeskWindow | Should -BeTrue
        $script:Desk.Dirty | Should -Be 'Clear'
        Sync-JfDeskWindow | Should -BeFalse
    }

    It 'draws detail pages of every type, also with nothing known about the item' {
        foreach ($type in 'Movie', 'Series', 'Season', 'Episode') {
            foreach ($size in @(80, 24), @(220, 60)) {
                $script:TestWindow = $size
                $null = Sync-JfDeskWindow
                { Show-JfDeskPage -Page (Get-JfDeskDetailPage -Item (Get-TestItem -Type $type -Name "The $type")) } | Should -Not -Throw
            }
        }
    }
}

Describe 'Dialogs' {
    BeforeAll { Mock Get-JfDeskWindow { $script:TestWindow } }
    BeforeEach { Initialize-TestDesk }

    It 'returns the chosen answer' {
        foreach ($key in 'DownArrow', 'DownArrow', 'DownArrow', 'Enter') { [JfDeskFake]::Keys.Enqueue((Get-TestKey $key)) }
        Show-JfDeskDialog -Title 'Sure?' -Option 'Yes', 'No' | Should -Be 1
    }

    It 'chooses the first answer after the countdown' {
        Show-JfDeskDialog -Title 'Next' -Option 'Play', 'Back' -Seconds 1 | Should -Be 0
    }

    It 'only closes on Esc and Ctrl+C' {
        foreach ($key in (Get-TestKey 'Escape'), (Get-TestKey 'C' -Control)) {
            [JfDeskFake]::Keys.Enqueue($key)
            Show-JfDeskDialog -Title 'Sure?' -Option 'Yes', 'No' | Should -Be -1
        }
        $script:Desk.Quit | Should -BeFalse
    }

    It 'quits on Ctrl+Q' {
        [JfDeskFake]::Keys.Enqueue((Get-TestKey 'Q' -Control))
        Show-JfDeskDialog -Title 'Sure?' -Option 'Yes', 'No' | Should -Be -1
        $script:Desk.Quit | Should -BeTrue
    }
}

Describe 'Pages and keys' {
    BeforeAll {
        Mock Get-JfDeskWindow { $script:TestWindow }
        Mock Get-JfFeed { @(if ($Kind -eq 'NextUp') { Get-TestItem -Type Episode -Id 'e1' -More @{ SeriesName = 'Show' } }) }
        Mock Get-JfDeskLatest { 1..3 | ForEach-Object { Get-TestItem -Id "new$_" -Name "New $_" } }
        Mock Get-JfLibraryItem { 'Alien', 'Batman', 'Crank' | ForEach-Object { Get-TestItem -Name $_ -Id $_ } }
        Mock Show-JfStatus { }
        Mock Invoke-JfDeskPlay { }
    }
    BeforeEach {
        Initialize-TestDesk
        Open-JfDeskTab -Index 0
        Invoke-TestLoad $script:Desk.Pages[-1]
    }

    It 'loads the rows of the home page' {
        $parts = $script:Desk.Pages[-1].Parts
        $parts.Name | Should -Be 'Media', 'Continue', 'NextUp', 'Latest-lib1'
        $parts[1].Items.Count | Should -Be 0
        $parts[3].Items.Id | Should -Be 'new1', 'new2', 'new3'
    }

    It 'walks through the tabs with Tab and Shift+Tab' {
        Send-TestKey 'Tab'
        $script:Desk.Pages[-1].Kind | Should -Be 'Library'
        Send-TestKey 'Tab', 'Tab'
        $script:Desk.Pages[-1].Kind | Should -Be 'Home'
        Send-TestKey (Get-TestKey 'Tab' -Shift)
        $script:Desk.Pages[-1].Kind | Should -Be 'Search'
    }

    It 'opens a library as its tab, and a movie as a new page' {
        Send-TestKey 'Enter'
        $script:Desk.Pages[-1].Id | Should -Be 'Library-lib1'
        Invoke-TestLoad $script:Desk.Pages[-1]
        Send-TestKey (Get-TestKey 'C' -Char 'c'), 'Enter'
        $script:Desk.Pages[-1].Id | Should -Be 'Details-Crank'
        Send-TestKey 'Escape'
        $script:Desk.Pages[-1].Parts[0].Index | Should -Be 2
    }

    It 'goes back one page at a time, and quits from the home page' {
        Send-TestKey 'Tab', 'Escape'
        $script:Desk.Pages[-1].Kind | Should -Be 'Home'
        $script:Desk.Quit | Should -BeFalse
        Send-TestKey 'Escape'
        $script:Desk.Quit | Should -BeTrue
    }

    It 'plays with Space' {
        Send-TestKey 'DownArrow', 'Spacebar'
        Should -Invoke Invoke-JfDeskPlay -ParameterFilter { $Item.Id -eq 'e1' }
    }

    It 'types in the search box, spaces and letters with a meaning elsewhere included' {
        Send-TestKey (Get-TestKey 'Divide' -Char '/')
        foreach ($c in 'a /b'.ToCharArray()) { Send-TestKey (Get-TestKey $(if ($c -eq ' ') { 'Spacebar' } else { 'X' }) -Char $c) }
        $page = $script:Desk.Pages[-1]
        $page.Kind | Should -Be 'Search'
        $page.Parts[0].Text | Should -Be 'a /b'
        $page.Due | Should -Not -BeNullOrEmpty
        Send-TestKey 'Backspace', 'Backspace'
        $page.Parts[0].Text | Should -Be 'a '
        Should -Invoke Invoke-JfDeskPlay -Times 0
    }

    It 'shows the results by type, or says that there are none' {
        Mock Get-JfSearchResult { @((Get-TestItem -Id 'm'), (Get-TestItem -Type Series -Id 's')) }
        Mock Invoke-JfApi { [pscustomobject]@{ Items = @() } }
        Open-JfDeskSearch
        $page = $script:Desk.Pages[-1]
        $page.Parts[0].Text = 'thing'
        Add-JfDeskSearchLoad -Page $page
        Invoke-TestLoad $page
        $page.Parts[1].Items.Id | Should -Be 'm'
        $page.Parts[2].Items.Id | Should -Be 's'
        $page.Note | Should -Be ''
        Mock Get-JfSearchResult { @() }
        Add-JfDeskSearchLoad -Page $page
        Invoke-TestLoad $page
        $page.Note | Should -Be "Nothing found for 'thing'."
    }

    It 'opens what is clicked, and nothing for a click beside it' {
        Show-JfDeskPage -Page $script:Desk.Pages[-1]
        $hit = $script:Desk.Records[0].Hits[0]
        Invoke-JfDeskMouse -Page $script:Desk.Pages[-1] -Mouse (Get-TestKey -Kind Click -X 119 -Y 39)
        $script:Desk.Pages[-1].Kind | Should -Be 'Home'
        Invoke-JfDeskMouse -Page $script:Desk.Pages[-1] -Mouse (Get-TestKey -Kind Click -X ($hit.X + 1) -Y ($hit.Y + 1))
        $script:Desk.Pages[-1].Id | Should -Be 'Library-lib1'
    }

    It 'stops mpv on Ctrl+C, and quits as well on Ctrl+Q' {
        [JfDeskFake]::Keys.Enqueue((Get-TestKey 'A' -Char 'a'))
        Test-JfStopKey | Should -BeFalse
        [JfDeskFake]::Keys.Enqueue((Get-TestKey 'C' -Control))
        Test-JfStopKey | Should -BeTrue
        $script:Desk.Quit | Should -BeFalse
        [JfDeskFake]::Keys.Enqueue((Get-TestKey 'Q' -Control))
        Test-JfStopKey | Should -BeTrue
        $script:Desk.Quit | Should -BeTrue
    }
}

Describe 'Settings page' {
    BeforeAll {
        Mock Get-JfDeskWindow { $script:TestWindow }
        function Open-TestSetting {
            param([string]$Key)
            $script:Desk.Tabs += @{ Id = 'Settings'; Kind = 'Settings'; Title = 'Settings' }
            Open-JfDeskTab -Index 3
            $page = $script:Desk.Pages[-1]
            for ($p = 0; $p -lt $page.Parts.Count; $p++) {
                for ($i = 0; $i -lt $page.Parts[$p].Items.Count; $i++) {
                    if ($page.Parts[$p].Items[$i].Key -eq $Key) { $page.At = $p; $page.Parts[$p].Index = $i }
                }
            }
            $page
        }
        function Get-TestSaved { param([string]$Key) (Read-JfConfig -Path $script:Jf.ConfigPath)[$Key] }
        function Add-TestKey { param([object[]]$Key) foreach ($one in $Key) { [JfDeskFake]::Keys.Enqueue($(if ($one -is [string]) { Get-TestKey $one } else { $one })) } }
        function Add-TestText { param([string]$Text) foreach ($char in $Text.ToCharArray()) { [JfDeskFake]::Keys.Enqueue((Get-TestKey "$char" -Char $char)) } }
    }
    BeforeEach {
        Initialize-TestDesk
        $script:Jf.ConfigPath = Join-Path $TestDrive "settings-$([guid]::NewGuid().ToString('N')).json"
    }

    It 'shows the groups in their own order, with signing out last' {
        $page = Open-TestSetting 'Interface'
        $page.At | Should -Be 0
        $page.Parts.Name[0] | Should -Be 'Look'
        $page.Parts.Name[-1] | Should -Be 'Account'
        $page.Parts[-1].Items[-1].Kind | Should -Be 'SignOut'
        Show-JfDeskPage -Page $page
        $text = Get-TestText
        $text | Should -Match 'Interface\s+lists'
        $text | Should -Match 'Skipping'
        $text | Should -Match 'Intros\s+show a button'
        $text | Should -Match 'enter change'
    }

    It 'explains the setting on the bottom line of a narrow window' {
        Initialize-TestDesk -Width 80 -Height 24
        $page = Open-TestSetting 'SkipIntro'
        Show-JfDeskPage -Page $page
        Get-TestText | Should -Match 'press Enter in mpv to skip'
    }

    It 'moves through all groups as one list' {
        $page = Open-TestSetting 'Interface'
        $count = ($page.Parts | ForEach-Object { $_.Items.Count } | Measure-Object -Sum).Sum
        $seen = @(for ($i = 0; $i -lt $count; $i++) { (Get-JfDeskFocusItem $page).Text; Send-TestKey 'DownArrow' })
        @($seen | Select-Object -Unique).Count | Should -Be $count
        (Get-JfDeskFocusItem $page).Kind | Should -Be 'SignOut'
        $back = @(for ($i = 0; $i -lt $count; $i++) { (Get-JfDeskFocusItem $page).Text; if ($i -lt $count - 1) { Send-TestKey 'UpArrow' } })
        [array]::Reverse($back)
        $back | Should -Be $seen
    }

    It 'flips a switch with Enter and with Space' {
        $null = Open-TestSetting 'Fullscreen'
        Send-TestKey 'Enter'
        Get-TestSaved 'Fullscreen' | Should -BeTrue
        Send-TestKey (Get-TestKey 'Spacebar' -Char ' ')
        Get-TestSaved 'Fullscreen' | Should -BeFalse
    }

    It 'offers the choices, starting at the current one' {
        $null = Open-TestSetting 'SkipIntro'
        Add-TestKey 'DownArrow', 'Enter'
        Send-TestKey 'Enter'
        Get-TestSaved 'SkipIntro' | Should -Be 'Auto'
        Add-TestKey 'Escape'
        Send-TestKey 'Enter'
        Get-TestSaved 'SkipIntro' | Should -Be 'Auto'
    }

    It 'keeps an unusual number from the config file among the choices' {
        $script:Jf.Config.SubtitleSize = 110
        $null = Open-TestSetting 'SubtitleSize'
        Add-TestKey 'Enter'
        Send-TestKey 'Enter'
        Get-TestSaved 'SubtitleSize' | Should -Be 110
        Get-TestText | Should -Match '110%'
    }

    It 'asks again for a text that is not possible, and an empty text restores the default' {
        $null = Open-TestSetting 'SubtitleLanguages'
        Add-TestText 'hungarian'
        Add-TestKey 'Enter'
        Add-TestKey (@('Backspace') * 6)
        Add-TestText ',en'
        Add-TestKey 'Enter'
        Send-TestKey 'Enter'
        Get-TestSaved 'SubtitleLanguages' | Should -Be 'hun,en'
        Get-TestText | Should -Match 'two or three letters'
        Add-TestKey (Get-TestKey 'Backspace' -Control), 'Enter'
        Send-TestKey 'Enter'
        Get-TestSaved 'SubtitleLanguages' | Should -BeExactly ''
    }

    It 'adds and removes mpv options' {
        $null = Open-TestSetting 'MpvExtraArgs'
        Add-TestKey 'Enter'
        Add-TestText '--speed=1.25'
        Add-TestKey 'Enter', 'Enter'   # the option, then Done
        Send-TestKey 'Enter'
        Get-TestSaved 'MpvExtraArgs' | Should -Be @('--speed=1.25')
        Add-TestKey 'DownArrow', 'Enter', 'Enter'
        Send-TestKey 'Enter'
        @(Get-TestSaved 'MpvExtraArgs').Count | Should -Be 0
    }

    It 'applies the accent color at once' {
        $null = Open-TestSetting 'AccentColor'
        Add-TestKey 'DownArrow', 'Enter'
        Send-TestKey 'Enter'
        $script:Desk.Style.Selected | Should -Match '48;2;170;92;195'
        foreach ($color in (Get-JfSettingList | Where-Object Key -EQ 'AccentColor').Option.Value) {
            $script:Jf.Config.AccentColor = $color
            { Sync-JfDeskColor } | Should -Not -Throw
        }
    }

    It 'closes the pages to switch to the lists, also when Lists was already saved' {
        $null = Open-TestSetting 'Interface'
        Add-TestKey 'Enter'
        Send-TestKey 'Enter'
        $script:Desk.Quit | Should -BeTrue
        $script:Desk.Switch | Should -BeTrue
        Get-TestSaved 'Interface' | Should -Be 'Lists'
    }

    It 'signs out only after a yes' {
        Mock Invoke-JfLogout { }
        $page = Open-TestSetting 'Interface'
        $page.At = $page.Parts.Count - 1
        $page.Parts[-1].Index = 1
        Add-TestKey 'Enter'
        Send-TestKey 'Enter'
        Should -Invoke Invoke-JfLogout -Times 0
        $script:Desk.Quit | Should -BeFalse
        Add-TestKey 'UpArrow', 'Enter'
        Send-TestKey 'Enter'
        Should -Invoke Invoke-JfLogout -Times 1 -Exactly
        $script:Desk.Quit | Should -BeTrue
    }

    It 'is not searched or marked watched by accident' {
        $null = Open-TestSetting 'Interface'
        Mock Invoke-JfApi { }
        Send-TestKey (Get-TestKey 'W' -Control)
        Should -Invoke Invoke-JfApi -Times 0
        Send-TestKey (Get-TestKey 'Oem2' -Char '/')
        $script:Desk.Pages[-1].Kind | Should -Be 'Search'
    }
}

Describe 'Hidden spoilers' {
    It 'shows neither the scene nor the story of an unwatched episode, until it was watched' {
        Mock Get-JfDeskWindow { $script:TestWindow }
        Initialize-TestDesk
        $script:Jf.Config.HideSpoilers = $true
        $more = @{ Overview = 'The butler did it.'; SeriesId = 's1'; SeriesPrimaryImageTag = 'ts'; ParentThumbItemId = 's1'; ParentThumbImageTag = 'tt'; ImageTags = [pscustomobject]@{ Primary = 'te' } }
        $item = Get-TestItem -Type Episode -Id 'e1' -More $more
        $shape = [pscustomobject]@{ Columns = 10; Rows = 5 }
        Get-JfDeskPicture -Item $item -Kind Still -Shape $shape | Should -Match '/Items/s1/Images/Thumb'
        Get-JfDeskPicture -Item $item -Kind Poster -Shape $shape | Should -Match '/Items/s1/Images/Primary'
        Get-JfDeskStory -Item $item -Width 80 -Lines 3 | Should -Match 'is hidden until'
        $item | Add-Member -NotePropertyName UserData -NotePropertyValue ([pscustomobject]@{ Played = $true })
        Get-JfDeskPicture -Item $item -Kind Still -Shape $shape | Should -Match '/Items/e1/Images/Primary'
        Get-JfDeskStory -Item $item -Width 80 -Lines 3 | Should -Match 'butler'
    }
}

Describe 'Marking watched' {
    BeforeAll {
        Mock Get-JfDeskWindow { $script:TestWindow }
        Mock Get-JfFeed { }
        # Like the server: watched titles are not in the list.
        Mock Get-JfDeskLatest { 1..3 | Where-Object { "new$_" -ne $script:TestWatched } | ForEach-Object { Get-TestItem -Id "new$_" -Name "New $_" -More @{ UserData = [pscustomobject]@{ Played = $false } } } }
        Mock Update-JfScreenItem { $Item.UserData.Played = -not $Item.UserData.Played }
        Mock Invoke-JfApi { }
    }
    BeforeEach {
        Initialize-TestDesk
        $script:TestWatched = ''
        Open-JfDeskTab -Index 0
        $home1 = $script:Desk.Pages[-1]
        Invoke-TestLoad $home1
        $home1.At = 3
        $watched = Get-TestKey 'W' -Control
    }

    It 'keeps the item under the focus, so that pressing it again undoes the same item' {
        Send-TestKey $watched
        $script:TestWatched = 'new1'
        $home1.Stale | Should -BeFalse
        Send-TestKey $watched
        Should -Invoke Invoke-JfApi -Times 1 -Exactly -ParameterFilter { $Method -eq 'POST' -and $Path -eq '/UserPlayedItems/new1' }
        Should -Invoke Invoke-JfApi -Times 1 -Exactly -ParameterFilter { $Method -eq 'DELETE' -and $Path -eq '/UserPlayedItems/new1' }
        Should -Invoke Invoke-JfApi -Times 2 -Exactly
    }

    It 'loads the home page again after coming back to it' {
        Send-TestKey $watched, 'Tab', 'Escape'
        $home1.Stale | Should -BeTrue
        Sync-JfDeskPage -Page $home1
        $home1.Stale | Should -BeFalse
        $home1.Later | Should -BeFalse
    }

    It 'changes nothing with -NoSync' {
        $script:Jf.Run.NoSync = $true
        Send-TestKey $watched
        Should -Invoke Invoke-JfApi -Times 0
        Get-TestText | Should -Match 'Nothing was changed on the server'
    }

    It 'asks before marking a whole series, with Cancel chosen' {
        $series = Get-TestItem -Type Series -Name 'Show' -Id 'ser1' -More @{ UserData = [pscustomobject]@{ Played = $false } }
        [JfDeskFake]::Keys.Enqueue((Get-TestKey 'Enter'))
        Switch-JfDeskWatched -Item $series
        Should -Invoke Invoke-JfApi -Times 0
        foreach ($key in 'UpArrow', 'Enter') { [JfDeskFake]::Keys.Enqueue((Get-TestKey $key)) }
        Switch-JfDeskWatched -Item $series
        Should -Invoke Invoke-JfApi -Times 1 -Exactly
    }
}

Describe 'Playing from a page' {
    BeforeAll {
        Mock Get-JfDeskWindow { $script:TestWindow }
        Mock Get-JfItem { Get-TestItem -Type Episode -Id $Id -Name "Episode $Id" -More @{ SeriesId = 's'; RunTimeTicks = 1000L; UserData = [pscustomobject]@{ PlaybackPositionTicks = 300L; Played = $false } } }
        Mock Get-JfPlaybackInfo { [pscustomobject]@{ Source = 'x' } }
        Mock Get-JfAround { [pscustomobject]@{ Previous = $null; Next = $(if ($Item.Id -eq 'e1') { Get-TestItem -Type Episode -Id 'e2' }) } }
        Mock Sync-JfDeskWatched { }
        Mock Invoke-JfPlayer { [pscustomobject]@{ Played = $true; Finished = $script:TestFinished } }
    }
    BeforeEach {
        Initialize-TestDesk
        $script:TestFinished = $true
        $episode = Get-TestItem -Type Episode -Id 'e1'
    }

    It 'resumes where it was, or starts over when asked' {
        $script:TestFinished = $false
        Invoke-JfDeskPlay -Item $episode
        Should -Invoke Invoke-JfPlayer -Times 1 -Exactly -ParameterFilter { $StartTicks -eq 300 }
        Invoke-JfDeskPlay -Item $episode -FromStart
        Should -Invoke Invoke-JfPlayer -Times 1 -Exactly -ParameterFilter { $StartTicks -eq 0 }
    }

    It 'offers the next episode after one that was finished' {
        [JfDeskFake]::Keys.Enqueue((Get-TestKey 'Enter'))
        Invoke-JfDeskPlay -Item $episode
        Should -Invoke Invoke-JfPlayer -Times 2 -Exactly
        Should -Invoke Sync-JfDeskWatched -Times 2 -Exactly
    }

    It 'starts it by itself with AutoplayNext' {
        $script:Jf.Config.AutoplayNext = $true
        $script:Jf.Config.AutoplayCountdownSeconds = 1
        Invoke-JfDeskPlay -Item $episode
        Should -Invoke Invoke-JfPlayer -Times 2 -Exactly
    }

    It 'goes on without a question when the countdown is 0' {
        $script:Jf.Config.AutoplayNext = $true
        $script:Jf.Config.AutoplayCountdownSeconds = 0
        Mock Show-JfDeskDialog { -1 }
        Invoke-JfDeskPlay -Item $episode
        Should -Invoke Invoke-JfPlayer -Times 2 -Exactly
        Should -Invoke Show-JfDeskDialog -Times 0
    }

    It 'asks if you are still watching after a number of episodes in a row' {
        $script:Jf.Config.AutoplayNext = $true
        $script:Jf.Config.StillWatchingAfter = 1
        Mock Show-JfDeskDialog { -1 }
        Invoke-JfDeskPlay -Item $episode
        Should -Invoke Invoke-JfPlayer -Times 1 -Exactly
        Should -Invoke Show-JfDeskDialog -Times 1 -Exactly -ParameterFilter { $Title -like 'Are you still watching?*' -and $Seconds -eq 0 }
    }

    It 'follows the resume setting, but a Resume button always resumes' {
        $script:TestFinished = $false
        $script:Jf.Run.ResumeMode = 'Never'
        Invoke-JfDeskPlay -Item $episode
        Should -Invoke Invoke-JfPlayer -Times 1 -Exactly -ParameterFilter { $StartTicks -eq 0 }
        Invoke-JfDeskPlay -Item $episode -Resume
        Should -Invoke Invoke-JfPlayer -Times 1 -Exactly -ParameterFilter { $StartTicks -eq 300 }
        $script:Jf.Run.ResumeMode = 'Ask'
        [JfDeskFake]::Keys.Enqueue((Get-TestKey 'Escape'))
        Invoke-JfDeskPlay -Item $episode
        Should -Invoke Invoke-JfPlayer -Times 2 -Exactly
    }

    It 'goes back to the page after stopping halfway' {
        $script:TestFinished = $false
        Invoke-JfDeskPlay -Item $episode
        Should -Invoke Invoke-JfPlayer -Times 1 -Exactly
        $script:Desk.Dirty | Should -Be 'Clear'
    }

    It 'does nothing for a library or an empty place' {
        Invoke-JfDeskPlay -Item $null
        Invoke-JfDeskPlay -Item $script:Desk.Libraries[0]
        Should -Invoke Invoke-JfPlayer -Times 0
    }
}

Describe 'Pictures' {
    BeforeAll {
        $types = if ('JfDeskPaint' -as [type]) { 'ready' } else { Add-Type -TypeDefinition (Get-JfDeskSource) -PassThru }
        $paint = 'JfDeskPaint' -as [type]

        # A grey PNG of 8 by 12, made by hand: signature, IHDR, IDAT, IEND.
        function Get-TestPng {
            $chunk = {
                param([string]$Type, [byte[]]$Data)
                $length = [BitConverter]::GetBytes([int]$Data.Length)
                [array]::Reverse($length)
                [byte[]]($length + [Text.Encoding]::ASCII.GetBytes($Type) + $Data + (0, 0, 0, 0))
            }
            $raw = [byte[]]@(foreach ($row in 1..12) { 0; foreach ($n in 1..24) { 200 } })
            $packed = [IO.MemoryStream]::new()
            $zip = [IO.Compression.ZLibStream]::new($packed, [IO.Compression.CompressionLevel]::Optimal, $true)
            $zip.Write($raw, 0, $raw.Length)
            $zip.Dispose()
            [byte[]]((0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A) + (& $chunk 'IHDR' ([byte[]](0, 0, 0, 8, 0, 0, 0, 12, 8, 2, 0, 0, 0))) + (& $chunk 'IDAT' $packed.ToArray()) + (& $chunk 'IEND' ([byte[]]@())))
        }
        $png = Get-TestPng

        # Counts the lines that have a pixel, by reading the sixel text.
        function Get-TestRow {
            param([byte[]]$Sixel)
            $text = [Text.Encoding]::ASCII.GetString($Sixel)
            $strip = 0
            $last = 0
            foreach ($line in ($text.Substring($text.IndexOf('#')).Replace("$e\", '') -split '-')) {
                $bits = 0
                foreach ($c in ($line -replace '#[\d;]+|!\d+', '').ToCharArray()) { if ([int]$c -ge 63 -and [int]$c -le 126) { $bits = $bits -bor ([int]$c - 63) } }
                for ($b = 0; $b -lt 6; $b++) { if ($bits -band (1 -shl $b)) { $last = $strip * 6 + $b + 1 } }
                $strip++
            }
            $last
        }
    }

    It 'paints a picture in exactly the size of its place' {
        $text = [Text.Encoding]::ASCII.GetString($paint::Paint($png, 'Poster', 40, 60, 0))
        $text | Should -Match '"1;1;40;60'
        Get-TestRow ($paint::Paint($png, 'Poster', 40, 60, 0)) | Should -Be 60
    }

    It 'draws a progress bar only when there is progress' {
        $blue = '#\d+;2;0;64;8\d'
        [Text.Encoding]::ASCII.GetString($paint::Paint($png, 'Wide', 60, 40, 50)) | Should -Match $blue
        [Text.Encoding]::ASCII.GetString($paint::Paint($png, 'Wide', 60, 40, 0)) | Should -Not -Match $blue
    }

    It 'cuts a picture off after <Rows> rows' -ForEach @(@{ Rows = 20 }, @{ Rows = 40 }, @{ Rows = 24 }) {
        $cut = $paint::Clip($paint::Paint($png, 'Poster', 40, 60, 0), $Rows)
        Get-TestRow $cut | Should -Be $Rows
        [Text.Encoding]::ASCII.GetString($cut) | Should -BeLike "*$e\"
    }

    It 'loads pictures in the background, and gives up on broken ones' {
        $file = Join-Path $TestDrive 'web'
        $listener = [System.Net.HttpListener]::new()
        $port = Get-Random -Minimum 20000 -Maximum 60000
        $listener.Prefixes.Add("http://localhost:$port/")
        $listener.Start()
        $loader = ('JfDeskLoader' -as [type])::new([System.Net.Http.HttpClient]::new(), 2, 10)
        try {
            $good = "Poster|40|60|0|http://localhost:$port/good"
            $bad = "Poster|40|60|0|http://localhost:$port/bad"
            $loader.Want([string[]]@($good, $bad))
            foreach ($n in 1..2) {
                $wait = $listener.GetContextAsync()
                $wait.Wait(5000) | Should -BeTrue
                $context = $wait.Result
                $data = if ($context.Request.Url.AbsolutePath -eq '/good') { $png } else { [byte[]](1, 2, 3) }
                $context.Response.OutputStream.Write($data, 0, $data.Length)
                $context.Response.Close()
            }
            for ($n = 0; $n -lt 100 -and -not ($loader.Has($good) -and $loader.HasFailed($bad)); $n++) { Start-Sleep -Milliseconds 20 }
            $loader.Has($good) | Should -BeTrue
            $loader.HasFailed($bad) | Should -BeTrue
            $loader.Get($bad) | Should -BeNullOrEmpty
        }
        finally {
            $loader.Dispose()
            $listener.Close()
        }
    }
}
