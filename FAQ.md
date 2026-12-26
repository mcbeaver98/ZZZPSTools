# ZZZPSTools FAQ

Answers to problems players have run into. If yours isn't here, see "Reporting a problem" in [README.md](README.md).

---

## Windows says "Windows protected your PC" when I open ZZZPSTools

That's Microsoft Defender SmartScreen. ZZZPSTools isn't signed and is new to Microsoft, so SmartScreen calls it "an unrecognized app" (it hasn't found anything wrong with it). Click **More info**, then **Run anyway**. It asks once for each copy you download.

Windows then asks each time the game starts whether the patch's launcher (`remielle.exe`, or `kaysan.exe` on Kaysanrooms), "an app from an unknown publisher", may make changes to your device: click **Yes**. The patch needs administrator rights to start the game.

These two boxes are all a fresh Windows 11 PC showed in a test (Microsoft Defender on, Smart App Control in its usual evaluation mode), and Defender found nothing.

## Update ZZZPSTools didn't work

The version you have keeps working whatever the message says, and nothing else in the folder was changed.

- **"ZZZPSTools couldn't replace itself, so the version you have was kept":** antivirus software often stops a program that has just been downloaded, or moves it to quarantine. Look in Windows Security > Virus & threat protection > Protection history (or your antivirus's quarantine) for `ZZZPSTools.exe`, then try again. If it keeps happening, download the zip from the release page and unzip it over your ZZZPSTools folder instead.
- **"ZZZPSTools couldn't finish replacing itself":** the message names a file such as `ZZZPSTools.exe.old`. In your ZZZPSTools folder, delete `ZZZPSTools.exe` if it's there, rename that file back to `ZZZPSTools.exe`, then try again.
- **"The download didn't match the release GitHub lists":** the download was damaged on the way. Try again later. If it keeps happening, download the zip from the release page instead.
- **"can't be installed from inside ZZZPSTools":** that release has no zip ZZZPSTools can check. Download it from the release page instead.
- **"ZZZPSTools.exe couldn't be unpacked from the download":** the download was fine, but antivirus software most likely stopped the new `ZZZPSTools.exe` as it was unpacked. Check the quarantine or protection history as above, then try again.
- **The window didn't come back after updating, or `ZZZPSTools.exe` is gone:** antivirus software may have stopped the new program the first time it started. The window puts the version you had back by itself when it can, and says so. Otherwise, check the quarantine or protection history as above. Your previous version is still in the folder as `ZZZPSTools.exe.old` until ZZZPSTools next starts: rename it back to `ZZZPSTools.exe` to keep using it.

## Kaysanrooms says it needs Python 3

```
Kaysanrooms needs Python 3, and it isn't installed on this PC (the Microsoft Store's python shortcut doesn't count), so nothing was changed.
Install Python 3 from https://www.python.org/downloads/ and tick "Add python.exe to PATH" in its installer, then run Setup again.
```

`run` says the same with "to run" and "so nothing was started", and its second line ends "then run `ZZZPSTools run` again." The message names the server you picked, so with Kaysanrooms (no voices) it starts "Kaysanrooms (no voices) needs Python 3…". Kaysanrooms' file server is a Python program. The `python` shortcut the Microsoft Store puts on a PC isn't Python, so it doesn't count. Install Python 3 from python.org, tick "Add python.exe to PATH" in its installer, then run Setup (or `run`) again.

## Play says port 18080 is in use

```
Port 18080, needed by the file server, is already in use by python.exe (process 1234).
Close that program, then run `ZZZPSTools run` again. If it's remielle-dpsv.exe, remielle-sdksv.exe, remielle-gamesv.exe or python.exe, servers started some other way are still running.
```

Another program is already using a port Kaysanrooms needs; 18080 is its file server's. Close the program the first line names (close the Kaysanrooms servers if you started them some other way), then start again. In the window the line ends "then use Start servers and game again."; in the terminal, `run` says "then run `ZZZPSTools run` again."

## Setup says to use the game client this commit was made for

```
This Kaysanrooms commit works only with the CNBetaWin3.5.2 game whose GameAssembly.dll its author pinned, and the one in <your folder> is a different file, so nothing was changed.
Use the game client this commit was made for, or run Setup again and pick an older commit under Version > "An older commit..." that fits your game.
```

Some Kaysanrooms commits work with one exact game file, and yours is different (an older or newer client, or a changed file). Either use the game client that commit was made for, or run Setup again and, under Version, pick "An older commit..." and choose one that fits your game.

## Setup, Update or Play says "Smart App Control is on"

Smart App Control (Windows Security > App & browser control > Smart App Control settings) blocks every program that isn't signed or known to Microsoft, and ZZZPSTools builds the server and the patch on your PC, so nobody else has ever run them. With it on, Windows says "Part of this app has been blocked", and ZZZPSTools can't work. A fresh PC starts with it in evaluation, which blocks nothing, but Windows can switch it on by itself later, and then Play stops working.

To use ZZZPSTools, turn it off (once it's on, Windows doesn't offer evaluation again). Whether to do that is up to you: it guards against untrusted apps, and on older versions of Windows 11 it can't be turned back on without reinstalling Windows.

## Setup says "Can't download the list of versions"

```
Error: Can't download the list of versions, and there's no saved copy yet.
Error: Can't reach git.xeondev.com: something on this PC or network blocks it (it sends the site to 127.111.0.1). Antivirus web protection, such as Malwarebytes, or a router filter usually does this. Allow git.xeondev.com there, run `ipconfig /flushdns`, and try again.
The details are in ZZZPSTools.log. Send that file when asking for help.
```

Older versions of ZZZPSTools only said "Check your internet connection"; the steps below still find the blocked site.

Your internet usually works fine when you see this. More often, something on your PC or network is blocking one of the sites ZZZPSTools downloads from. The most common culprit is antivirus web protection, such as Malwarebytes.

ZZZPSTools downloads from these sites:
- **gitea.com:** the Battle-stats server and its patch;
- **git.xeondev.com:** the upstream Remielle server and its Thaumiel patch (unavailable for now; only an install already on Upstream uses it);
- **gitlab.com:** the Kaysanrooms server and its patch (ZZZPSTools keeps a local copy of that repo, because gitlab.com allows 60 web requests an hour);
- **ziglang.org:** Zig, which builds the server and the patch on your PC;
- **nodejs.org:** Node.js for the combat logger, only when it isn't on your PC: first to look up the newest version (before ZZZPSTools asks you), then for the download;
- **raw.githubusercontent.com and api.github.com:** the item names, and the check for a newer ZZZPSTools;
- **zzz.nanoka.cc, zzz.gachabase.net and endgame.moe:** names, rotations and pictures for the window, and the newest rotations' buff texts. If they can't be reached, the window does without them; nothing else stops.

### 1. Find which site is blocked

Paste this into PowerShell and press Enter:

```powershell
[Net.ServicePointManager]::SecurityProtocol = 'Tls12'; foreach ($u in 'https://git.xeondev.com/api/v1/repos/remielle/thaumiel/branches?limit=50','https://gitea.com/api/v1/repos/analytics.moe/analytics-server/branches?limit=50','https://raw.githubusercontent.com/mcbeaver98/ZZZPSTools/main/data/names.json','https://gitlab.com/na-group9403544/kaysanrooms','https://ziglang.org/download/index.json','https://nodejs.org/dist/index.json') { try { "$((Invoke-WebRequest $u -UseBasicParsing).StatusCode)  $u" } catch { "FAILED  $u  $($_.Exception.Message)" } }
```

- **200:** that site works.
- **FAILED:** that site is blocked or unreachable. Go on to step 2 with that site's name.

### 2. Check whether your PC gets a fake address for it

```powershell
Resolve-DnsName git.xeondev.com | Select-Object Name, IPAddress
```

Use the blocked site's name in place of `git.xeondev.com` if it's a different one.

- **A normal address** (for git.xeondev.com, one starting `104.21.`, `172.67.` or `2606:4700:`): the name is fine. Something blocks the connection itself, such as a firewall, a router, or your internet provider.
- **`127.x.x.x`, `0.0.0.0`, `::1` or an address starting `2001:db8:`:** the site is being blocked on purpose. Those addresses point at your own PC or nowhere, so the connection can't leave it. See step 3.

Asking a public DNS server directly (`Resolve-DnsName git.xeondev.com -Server 1.1.1.1`) can give the same fake answer, because some blockers catch every lookup. Changing your DNS server alone may therefore not help.

### 3. Find what's blocking it and allow the site

git.xeondev.com and gitea.com host game private servers, which some security filters treat as risky. The usual blockers are:
- **antivirus web protection,** e.g. Malwarebytes (below), or other antivirus "web shield" or "HTTPS scanning" features;
- **router security or parental controls,** in your router's app or settings page;
- **VPN apps and ad-blockers.**

To check whether it's your PC or your network, open https://git.xeondev.com/remielle/thaumiel on your phone over the same Wi‑Fi, then over mobile data.
- **Fails only on Wi‑Fi:** your router or network is blocking it.
- **Works on Wi‑Fi:** something on your PC is blocking it.

**If the network isn't yours** (school, work, family), ask whoever runs it to allow the site rather than going around the filter.

### Malwarebytes

Malwarebytes Web Protection blocks git.xeondev.com. To allow it:

1. Open Malwarebytes.
2. Go to **Detection History → Allow List** (in some versions, **Settings → Allow List**).
3. Click **Add → Allow a website → Add a URL** (or **Add a domain**).
4. Type `git.xeondev.com`, then click **Done**.
5. In PowerShell, clear Windows' memory of the blocked answer:
   ```powershell
   ipconfig /flushdns
   ```
6. Check that it worked. The address should now be a normal one (see step 2):
   ```powershell
   Resolve-DnsName git.xeondev.com | Select-Object Name, IPAddress
   ```
7. Run setup again:
   ```powershell
   .\ZZZPSTools setup
   ```

Allow the site rather than turning Web Protection off, because `update` needs the site too.

### The site works in PowerShell now, but not in my browser

ZZZPSTools doesn't use the browser, so setup works anyway. The browser is usually one of these:
- **"This site can't be reached":** the browser remembers the old blocked address. Close it completely and reopen it, or clear its host cache at `chrome://net-internals/#dns` (Chrome) or `edge://net-internals/#dns` (Edge).
- **A Malwarebytes Browser Guard page:** that browser extension has its own allow list. Allow the site from the extension's icon.

### Proxies and VPNs

- **Proxies:** ZZZPSTools doesn't use Windows' proxy setting. If your internet only works through a proxy, set it in the same PowerShell window before running ZZZPSTools:
  ```powershell
  $env:HTTPS_PROXY = "http://proxy-address:port"
  ```
- **VPNs:** a VPN works when it carries all of your PC's traffic. One that only sets itself up as a proxy won't be used.

## Setup or Update says a site "sent a web page instead of the file"

The site answered with a web page, usually a sign-in or "are you a robot" page, instead of the download. Nothing was changed. Wait a while and try again. If it keeps happening for days, the site has changed how it hands out files, and a newer ZZZPSTools is needed: see "Reporting a problem" in the README.

## Setup or Update says "The connection to ... kept dropping"

A download kept breaking off, or stopped sending anything for a minute, and three more tries didn't help. Nothing half-downloaded is kept. A slow connection is fine, as long as it keeps sending. This is usually an unstable network, a VPN that drops, or a site that's struggling: try again later, or from another network.

---

## My game is several versions behind

Update files go one step at a time, so you need a file for each step. There's no single file that goes straight to the newest version.

1. Run `.\ZZZPSTools status`. It names the likely steps, for example `Likely steps: CNBetaWin3.3.4 -> CNBetaWin3.4.1 -> CNBetaWin3.4.2`. They're a good guess, not a promise: the files you can find are what count.
2. Get a `.ziff` for each step. ZZZPSTools doesn't download them.
3. Run `.\ZZZPSTools update` and answer one question per step, or give them all at once in any order: `.\ZZZPSTools update "first.ziff" "second.ziff"`.

ZZZPSTools checks every step before anything changes. It lists any files it can't update and asks once whether to leave them as they are.

### I don't have every file

It names the missing file and offers to update as far as your files go, with the server for that version. You can play there, and a later `update` carries on once you have the file. If you say no, nothing changes.

### It stopped between steps, or part-way through a file

The steps already done stay done. `run` refuses until it's finished, because the game can't connect to the server you had.

- **Run `.\ZZZPSTools update` to carry on.** It asks only for what's left. If it stopped part-way through a file, it needs that same file first. The file's name doesn't matter, only what's inside.
- **If you don't have the next file,** `update` also offers to stay on the version the game reached, with the server for it.
- **If `setup` was updating the game,** run `.\ZZZPSTools setup` again instead.

## Update says some of the game's files don't fit

Before it changes anything, ZZZPSTools checks the game's files against what each update file expects.

- **Only some files don't fit, such as a crash handler or a voice file from another voice pack:** they're listed, and you're asked once whether to leave them as they are. Yes updates everything else; the game works, and those files keep their older version.
- **Game files don't fit:** nothing changes. The update file may be for another version, or your game files may be damaged. Run `.\ZZZPSTools verify` to check them.

---

## There isn't enough space to unpack a full client

Unpacking normally needs room for the archive and the whole game together. For a `.zip`, answer yes to **"Delete the archive while unpacking?"** in Setup: the archive is used up as the game comes out, so a few GB free are enough.

- **Setup asks "Delete the archive once the game is unpacked?" instead:** that archive can't be freed on the way. It's a `.tar.zst`, it's on another drive than the folder, the drive isn't NTFS, the file is marked read-only, or it has a second name (a hard link). For a `.zip` on another drive, move it to the drive the game goes to.
- **"Another program has the archive open":** it can't be deleted while something else reads it, such as a download that's still sharing it, a copy, or an archive window. Close that program, then pick the archive again.
- **"Part of ... is used up already":** you gave the archive with a new folder, but its game is half unpacked in another one. Don't delete it. Pick "Carry on unpacking".
- **"Unpacking stopped: ... files are out":** keep the folder and the archive. If the drive was full, free some space. Then set up again and pick "Carry on unpacking".
- **"The archive isn't there any more", or "isn't the archive this folder was being unpacked from":** put the original archive back where it was. Without it, the rest of the game can't be unpacked: delete the folder and download the game again.
- **The archive is damaged:** nothing was changed, because it's checked before anything is freed. Download it again.

## I have an hdiff package, not a .ziff

Game updates are often shared as an **hdiff package** instead of a `.ziff` file. It's a `.zip` or `.tar.zst` file (the kind HPack makes) with a file named `hdifffiles.txt` inside. ZZZPSTools takes either kind, so nothing needs converting.

### Updating with a package

1. Keep the package as it is. Don't unpack it: ZZZPSTools reads the `.zip` or `.tar.zst` itself.
2. Check that it's for your game. Its name usually says so (`zzz_3.3.3_3.3.4_hdiff.tar.zst` takes the game from 3.3.3 to 3.3.4), and your game has to be the version it starts from.
3. In PowerShell, type `.\ZZZPSTools update ` and drag the package into the window. If you have several (for example a game package and a voice package), drag them all in, in the order they should be applied. Or run `.\ZZZPSTools setup`: when the game isn't the version you chose, it asks "Do you have an update file from X to Y (.ziff or hdiff package)?". Answer yes, then give the package, and answer yes to "Another package for this update?" for each more.
4. ZZZPSTools checks the package and builds the new server and patch first. Only then does it show a menu. The defaults are fine: Back up off, Delete package off, Clean on, check None. Press Enter on the menu and again on the check question (it keeps None), then type `y` at "Start the update?".

What the menu choices do:
- **Back up:** saves the files the update replaces or deletes into `<package name>_backup.tar.zst` in the game folder. It needs extra free space. There's no restore command; to go back you unpack it into the game folder yourself.
- **Delete package:** deletes the package once the game reports the new version.
- **Clean:** deletes extra files in the game's StreamingAssets folder that the game's file lists don't name.
- **The check:** None skips it. Basic checks that every listed file is there with the right size, and Full also checks their hashes, which is slow. Problems it finds are warnings, because the update has already been checked file by file.

### What the messages mean

- **"isn't an update package: it has no hdifffiles.txt":** the file isn't an update. If it's a whole game, use `.\ZZZPSTools setup` and pick "A full-client archive".
- **"is damaged or incomplete":** the download is broken or cut short. Download it again.
- **"This package doesn't fit the game":** some of the game's files aren't what the package expects. Nothing was changed. The package may be for another version, or your game files may be damaged; `.\ZZZPSTools verify` checks them.
- **"voice-pack files don't match this package":** only voice files differ, usually because your voice pack isn't the one the package was made with. Answer yes to carry on without them: they stay as they are, and the rest is updated.
- **"Not enough free space":** the update needs room for every new file once, plus room to redo the biggest one (about 18 GB for an update with 12 GB of new files and 5 GB of patched ones), and the backup if you chose it. Free up space on the game's drive and run it again.
- **"A .ziff can't be combined with other update files":** use a `.ziff` on its own, or give only packages.
- **"The game was updated with ..., but not with ...":** a later package failed. The earlier ones are applied. Run `.\ZZZPSTools setup` again and give it the packages still to apply.
- **"... wasn't applied. To apply it, run `ZZZPSTools update ...`":** a later package (often a voice package) failed, but the game already reached the version you wanted, so the new build was saved. Run the `update` command it names, with the package fixed or downloaded again. A package that doesn't change the game's version is applied without building anything.
- **"Two packages would get the same backup name":** with Back up ticked, two packages named alike (such as `x.zip` and `x.tar.zst`) would share one backup file. Rename one, or untick Back up.
- **"The game's own file list (pkg_version) is damaged":** installing the game again fixes the list.

### It stopped part-way

- **Before the swap** (reading, checking, building), Ctrl+C or an error changes nothing in the game, and ZZZPSTools says so. Run the same command again.
- **Ctrl+C during the swap,** which takes a few seconds, lets the swap finish. The steps after it (other packages, Clean, the check, Delete package) are skipped, and ZZZPSTools says so.
- **A crash or power cut during the swap,** or a swap that failed and couldn't be put back, leaves some game files new and some not. `.\ZZZPSTools run`, `rollback`, `clean` and `verify` refuse until it's finished. Run `.\ZZZPSTools update` with the same package files, in the same order, and it finishes the swap from where it stopped.
- **If it says it can't be finished,** install the game into a new folder with `.\ZZZPSTools setup` (pick "A full-client archive"). If you'd rather reinstall over the same folder, or unpack the backup into it, delete `.zift-package-update` and the `.zift-work` folders in the game folder afterwards: until they're gone, the commands keep refusing.

## I shut Windows down with the game still open

The ZZZPSTools window saves your game and stops the servers before Windows goes on. If that takes more than a few seconds, Windows shows ZZZPSTools with "Saving the game and stopping the servers…": let it finish, because **Shut down anyway** loses what you did since the last save. If you start the servers in a terminal (`ZZZPSTools run`), press **q** there before you shut down: a terminal can't hold Windows up.

## The combat logger needs Node.js

```
The combat logger needs Node.js to make its files, and it isn't on this PC. Setup can download it, or get it from https://nodejs.org (the LTS version). If you've just installed it, close ZZZPSTools and open it again first.
```

The combat logger uses Node.js to make its files. Do one of these:
- run Setup again (in a terminal, `ZZZPSTools setup`) and answer **Yes** when it asks to download Node.js (about 40 MB, into the game's `Combat Logs` folder; nothing is installed on the rest of the PC);
- or install the LTS version from https://nodejs.org, then close ZZZPSTools and open it again (in a terminal, open a new window).

You can play meanwhile, and your battles are still filed. ZZZPSTools leaves their loose files in `data\logs` (`data\battlestats` for Kaysanrooms) so the logger can catch up later. A battle in a later session can write over a loose file with the same number, so don't leave it too long.

## The ZZZPSTools folder keeps getting bigger

That's the combat logger, which Kaysanrooms always has: each battle takes about 70 MB. Nearly all of it is the logger's raw `.tsv` files, which nothing in ZZZPSTools reads. The logger marks them as hidden, so File Explorer doesn't show them unless you turn on **View > Show > Hidden items**.

The battles are in your ZZZPSTools folder, under `data\battlestats` for Kaysanrooms and `data\logs` for Battle-stats. You can delete whole session folders you don't need any more, or only the `.tsv` files. In PowerShell, in your ZZZPSTools folder, this shows how much the `.tsv` files take, and deletes nothing:

```powershell
"{0:N0} MB" -f ((Get-ChildItem .\data\logs, .\data\battlestats -Recurse -Force -Filter *.tsv -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum / 1MB)
```

This deletes the ones older than 30 days:

```powershell
Get-ChildItem .\data\logs, .\data\battlestats -Recurse -Force -Filter *.tsv -ErrorAction SilentlyContinue | Where-Object LastWriteTime -lt (Get-Date).AddDays(-30) | Remove-Item -Force
```

Keep the `.pb`, `_loadout.json`, `combat-log.json` and `battle.txt` files of the battles you want to see: the Battles screen shows a battle from them.

## Live audio: the voices went silent after I switched the voice language

- **Why:** switching the voice language in the game's settings while you're logged in makes the game download its own voices for that language (about 100 to 250 MB) over live audio's. The beta's own voices are mostly silent.
- **Fix it:** kick yourself (**Kick** on Play, or **k** in the terminal), wait until ZZZPSTools says live audio is back in, then log in. Play shows a banner with these steps when it happens.
- **Next time:** switch the voice language on the title screen, before you log in. That needs no kick.
- **A language your live game doesn't have installed** gets only the beta's own voices. Install it in the live game first: the next start then asks "The live game was updated. Copy its new audio now?"

## Live audio: some characters are silent

The newest characters of the beta's own version usually stay silent with live audio, because their lines aren't in the finished live game yet, or are kept differently there. A few others can be silent too. Nothing is wrong with your files; turn live audio off (**a** in the terminal, or on Play) if you'd rather hear the beta's own voices for them.

## Kaysanrooms downloads its voices again

- **After a client update:** start the game from ZZZPSTools (Play, or `.\ZZZPSTools run`). It puts the voices back after the game has cleared them, so only voices that really changed are downloaded. Started any other way, the game downloads most of them again: about 9 GB with one voice language.
- **The very first download** can't be skipped, because there's nothing to put back yet. The live game's voices can cover part of it: see "Kaysanrooms" in the README.
- **After switching servers:** the held voices come back by themselves when you return to Kaysanrooms, unless you deleted them in Settings.
- **"Version correction" stays on for minutes:** the game is waiting for its own download server. It keeps trying by itself.

## A character is locked in my save

A save from an older version doesn't have the characters that were added later, so they show as locked. ZZZPSTools offers to add them: after a new build becomes active, or after importing a save, it asks for each player whether to add the characters their save is missing. The save is backed up first, and only the new characters are added, at Mindscape 0, level 60, with their skills at the highest level and nothing equipped.

In the window, a locked character on the Character screen has an **Unlock** button, which does the same for that one character.

## Put on says it went into the save file

Loadout's **Put on** normally gives a character their gear while you play. In two cases it writes the gear into the player's save file instead, and the Activity says which:

- **"UID 666 isn't logged in, so it goes into the save file.":** nothing is wrong. The character has it on the next time that player logs in. To see it happen in the game, log in first, then press **Put on**.
- **"This server version can't put gear on while you play, so it goes into the save file. That kicks you from the game.":** the installed server is older than this feature (for Battle-stats, from before 9 December 2026). Log in again to see the gear. After an update of the server, **Put on** works while you play.

The save is backed up first, and the message names the copy, such as `backups\USD_666-2026-12-25_01-14-48.bin`. To go back to it, stop the servers and pick that file under **Import a save** on the Saves screen. Nothing is deleted from a save: whatever came off is still in the inventory.
