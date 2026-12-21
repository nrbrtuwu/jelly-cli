# Manual checklist

Checks against a real Jellyfin server. Run them from the folder with `jf.ps1`, and replace the names with something from your library.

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

## Moving on

- [ ] **Queue:** run `.\jf.ps1 "show name" -s 1 -e 3-5`. The three episodes play in order, then the menu opens.
- [ ] **Autoplay:** turn on "Autoplay next episode" and finish an episode. The countdown runs and the next one starts.
- [ ] **Watched toggle:** press `Ctrl+W` on an episode twice. The ✓ appears and disappears, here and on the web page.
- [ ] **Download:** run `.\jf.ps1 "show name" -s 1 -e 1-2 -d` twice. The second run says "2 already there".
