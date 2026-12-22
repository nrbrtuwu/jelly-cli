# jelly-cli (`jf`)

Search your own Jellyfin server from the terminal, pick a show, season and episode (or a movie) with fzf, and play it in mpv. Resume points and watched state go back to Jellyfin, so your other devices stay in sync.

It has two looks. The installer asks which one you want, and you can switch at any time in [Settings](#settings).

**Lists:** quick fzf menus that you filter by typing.

![A list of shows, with the poster and description of the selected one beside it](docs/images/lists.png)

**Desktop:** full-screen pages with posters, like [Jellyfin's desktop app](#desktop-interface).

![The home page, with rows of pictures for the libraries, Next Up and recently added movies](docs/images/desktop-home.png)

`jf` is a PowerShell script, `jf.ps1`; the second look is in `jf-desktop.ps1`. It needs no PowerShell modules.

```powershell
jf                        # main menu
jf "show name"            # search
jf "show name" -s 2 -e 5  # play season 2, episode 5
jf -c                     # continue watching
```

## Requirements

- **PowerShell 7.4 or newer** (`pwsh`). Windows PowerShell 5.1 cannot run it.
- **mpv**, which plays the video.
- **fzf**, for the menus. Without it, `jf` falls back to numbered lists. fzf 0.51 or newer is needed for the preview pane, and 0.66 for posters.
- **Jellyfin 10.9 or newer.**

It is developed and tested on Windows 11. The code has branches for Linux and macOS, but they have not been tested on a real machine.

## Install

Get the whole folder, open a terminal in it, and run:

```powershell
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

This works in any shell, also before PowerShell 7 is installed. It:

- looks for PowerShell 7, mpv and fzf, including copies that are not on PATH (Scoop, winget, Chocolatey, Program Files), and offers to install **only what is missing**. It uses Scoop if you have it, otherwise winget, and asks before each one.
- creates a small launcher, `jf.cmd`, in `%USERPROFILE%\.local\bin`, and adds that folder to your PATH if needed. After that, `jf` works in every folder, in PowerShell and in Command Prompt.
- adds `jf` to your PowerShell 7 profile, so `Tab` completes its options there.
- asks which look you want: lists or desktop. `Enter` keeps the current one. To skip the question, add `-Interface Lists` or `-Interface Desktop`.

`-ExecutionPolicy Bypass` only applies to that one command. To run `jf` itself, Windows must allow your own scripts; the installer tests this and tells you what to do if it does not.

**Moved the folder?** Run the same command again in the new place.

**To remove it,** run this. Your settings, downloads, mpv and fzf stay:

```powershell
.\install.ps1 -Uninstall
```

### By hand (also for Linux and macOS)

1. Install PowerShell 7, mpv and fzf, for example with [Scoop](https://scoop.sh):

   ```powershell
   scoop install pwsh fzf
   scoop bucket add extras
   scoop install mpv
   ```

   or with winget:

   ```powershell
   winget install --id Microsoft.PowerShell --exact
   winget install --id junegunn.fzf --exact
   winget install --id shinchiro.mpv --exact
   ```

2. Put `jf.ps1` and `jf-desktop.ps1` in a folder. Then add that folder to your PATH, or add this line to your profile (`notepad $PROFILE`):

   ```powershell
   Set-Alias jf "C:\path\to\jf.ps1"
   ```

3. On Windows, if you downloaded the file with a browser, unblock it. The execution policy must be `RemoteSigned` or looser:

   ```powershell
   Unblock-File .\jf.ps1
   Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
   ```

## First run

```powershell
jf -Login
```

`jf` asks for the server URL and offers two ways to sign in:

- **Quick Connect:** `jf` shows a code. Approve it in a Jellyfin app where you are already signed in, under your user settings > Quick Connect. You type no password. This option only appears if the server has it turned on.
- **Username and password:** the password is only used for that one request. It is never saved or logged.

## Usage

| Option | Short | What it does |
|---|---|---|
| `-Query <text>` | | Search straight away. The name can be left out: `jf one piece` |
| `-Continue` | `-c` | Continue Watching |
| `-NextUp` | `-n` | Next Up |
| `-Latest` | `-r` | Recently Added |
| `-Browse` | `-b` | Pick a library and browse it |
| `-Season <number>` | `-s` | With a search: open this season (`0` = Specials) |
| `-Episode <number or range>` | `-e` | With a search: play `5`, `5-8`, or `5-` (to the end) |
| `-Download` | `-d` | Download instead of playing |
| `-Interface <Lists\|Desktop>` | `-i` | Use this look for this run |
| `-Quality <bitrate>` | `-q` | Play a converted stream, for example `4M` or `1500k`, or `original` |
| `-Resume <Ask\|Always\|Never>` | `-rm` | Override the resume setting for this run |
| `-NoSync` | `-ns` | Save no progress or watched state on the server |
| `-Login` | `-li` | Sign in, even if a token is saved |
| `-Logout` | `-lo` | Revoke the token on the server and forget it |
| `-Server <url>` | `-sv` | Use and remember another server |
| `-Insecure` | `-k` | Skip certificate checks for this run |
| `-Trace` | `-t` | Show every API call and keep mpv's log |
| `-Version` | `-v` | Show the version |

More examples:

```powershell
jf "show name" -s 1 -e 1-12 -d    # download season 1, episodes 1 to 12
jf "movie name" -q 4M             # stream at 4 Mbit/s
jf -c -Resume Always              # continue without being asked
Get-Help .\jf.ps1 -Full           # full help, from the folder of the script
```

If you use `-e` without `-s` and several seasons have that episode number, `jf` asks which season you mean.

## Keys in the menus

Type to filter a list.

| Key | Where | What it does |
|---|---|---|
| `Enter` | everywhere | Open or play |
| `Esc` | everywhere | Back one level; on the first screen, quit |
| `?` | lists with a preview | Show or hide the preview |
| `Tab` | episodes | Mark several; `Enter` plays them in order |
| `Ctrl+R` | episodes | Play from the start, ignoring the resume point |
| `Ctrl+W` | episodes, movies | Mark as watched or unwatched |
| `Ctrl+W` | series | Mark the whole series as watched (asks first) |
| `Ctrl+D` | episodes, movies | Download |

While something plays, `q` in mpv or `Ctrl+C` in the terminal stops it. `Enter` in mpv [skips an intro or the credits](#skipping-intros-and-credits). A menu then offers the next episode, replay, the previous episode and more.

## Settings

Change these under **Settings**, in the main menu or in the last tab of the desktop interface. Both use the same settings. You can also edit the config file:

- Windows: `%APPDATA%\jf-cli\config.json`
- Linux and macOS: `$XDG_CONFIG_HOME/jf-cli/config.json`, or `~/.config/jf-cli/config.json`

| Key | Default | Meaning |
|---|---|---|
| `AudioLanguages` | `""` | Preferred audio, most wanted first, such as `"jpn,eng"` |
| `SubtitleLanguages` | `""` | Preferred subtitles, such as `"hun,eng"` |
| `ShowSubtitles` | `true` | Start with subtitles. When off, `j` in mpv still turns them on |
| `SubtitleSize` | `100` | Size of the subtitles in percent (50 to 300) |
| `Interface` | `"Lists"` | `Lists` or `Desktop`, see [Desktop interface](#desktop-interface) |
| `ResumeMode` | `"Ask"` | `Ask`, `Always` or `Never` |
| `SkipIntro` | `"Ask"` | `Ask` (a button), `Auto` or `Off`, see [Skipping](#skipping-intros-and-credits) |
| `SkipRecap` | `"Ask"` | The same for "previously on" |
| `SkipCredits` | `"Ask"` | The same for the credits, and for the preview of the next episode |
| `AutoplayNext` | `false` | Start the next episode after a countdown |
| `AutoplayCountdownSeconds` | `5` | Length of that countdown |
| `StillWatchingAfter` | `0` | Autoplay stops and asks after this many episodes in a row; `0` for never |
| `Quality` | `"original"` | `original`, or a bitrate such as `"4M"` for a slow connection |
| `Fullscreen` | `false` | Start mpv in full screen |
| `RememberVolume` | `true` | Start mpv with the volume you used last |
| `Volume` | `-1` | That volume; `jf` changes it by itself |
| `SyncIntervalSeconds` | `10` | How often progress is saved |
| `ShowSpecials` | `true` | Show Specials |
| `ShowPosters` | `true` | Show posters in the preview of the lists, see [Posters](#posters) |
| `HideSpoilers` | `false` | Hide the description and picture of episodes you have not watched yet |
| `AccentColor` | `"Blue"` | Desktop interface: `Blue`, `Purple`, `Pink`, `Red`, `Orange` or `Green` |
| `AsciiOnly` | `false` | Use plain symbols, for fonts without ✓ ▶ · |
| `DownloadDir` | `"~/Videos/jf-cli"` | Where downloads go |
| `MpvPath` | `""` | Path of mpv; empty means find it automatically |
| `MpvExtraArgs` | `[]` | Extra mpv options, such as `["--fullscreen"]` |
| `FzfExtraArgs` | `[]` | Extra fzf options, such as `["--color=light"]` |

The file also holds `ServerUrl`, `UserId`, `UserName`, `DeviceId`, `AccessToken` and `TokenProtection`. `jf` manages those itself.

**Your access token:** on Windows it is encrypted for your Windows user (DPAPI), so the file is useless on another PC. On Linux and macOS it is stored as plain text in a file only you can read (`chmod 600`).

These environment variables override the config and are never saved to it:

| Variable | Meaning |
|---|---|
| `JF_SERVER` | Server URL |
| `JF_TOKEN` | A user's access token (not a server API key) |
| `JF_CONFIG` | Full path of another config file |

## Posters

The preview pane shows the poster of a movie, series or season, and a scene from each episode in an episode list. They load in the background, so you can keep moving through the list.

![A list of episodes, with a scene from the selected one above its description](docs/images/lists-episodes.png)

This needs a terminal that can show images (sixel). `jf` asks the terminal, and shows only text if it cannot:

- **Windows:** the Terminal app, version 1.22 or newer.
- **Elsewhere:** for example WezTerm, foot or iTerm2 (not tested).

The window must be at least about 100 characters wide and 23 lines high. To turn posters off, use "Show posters" in Settings.

## Desktop interface

This look resembles Jellyfin's desktop app: a home page with rows of posters, libraries as walls of posters, pages with a backdrop, story and credits, and search results that appear while you type.

![The page of a show, with its poster, a large picture, the story and its seasons](docs/images/desktop-series.png)

- **Always:** choose it in the installer, or open Settings and change **Interface**. `jf` switches at once and starts that way from then on. In the desktop interface, Settings is the last tab; change **Interface** there to go back.
- **Once:** `jf -i Desktop`, or `jf -i Lists`.

`jf "show name"` opens its search page. The options for lists, downloads and episodes (`-c`, `-n`, `-r`, `-b`, `-s`, `-e`, `-d`) and `-Trace` always use the lists.

| Key | What it does |
|---|---|
| Arrow keys | Move; from the top row, `Up` goes to the tabs |
| `Enter` | Open |
| `Space` | Play, or resume where you stopped |
| `Esc` or `Backspace` | Go back; on the home page, `Esc` quits |
| `Tab`, `Shift+Tab` | Next or previous tab |
| `/` or `Ctrl+F` | Search |
| A letter | In a library, jump to the first title with that letter |
| `Ctrl+W` | Mark watched or unwatched |
| `F5` | Load the page again |
| `Ctrl+C` | Stop mpv while something plays, otherwise quit |
| `Ctrl+Q` | Quit |

The mouse works too, on Windows: click to open, and turn the wheel to move.

It needs a terminal that can show images (see [Posters](#posters)) and a window of at least 80 by 24 characters. A larger window shows larger posters. In a terminal without images, `jf` says so and shows the lists. fzf is not used. Downloads and queues are only in the lists.

## Skipping intros and credits

While an intro, a recap or the credits play, a button appears at the bottom right of mpv for 10 seconds, just above the place where the controls show up. Press `Enter` to skip that part; this works until the part ends. In Settings you can have each of them skipped by itself, or turn the button off. If you go back into a part that was skipped, it plays.

Skipping the credits to the end counts as watching the episode to the end, so autoplay goes on with the next one.

`jf` gets the times from the server. This needs Jellyfin 10.10 or newer and a plugin there that finds them, such as [Intro Skipper](https://github.com/intro-skipper/intro-skipper). Without them, nothing is skipped. If an episode has no intro times, the line "Playing ..." in `jf` says so.

## Playback

- **Original quality:** by default mpv plays the original file, and the server converts nothing.
- **A lower quality** (in Settings, or with `-Quality`): the server converts the video to H.264 and AAC. That stream has one audio track, so set `AudioLanguages` to choose it. Picture-based subtitles (PGS, VobSub) are drawn into the video.
- **Watched state:** Jellyfin decides when something counts as watched, normally past 90%. If a video breaks off early, `jf` saves the position it really reached.
- **Your mpv config** still applies. `jf` only turns off mpv's own resume points, because Jellyfin keeps them. `MpvExtraArgs` win over what `jf` sets.

## Downloads

Files are saved like this:

```
<DownloadDir>/Show Name/Season 01/S01E03 - Episode Title.mkv
<DownloadDir>/Movies/Movie Name (2019).mkv
```

- Downloads are always the original file, without separate subtitle files.
- Files that are already there with the right size are skipped. A file with the same name and another size is replaced.
- An unfinished download has the extension `.part`. `jf` deletes it when a download fails or you press `Ctrl+C`.

## Troubleshooting

| Problem | What to do |
|---|---|
| `jf` is not recognized | Run `install.ps1`, then open a new terminal tab. |
| "cannot be run because it contained a #requires statement" | You are in Windows PowerShell 5.1. Start `pwsh`. |
| "running scripts is disabled on this system" | See step 3 of [By hand](#by-hand-also-for-linux-and-macos). |
| "mpv was not found" | Install mpv, or set `MpvPath`. |
| "TLS certificate check failed" | For a self-signed certificate, add `-Insecure`. Anyone between you and the server could then read your traffic, so only do this on a network you trust. |
| "Your session is no longer valid (401)" | Run `jf -Login`. |
| "Your account may not download from this server" | An administrator can allow it: Dashboard > Users > your user > "Allow media downloads". |
| "The server did not offer a converted stream" | Your account may not be allowed to transcode. Play without `-Quality`. |
| No posters | Make the window larger, and see [Posters](#posters) for the terminals and fzf version that work. |
| No skip button | If `jf` says "no intro times from the server", the server does not know them for that episode. Whoever runs the server can let the plugin analyze that season again, see [Skipping](#skipping-intros-and-credits). |
| Symbols show as boxes | Use a font with those symbols, or turn on "Plain ASCII symbols" in Settings. |
| Progress does not reach other devices | Check that you did not use `-NoSync`, then run with `-Trace` and look for failed calls to `/Sessions/Playing`. |
| Anything else | Run the same command with `-Trace`. It shows each API call and where mpv's log is. Tokens are removed from both. |

## Tests

The tests need Pester 5, and the lint check needs PSScriptAnalyzer:

```powershell
Invoke-Pester ./tests
Invoke-ScriptAnalyzer . -Recurse
```

They use no real server. For checks against your own, see [tests/manual-checklist.md](tests/manual-checklist.md).

## Not included

Music, live TV, photos and books, SyncPlay, being controlled from other Jellyfin apps, and switching between several users.

The easiest to add would be **several users**: the config would need one saved token per user and a menu to choose from. **Music** would be next, because mpv and progress reporting already work the same way for audio. SyncPlay and remote control would be the hardest, since they need a permanent connection to the server.
