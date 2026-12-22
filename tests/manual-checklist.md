# Manual checklist

Checks against a real Jellyfin server. Run them from the folder with `jf.ps1`, and replace the names with something from your library.

## Installing

- [ ] **Install:** run `powershell -ExecutionPolicy Bypass -File .\install.ps1`. Every line says "ok", and `jf` starts in a new tab from any folder.
- [ ] **Choosing the look:** the installer asks for lists or desktop. `jf` opens with the one you chose. Run it again and press `Enter`: the choice stays.
- [ ] **Uninstall:** run `.\install.ps1 -Uninstall`. `jf` is not recognized in a new tab. Install it again afterwards.

## Signing in

- [ ] **Quick Connect:** run `.\jf.ps1 -Login`, choose 1 and approve the code in another app. It says "Signed in as ...".
- [ ] **Password:** run `.\jf.ps1 -Login` and choose 2. It says "Signed in as ...".
- [ ] **Wrong password:** it says "wrong username or password" and asks again.
- [ ] **Revoked token:** delete jf-cli under Dashboard > Devices, then run `.\jf.ps1`. It asks you to sign in and then carries on.
- [ ] **Sign out:** run `.\jf.ps1 -Logout`. jf-cli disappears from Dashboard > Devices.
- [ ] **Unreachable server:** disconnect from the network and run `.\jf.ps1`. You get one clear line, no stack trace.

## Finding things

- [ ] **Accents:** search for a title with characters such as `é` or `日本`. The list shows them correctly.
- [ ] **One season:** open a show with a single season. It goes straight to the episodes.
- [ ] **Specials:** open a show with Specials. They are listed as "Specials", and disappear when "Show Specials" is off.

- [ ] **Posters:** browse a library in a window about 120 characters wide. The poster appears beside the title and changes as you move, and nothing is left behind when you press `?`, open an item or go back.
- [ ] **Scenes:** open an episode list. Each episode shows its own picture above the text.

## Desktop interface

- [ ] **Switching:** in Settings, change Interface to "desktop, with posters". The pages open at once, and `jf` in a new tab opens them too. Change it back in the Settings tab: the lists open.
- [ ] **Once:** `jf -i Desktop` and `jf -i Lists` work whatever the setting is.
- [ ] **Settings tab:** change a switch, a choice and a text. The lists show the same values.
- [ ] **Home:** run `jf -i Desktop` in a window of about 120 by 30. The rows match the Jellyfin home page, and the posters fill in within a second or two.
- [ ] **Moving:** hold an arrow key down in a library. The page keeps up, and nothing is left behind.
- [ ] **Search:** press `/` and type part of a title. The results appear when you pause.
- [ ] **Mouse:** click a poster and a tab, and turn the wheel.
- [ ] **Watched toggle:** press `Ctrl+W` twice on a movie under "Recently Added". Only that movie changes, and it stays in place.
- [ ] **Playing:** play an episode to the end. It offers the next one, and the home page is up to date afterwards.
- [ ] **Resizing:** make the window larger, smaller and very small. The page adapts, or asks for a larger window.
- [ ] **Quitting:** press `Ctrl+Q`. The terminal looks as it did before.

## Playing

- [ ] **Resume, Ask:** play something you are partway through. It offers "Resume from ...".
- [ ] **Resume, Always and Never:** add `-Resume Always`, then `-Resume Never`. It starts without asking, at the right place.
- [ ] **Stop halfway:** stop at about 50%. The Jellyfin web page shows the progress.
- [ ] **Watch to the end:** the web page shows it as watched, and Next Up moves to the next episode.
- [ ] **External subtitles:** play something with a separate subtitle file. mpv lists it under its real name.
- [ ] **Audio language:** set `AudioLanguages` and play something with several audio tracks. The right one plays.
- [ ] **Ctrl+C:** press it in the terminal while something plays. mpv closes and the menu opens.
- [ ] **`-NoSync`:** play a few minutes with it. The web page shows no change.
- [ ] **`-Quality 2M`:** the dashboard shows the stream as transcoding.
- [ ] **Skip button:** play an episode with an intro. The button appears when the intro starts, stays readable when you move the mouse and the controls show up, and `Enter` in mpv jumps to its end.
- [ ] **Automatic skipping:** set intros and credits to "skip automatically". Both are skipped, and the episode shows as watched on the web page.
- [ ] **Going back:** after a skipped intro, go back into it with the left arrow key. It plays.
- [ ] **Volume:** change the volume in mpv, and play something else. It starts with the same volume.
- [ ] **Subtitles off:** turn off "Show subtitles". mpv starts without them, and `j` turns them on.
- [ ] **Hide spoilers:** turn it on. An unwatched episode shows no description and no scene.

## Moving on

- [ ] **Queue:** run `.\jf.ps1 "show name" -s 1 -e 3-5`. The three episodes play in order, then the menu opens.
- [ ] **Autoplay:** turn on "Autoplay next episode" and finish an episode. The countdown runs and the next one starts.
- [ ] **Watched toggle:** press `Ctrl+W` on an episode twice. The ✓ appears and disappears, here and on the web page.
- [ ] **Download:** run `.\jf.ps1 "show name" -s 1 -e 1-2 -d` twice. The second run says "2 already there".
