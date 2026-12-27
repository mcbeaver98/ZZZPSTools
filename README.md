# ZZZPSTools

Installs, updates and runs a private server for Zenless Zone Zero on Windows. It brings together:

- **Remielle**, the server: Kaysanrooms (Kayson's Remielle-based server for the newest clients), the Battle-stats fork `analytics.moe/analytics-server` on gitea.com, or upstream remielle (unavailable for now, so setup offers Battle-stats and the two Kaysanrooms entries);
- **Thaumiel**, the client patch (Battle-stats uses its own copy, `analytics.moe/analytics-patch`, and Kaysanrooms brings its own patch);
- **Zift**, which updates the game client with `.ziff` files or hdiff update packages;
- **ctl** menus that change characters, W-Engines, drive discs and Shiyu Defense / Deadly Assault while the server runs.

You supply the game files yourself.

**Having a problem?** See [FAQ.md](FAQ.md), then "Reporting a problem" below.

## Getting started

1. Download `ZZZPSTools-vX.Y.Z.zip` from the [latest release](https://github.com/mcbeaver98/ZZZPSTools/releases/latest).
2. Unzip it into a short folder you own, such as `C:\ZZZPSTools`. It can't be inside Program Files, and its path can be at most 120 characters.
3. Double-click `ZZZPSTools.exe`. The window opens and walks you through Setup the first time. Windows will ask a few questions first: see "Windows' warnings" below.

Every command below also works in a terminal.

**Updating ZZZPSTools itself.** When a newer release is out, the Update screen shows it with an **Update ZZZPSTools** button (About, in Settings, has one too). One click downloads it, checks it against the file listed on the release page, puts it in place and reopens the window on the new version. Your saves, settings and installed builds stay as they are, and the previous `ZZZPSTools.exe` is deleted the next time ZZZPSTools starts. It can't run while Play or another task is running. `ZZZPSTools update-tool` does the same in a terminal. A copy without that button is updated by downloading the new zip and unzipping it over the old folder.

## Windows' warnings

ZZZPSTools and the programs it builds aren't signed, so Windows asks before it runs them. On a fresh Windows 11 PC with Microsoft Defender on and Smart App Control in its usual evaluation mode, these were the only boxes, and Defender found nothing in ZZZPSTools' files or in what it builds and puts in the game folder:

- **"Windows protected your PC"** the first time you open `ZZZPSTools.exe` (Microsoft Defender SmartScreen, "Publisher: Unknown publisher"): click **More info**, then **Run anyway**. It asks once for each `ZZZPSTools.exe` you download.
- **"Do you want to allow this app from an unknown publisher to make changes to your device?"** for the patch's launcher (`remielle.exe`, or `kaysan.exe` on Kaysanrooms) each time the game starts: click **Yes**. The patch needs administrator rights (see "While `run` is active" below).

**Smart App Control** (Windows Security > App & browser control) has to be off or in evaluation. When it's on, it blocks the programs ZZZPSTools builds on your PC: the build itself (Windows says "Part of this app has been blocked"), then the server and the patch. So Setup, Update and Play stop and say so. It can switch itself from evaluation to on later. Whether to turn it off is up to you: it guards against untrusted apps, and on older versions of Windows 11 it can't be turned back on without reinstalling Windows.

## Unpacking a full client

When you don't have the game yet, `setup` can unpack a full client for you: pick "A full-client archive (.zip or .tar.zst) to unpack", then give the archive and an empty folder. It then asks whether to delete the archive. No keeps it.

- **A `.zip` on the same drive as the folder, on NTFS (the usual kind):** "Delete the archive while unpacking?" With yes, the whole archive is checked first: for damage, and that it holds the client your version needs. Then its space is freed bit by bit as the game comes out, so you need only a few GB free instead of room for the game a second time. `setup` says how much. Once it has started, the archive is only good for carrying on: no other program can open it any more.
- **A `.tar.zst`, or an archive on another drive:** "Delete the archive once the game is unpacked?" It needs room for the whole game next to the archive.
- **An archive another program has open** isn't deleted: close that program and pick the archive again if you want it gone.

The archive is deleted for good, not moved to the Recycle Bin.

**If it's stopped part-way** (Ctrl+C, a full drive, a power cut) while the archive is being used up, keep both the folder and the archive. Run `setup` again and pick "Carry on unpacking". Until it's finished, every command refuses the folder, because it holds only part of a game. The file `.zift-unpacking` in it says how far it got.

## Commands

In PowerShell, type them as `.\ZZZPSTools <command>` in the ZZZPSTools folder.

- `ZZZPSTools setup`: install the server and patch, or switch version. Upstream remielle is unavailable for now, so it asks which server: Battle-stats, Kaysanrooms or Kaysanrooms (no voices). The Version list ends with "An older commit...", which installs an older commit of the server instead of the newest of a version (see "Older commits" below). If the game is newer than the version or commit you picked, it asks what now instead of asking for an update file. If a save is missing characters the new build has, it asks whether to add them; the save is backed up first.
- `ZZZPSTools run`: start the servers and the game. When the game closes, changes are saved and the servers stop. If the game is a different version from the one the installed server is for, it says the game most likely won't connect and asks "Start anyway?" (no is preselected); a game whose version can't be read is still refused.
- `ZZZPSTools ctl`: the ctl menus, from a second window while `run` is active.
- `ZZZPSTools update`: get newer server and patch versions. It asks "Install which?", with these entries when they apply:
  - **Keep this build** ("Keep this build (it's up to date)" when nothing newer exists), or **Stay on this commit** when you picked the installed commit on purpose (see "Older commits" below). Nothing is backed up or built;
  - **the newest game version**, which needs update files that take the game there one step at a time: `.ziff` files, or one or more hdiff packages (see "Updating the game" below);
  - **The newest server and patch** for this game version, shown with the first 12 characters of the server's and the patch's commit ids;
  - **An older commit...**, the list of commits (see "Older commits" below).

  After a new build, if a save is missing characters the build has, it asks whether to add them; the save is backed up first.

  Pressing Enter takes "Stay on this commit" for a commit picked on purpose. Otherwise it takes the newest game version when there is one, else the newest server and patch, else it keeps the build.

  `ZZZPSTools update --commit <id> [<file>...]` installs that commit of the installed server's branch without showing the list. The id is 7 to 40 characters (0-9 and a-f). A commit made for a newer game version than yours needs the update file to it: give it after the id, or you're asked for it. `ZZZPSTools update <file>...` uses those files instead of asking "Install which?" (the menu before the update still appears). Packages that don't change the game's version (a voice package, say) are applied to the installed version without building anything. Your saves are backed up first (10 backups are kept: past that, copies of the same save go first, then the oldest; saves that haven't changed since the newest one aren't copied again), and nothing changes until the new version has built. If a `.ziff` update is stopped part-way (Ctrl+C, a crash), or a crash cuts an hdiff package's swap short, run the same command again with the same file or files to finish it; until then the game can't be started. A package update stopped before its swap changes nothing, and Ctrl+C during the swap lets it finish (see "If it's stopped part-way" below).
- `ZZZPSTools rollback`: switch back to the build before the last update; run it again to switch forward. Your saves are backed up first, as `update` does. Not possible once an update file (a `.ziff` or hdiff packages) has updated the game, because that can't be undone. Going back to a commit that isn't the newest of its branch counts as picking it on purpose: `update` then offers to stay on it (see "Older commits" below).
- `ZZZPSTools import-save <file>`: use a save file (`USD_<number>.bin`) as a player's save. That player must have logged in once and closed the game first. The save it replaces goes to `backups\`. A file that can't be read as a save is asked about before anything changes. If the save is missing characters this build has, it asks whether to add them; the save is backed up first.
- `ZZZPSTools logs`: show the newest battle's folder, selected in its session folder (Battle-stats and Kaysanrooms; see "Battle logs" below). `ZZZPSTools logs --site` also opens ZZZ Combat Analytics.
- `ZZZPSTools clean`: remove files in the game's StreamingAssets folder that the game's own file list (`pkg_version`) doesn't name, such as leftovers from older versions. It shows them and asks first.
- `ZZZPSTools verify`: check that every game file is there and undamaged. It reads the whole game, so it takes a while, and changes nothing.
- `ZZZPSTools status`: show what's installed, available updates, the game and its players. A commit picked on purpose is marked "picked on purpose" with the newest commit named, and in place of the lines about available updates it says `ZZZPSTools update` offers the newest when you want it.
- `ZZZPSTools live-audio [on|off]`: play the beta with the live game's voices and sounds, or stop (see "Live audio" below). With nothing after it, it says whether live audio is on and asks.
- `ZZZPSTools voices [yes|delete]`: on Kaysanrooms, put the live game's voices into the beta before you log in; `yes` doesn't ask. `delete`, on any server, deletes the voices kept for Kaysanrooms (see "Kaysanrooms" below).
- `ZZZPSTools update-tool`: update ZZZPSTools itself to the newest release (see "Updating ZZZPSTools itself" above). The new version is used from the next command. `status` names it when a newer release is out.

`update`, `rollback`, `import-save`, `clean`, `verify`, `live-audio`, `voices` and `update-tool` refuse while the servers are running (stop them with **q** first), and only one of them runs at a time.

### The window

Double-clicking `ZZZPSTools.exe` opens the ZZZPSTools window. `ZZZPSTools gui` opens it from a terminal. Every command above still works in a terminal.

**Loadout** (under Change, once the servers run) gears up a character in one place. Pick one, and what they have on is loaded. Change their W-Engine, the two disc sets, the main stats and the rolls, and it shows the stats the game will show. **Put on** then gives them all of it while you play. When the player isn't logged in, or the installed server is too old for that, it goes into their save file instead, which is backed up first. Rolls keep to the TC standard (28 added rolls, at most 14 on one substat); untick **TC standard** to go past it.

### Updating the game

A newer game version needs update files that take your game from its version to the newer one. Update files go one step at a time, so a game several versions behind needs a file for each step. `setup` and `update` accept two kinds, and tell them apart by what's inside, not by the file name:
- **`.ziff` files**: one per step. ZZZPSTools reads the versions inside each one, so the file names don't matter;
- **hdiff update packages**: `.zip` or `.tar.zst` files, such as HPack makes, with `hdifffiles.txt` and `deletefiles.txt` inside. Give one or several; they're applied in the order you give them (for example a game package, then a voice package).

**Which steps?** `status`, `setup` and `update` name the likely steps, for example `Likely steps: CNBetaWin3.3.4 -> CNBetaWin3.4.1 -> CNBetaWin3.4.2`. They come from the patch's history, so they're a good guess, not a promise. The files you have are what count: a file that takes another route is accepted, as long as the files connect from your game to the version you want. ZZZPSTools doesn't download update files.

**Giving the files:**
1. `setup` (when the game is older than the version you chose) and `update` (when you pick a newer game version, or a commit made for one) ask for them, one step at a time. Type or drag each file into the console. After a package they ask "Another package for this update?"; answer no when there are no more.
2. Or give them yourself, in any order: `ZZZPSTools update <file> [<file>...]`. Files your game is already past are skipped with a note.
3. A `.ziff` mixed with a package, the same file twice, two `.ziff` files starting from the same version, and a file that is neither are refused before anything changes.
4. If your files stop short of the newest version, ZZZPSTools names the missing file and offers to update as far as your files go, with the server for that version. No changes nothing, and a later `update` carries on.

**Several steps count as one update:** all the files are checked before anything changes, your saves are backed up once, one server and patch are built, for the version the update ends on, and the menu before the update is asked once. Back up copies the game folder once, before the first step. A file that can't be updated in one step is listed once, and stays at its older version through the later steps.

**Checked before anything changes** (a problem is explained in plain words, and the game is left as it was):
- each package is read once, start to end. A damaged or half-downloaded package is refused and named: download it again;
- the version the packages lead to must be the version you asked for. A package with no `version_info` that doesn't change `resources.assets` (a voice package, say) leaves the game at its version;
- the game's files are compared with what each patch expects:
  - if game files don't fit, nothing changes. The package may be for another version, or the game's files may be damaged; `ZZZPSTools verify` checks them;
  - if only voice-pack files don't fit, they're listed and you're asked "Continue without them? They stay as they are." Yes updates everything else and leaves those files as they were;
- there must be free space on the game's drive for every new file once, plus room to redo the largest one. For example, an update that adds 12 GB of new files and patches 5 GB of files needs about 18 GB free. If you tick Back up (below), the backup's size counts too.

**The menu.** ZZZPSTools builds the new server and patch first. Only when both have built, and right before the game changes, it shows this menu once for all the packages:

    Before updating the game CNBetaWin3.3.3 -> CNBetaWin3.3.4
    with zzz_3.3.3_3.3.4_hdiff.tar.zst:
      1. [ ] Back up         Save the files this update replaces or deletes into
                             zzz_3.3.3_3.3.4_hdiff_backup.tar.zst in the game folder.
      2. [ ] Delete package  Delete zzz_3.3.3_3.3.4_hdiff.tar.zst once the update has worked.
      3. [x] Clean           Afterwards, delete extra files in StreamingAssets that
                             the game's file lists don't name.
    Type a number to toggle, Enter to continue:

- **Back up** (off): before the swap, saves the files this update replaces or deletes into `<package name>_backup.tar.zst` in the game folder, one backup per package. Two packages whose backups would get the same name (such as `x.zip` and `x.tar.zst`) are refused before anything changes: rename one, or turn Back up off. There's no restore command: to go back, unpack the backup into the game folder yourself. Files the update added stay.
- **Delete package** (off): deletes the package files once the game reports the new version.
- **Clean** (on): afterwards, deletes extra files in the game's StreamingAssets folder that its file lists don't name, and lists them. It's what `ZZZPSTools clean` does.
- **Check the game files afterwards** (None): None, Basic (every listed file is there, with the right size) or Full (also checks their MD5 hashes, which is slower). With Clean on, None still checks the sizes, as Basic does. Each problem is listed once.
- **Start the update?** (no): no cancels, and nothing has changed.

**What happens next:**
1. Every new file is built in a work folder in the game folder, and checked against the packages' own file lists (always, whatever the check mode).
2. If a game file fails to build or check, nothing is swapped in. A voice-pack file that fails is left as it was, and listed.
3. Everything is swapped in at once, then the files the package deletes are removed. `README.txt` and `.Gale/` entries in a package aren't copied into the game.
4. With several packages, each one goes through steps 1 to 3 in turn. If a later one fails, the earlier ones stay applied, and ZZZPSTools says which are still to apply. If the game already reports the version you asked for (only a voice package was left, say), the new build is saved anyway, and `ZZZPSTools update <package>...` applies the rest. Otherwise run `ZZZPSTools setup` again with them.
5. Then Clean, the check, and Delete package, if you chose them. Their problems are warnings, not failures, because the update itself is complete by then; the check can list files that the package's file lists name but the game never had.
6. ZZZPSTools says "The game is now ..." with the voice files left as they were and where the backup is, then carries on as usual: installs the patch and makes the new build the active one.

**If it's stopped part-way:**
- **Between the steps of `.ziff` files, or part-way through one:** the steps already done stay done. `run` refuses until it's finished, because the game can't connect to the server you had. Run `ZZZPSTools update` to carry on: it asks only for what's left and uses the build it already made, or you can stay on the version the game reached, with the server for it. If `setup` was updating the game, run `ZZZPSTools setup` again instead.
- **Ctrl+C or an error while reading, checking or building:** the game is unchanged, and ZZZPSTools says so. Run the command again.
- **Ctrl+C during the swap** (it takes a few seconds): the swap is allowed to finish, and the steps after it are skipped: other packages, Clean, the check and Delete package. ZZZPSTools says what was skipped. If it was the last package, or the game already reports the version you asked for, the new build is still saved.
- **A crash or power cut during the swap, or a swap that failed and couldn't be put back:** some game files are new and some aren't. The file `.zift-package-update` stays in the game folder, `run`, `rollback`, `clean` and `verify` refuse, and `update` and `setup` ask for the same packages, in the same order, and finish the swap. A different file is refused.
- **If the swap can't be finished** (the work folder is gone or damaged), install the game into a new folder with `ZZZPSTools setup` (pick "A full-client archive (.zip or .tar.zst) to unpack"). If you reinstall it over the same folder, or unpack the backup into it, delete `.zift-package-update` and the `.zift-work` folders in the game folder afterwards; until then the commands above keep refusing.

### Older commits

Every server commit is made for one game version, and most commits of a branch are for older versions than its newest. Picking an older commit installs it with the patch made for that game version, which ZZZPSTools finds itself. Use it to go back to the commit before one that broke something, to match a game that is an older version, or to compare how the server behaved at two points.

**Picking one.** In `setup`, the Version list ends with "An older commit...". In `update`, "Install which?" has the same entry, for the installed server's branch.
- **Branch:** Upstream remielle has several branches, so it first asks "Branch", one line per branch with its newest commit's game version. A branch whose newest commit has no patch yet is marked "no patch for its newest commit yet". Battle-stats has one branch and goes straight to the list.
- **Commit:** the branch's commits, newest first, 20 at a time. Each line has the date (UTC), the game version, the first line of the commit message (cut to 45 characters) and the first 12 characters of the commit's id:

      2026-09-25  CNBetaWin3.3.4  fix(rmpb): correct properties descriptor t...  99b9293b9595
      2026-09-25  CNBetaWin3.3.4  Update to v3.3.4 Rev. 19293654                 9fe4af04478c
      ...
      Show 20 older commits...
      Type a commit id...

  - **Show 20 older commits...** adds the next 20 to the list. It is offered while the last page held 20 commits, so the last one can lead to "There are no older commits.".
  - **Type a commit id...** asks "Commit id (7 or more characters)": 7 to 40 characters, 0-9 and a-f (capitals and spaces around it are fine). An id the site doesn't know gives "No commit ... in ..." and the list is asked again.
  - The first list takes several seconds, because each commit's game version is read from its own files. What was read is remembered in `commits.zon`, so later lists are quick.
  - The lists come from the site that holds the server (gitea.com for Battle-stats, git.xeondev.com for Upstream, gitlab.com for Kaysanrooms). If one can't be downloaded, for example offline or when the site refuses, ZZZPSTools says why and changes nothing. Ctrl+C does the same.

**A commit that can't be installed** is explained, and the list is asked again (`update --commit` ends instead). That is a commit that doesn't say which game version it's for, one with no patch made for its game version ("No patch was made for CNBetaWin3.1.4, so commit ... can't be installed."), and one that needs a test build of Zig, which ZZZPSTools can't download (or whose patch can't be built).

**The game's version.** A commit is made for one game version, and a game won't connect to a server made for another:
- the same version as the game: it installs as usual;
- a newer version than the game: you're asked for the update file, as in "Updating the game";
- an older version than the game: a game can't be taken back, so `setup` asks:

      That commit is for CNBetaWin3.3.3, but the game in <game folder> is CNBetaWin3.3.4.
      A game can't be taken back to an older version, and a 3.3.4 game can't connect to a server made for 3.3.3.
      What now?
        Pick a game folder that has CNBetaWin3.3.3
        Pick another commit
        Install it anyway (the game most likely won't connect)
        Cancel setup

  `update` asks the same without the game-folder choice. Picking a version from the Version list that is older than the game asks it too, with "Pick another version". **Install it anyway** records the build for its own game version, so `status` warns that the game and the server differ, `run` asks "Start anyway?", and `update` refuses until they match (run `ZZZPSTools setup`). A commit for another kind of client (a Live commit for a CN Beta game) is refused, because no update file turns one into the other.

**Picked on purpose.** A build installed from the commit list, a typed id or `update --commit`, whose server commit isn't the newest of its branch, is remembered as picked on purpose. So is a build you `rollback` to, if it isn't the newest. For such a build:
- `update` preselects "Stay on this commit"; the newest server and patch is one entry away;
- `status` says it was picked on purpose and names the newest;
- taking the newest server and patch or a newer game version, or picking a version in `setup`, clears it, and `update` behaves as before.

Picking the commit that's installed now installs nothing: "That's the commit installed now, so nothing changes."

### While `run` is active

- **Windows:** the ZZZPSTools window, the game, the game's own console (opened by the patch), and the server console if you asked for it.
- **Keys in the ZZZPSTools window:**
  - **b** turns the battle summaries (below) on or off (Battle-stats and Kaysanrooms).
  - **c** opens the ctl menus (below).
  - **k** kicks a player. Changes are saved when a player is kicked, so this also works as a save.
  - **l** shows the newest battle's folder, selected in its session folder, as `ZZZPSTools logs` does (Battle-stats and Kaysanrooms).
  - **a** turns live audio off or on (see "Live audio" below). It's remembered at once and counts from the next start, except that turning it off while live audio is out, also after a kick, keeps it out for the rest of this session.
  - **v** puts the live audio in now, if it hasn't gone in by itself after the login screen. It can't while the game is about to check its files, or while you're in the game; live audio then goes in after the next check.
  - **q** stops the servers. Changes are saved first.
- **Battle summary** (Battle-stats and Kaysanrooms): when a battle ends, a small table shows each team member's share of the damage, daze and anomaly.
  - To turn the summaries off or back on, press **b**, or start with `--no-summary` or `--summary`. Your choice is remembered for next time; they're on at first.
  - Battles that end while summaries are off aren't shown later. Their battle logs are filed into their battle folders as usual (see "Battle logs" below).
- **Battle logs** (Battle-stats and Kaysanrooms; Kaysanrooms files into `data\battlestats`, see "Kaysanrooms" below): when a battle ends, the server writes its report (`endbattle_<n>.pb`) and its loadout (`endbattle_<n>_loadout.json`) into `data\logs`. Within a few seconds ZZZPSTools moves them into a folder of their own, inside a folder for the session. The session folder is named after when the servers started, in your local time:

      data\logs\2026-10-22_14-45-10\B01 53028 PHX-VEL-REM\endbattle_1.pb
      data\logs\2026-10-22_14-45-10\B01 53028 PHX-VEL-REM\endbattle_1_loadout.json

  - A battle folder's name is `B` and the battle number, the score (`----` when there is none), and the three-letter codes of the team. A battle that was quit, failed or ran out of time ends with `(unfinished)`. The files inside keep the server's names, so a battle folder can be dropped into ZZZ Combat Analytics as it is. Explorer's "Date modified" shows when each battle ended.
  - At the end, `run` says how many battle logs the session made and where.
  - Nothing is overwritten, and a log leaves `data\logs` only after a byte-identical copy is in its folder. If a battle can't be filed, ZZZPSTools says so, leaves its files where they are and tries again at the next `run`. `run` doesn't start the servers while a battle log has no copy and can't be filed, because the new session would overwrite it.
  - The first `run` of this version also puts the battle logs of the older, date-named session folders into battle folders, keeping those folders' names. The older names are in UTC, so they don't line up with the new ones.
  - The score comes from a field of the game's report that was checked on CNBetaWin3.3.4, CNBetaWin3.4.1 to 3.4.3 and CNBetaWin3.5.3. On another game version, `run` says so once when it starts. If a battle folder's score doesn't match the game's results screen, report it.
  - `ZZZPSTools logs` and **l** show the newest battle's folder, selected in its session folder.
- **Stopping safely:** use **q**, or close the game. Closing the server console stops the servers without saving first.
- **Shutting Windows down, or signing out,** with the servers still running: the ZZZPSTools window saves and stops them first, which can hold Windows up for a few seconds. A terminal can't do that, so press **q** there first.
- **Starting the game** needs one "Yes" in a Windows permission prompt, because the patch's launcher (`remielle.exe`, or `kaysan.exe` on Kaysanrooms) needs administrator rights.
- **Questions:** `run` asks whether to show the server console and whether to save server logs, and remembers the answers. `--console` / `--no-console` and `--logs` / `--no-logs` answer them in advance.

### Live audio

The CN Beta can play with the voices and sound effects of the live game, when the live game is installed on the same PC. `setup` asks "Use the live game's voices and sounds?"; `ZZZPSTools live-audio on` or **a** in the `run` window switch it later.

- **Finding the live game:** HoYoPlay's, Steam's and Epic's usual folders are looked in; if it isn't found, you're asked for the folder that holds `ZenlessZoneZero.exe`. Its audio (about 14 GB) is copied once into a `live-audio` folder inside the beta's folder, so it needs that much space on the beta's drive, and the live game has to be closed while it's copied. The live game itself is only read. With several voice languages installed there, the copy is larger: every language comes along.
- **During `run`:** the beta checks its own audio at the login screen, so its own files stay in place until that check is done. Then the live audio goes in by itself ("Live audio is in. Enter the game."), and the beta's own audio goes back when the game closes.
- **After a kick,** or after logging out from the game's menu, the game checks its files again. The beta's own audio goes back for that by itself, and live audio goes in again about 5 seconds later: wait for "Live audio is back in. Log in to keep playing." If you log in sooner, it goes in after the next kick or restart.
- **If you stop the servers while the game still runs,** `run` waits for the game to close to put the audio back (press **q** again to leave that for the next command).
- **Adding a voice language:** the beta needs its own files of a language too, once (1 to 2 GB). When you pick a new one while playing with live audio in, its voices are silent at first. Then:
  1. Kick yourself (**k**, or **Kick** on Play).
  2. Let the game download the rest on the title screen. If it stays on "Version correction" for a few minutes, it's waiting for the game's own download server; it tries again by itself.
  3. Wait until live audio is back in, then log in.

  On the title screen you can pick it too: live audio comes out, the game downloads the language, and live audio goes in again.
- **Switching to a voice language the beta has:** pick it on the title screen, and nothing more is needed. Picked in the game while live audio is in, the game downloads its own voices of that language over live's (100 to 250 MB), and they're silent until a kick: kick yourself, and log in when live audio is back in.
- **Play shows a banner** with these steps at the top, after a language was added or switched in the game. It goes when live audio is back in, or when the servers stop.
- **When the live game is updated,** `run` notices and asks whether to copy its new audio (only what changed is copied).
- **The newest agents of the beta's own version stay silent** with live audio: their lines aren't in the finished live game yet, or are kept differently there. A few others can be silent too, such as Sunbringer and Kafka on CNBetaWin3.5.0.
- **Every command that changes the game** (`setup`, `update`, `rollback`, `clean`, `verify`, `import-save`) puts the beta's own audio back first, so nothing is lost if `run` was closed while the live audio was in.
- **With a new game folder** on the same drive, the copy comes along: `run` moves it there when live audio is on. On another drive, run `ZZZPSTools live-audio on` to copy it again.
- **If you used the LiveAudio script before:** ZZZPSTools takes over the script's `live-audio` folder and its copy as they are. From then on start the game with `ZZZPSTools run` only, not with the script's START, SETUP or RESTORE.

Special thanks to Kodie, and Chewwy: live audio follows the method of their LiveAudio script.

### The ctl menus

- **Character:** Mindscape (0–6), level, rank, skill levels, Potential, skin and favorite.
- **W-Engine:** add one, with its level, Modification and Phase.
- **Drive disc:** add one: its set, slot, level, main stat and up to 4 substats, each with 1–6 rolls (the game shows more, or 0, as 0).
- **Discset:** add six discs, a 4-piece set on discs 1–4 and a 2-piece set on discs 5–6.
- **Shiyu Defense / Deadly Assault:** change the zone an entry opens. It applies to everyone; on Battle-stats the game shows the new zone after logging in again (Kick player does that, and saves); on Kaysanrooms it shows straight away. It's kept when the servers stop with **q** or when the game closes.
- **Kick player:** changes are saved when a player is kicked, so this also works as a save.

In a list, type an item's number, its ID, or part of its name; a whole name picks that item even when it's also part of other names. Pressing Enter goes back. Changes to a player only work while that player is logged in. Each command is shown as it runs.

The lists come from the installed server, so they always match its version. Their English names come from a list built into ZZZPSTools; a newer list is downloaded from this repository when there is one.

### Kaysanrooms

Kaysanrooms is a third server, from Kayson (gitlab.com/na-group9403544/kaysanrooms, branch `kaysanroomswithparse`), for the newest CN Beta clients. `setup` offers two entries:
- **Kaysanrooms** is the branch `kaysanroomswithparse`. It imports the live game's voice files before your first login, so live audio is hidden there. Do that through Setup, Settings > Voices, or `ZZZPSTools voices [yes]`.
- **Kaysanrooms (no voices)** is the branch `main`. It has no voice downloads and different game fixes, and it keeps live audio.

Putting the live game's voices in, on Kaysanrooms:
- **Which files:** those the beta lacks. They come from live audio's copy when it has them (as links, which take no extra space), else from the live game, copied. No file of the beta's is replaced.
- **The live game must be the version Kaysanrooms takes its voices from.** ZZZPSTools checks that first: from an older or newer live game nothing is copied, and it says which it is.
- **Finding the live game:** the usual folders are looked in. If it isn't found, `ZZZPSTools voices` and the button in Settings ask for its folder.
- **`rollback`** to a Kaysanrooms build offers the voices again when live audio on the other server has taken them out.

Keeping the voices through a client update, on Kaysanrooms:
- **Why:** when the client changes (3.5.2 to 3.5.3, say), the game clears most of its voices as it starts and downloads them again, though they're the same: 8.6 of 10.2 GB with one language.
- **What ZZZPSTools does:** Play and `run` keep a second name (a hard link) of each voice file in `held-voices` in the game folder. When the game has cleared its voices, they're put back before it checks its files, and it says "The game cleared 87 voice files after its update. ZZZPSTools put them back, so they aren't downloaded again." A voice that really changed is still downloaded, and one you took out in the game stays out. This covers every voice language you have, with or without the live game, and only when the game is started from ZZZPSTools.
- **Space:** none extra while you're on Kaysanrooms. On another server the game deletes its Kaysanrooms voices, and the held ones then take their full 10 to 25 GB, and go back in when you return. A file that the other server also has, such as its own voice pack, is still downloaded again. Settings shows their size with a **Delete** button; `ZZZPSTools voices delete` does the same.
- **The game's drive must be NTFS.** On one that can't hold hard links nothing is held, and the game downloads its voices as it would without ZZZPSTools.

Both need:
- **Python 3**, which runs its file server. Get it from <https://www.python.org/downloads/> and tick "Add python.exe to PATH" in its installer. The Microsoft Store's `python` shortcut doesn't count. Without it, Setup says "Kaysanrooms needs Python 3, and it isn't installed on this PC (the Microsoft Store's python shortcut doesn't count), so nothing was changed." and `run` says the same with "to run" and "so nothing was started".
- **Port 18080** to be free, for that file server. When it isn't, `run` names the program holding it and says "Close that program, then run `ZZZPSTools run` again. If it's remielle-dpsv.exe, remielle-sdksv.exe, remielle-gamesv.exe or python.exe, servers started some other way are still running."
- **The game client the commit was made for.** A commit can be made for one exact game file. If yours is different, Setup says "Use the game client this commit was made for, or run Setup again and pick an older commit under Version > "An older commit..." that fits your game." and changes nothing.
- **Administrator rights:** its launcher is `kaysan.exe`, and Windows asks for them each time the game starts.

Also:
- Battles are filed from `data\battlestats` into `data\battlestats\<session>\B..` folders. The server's own raw captures in `data\logs\battlestats` are left alone. The Battles screen lists the selected server's battles.
- Rotations show in the game straight away, without logging in again.
- Its combat logger is part of its patch: a prebuilt one, in `zzzanalpromax.dll` from CNBetaWin3.5.3 (up to 3.5.2, in `kaysan_ui_<digits>.dll`). There is no logger to choose; Setup only asks to download Node.js for it when that's missing. See "Combat logger" below.
- ZZZPSTools keeps a local copy of the Kaysanrooms repo in `mirrors\kaysanrooms\`, because gitlab.com allows only 60 web requests an hour.

## Combat logger

A combat logger is a custom `thaumiel.dll` that records every hit of a battle in detail. ZZZPSTools doesn't include one. If you already have one, ZZZPSTools can use it with the Battle-stats server:
- `setup` asks "Do you have a combat logger (a custom thaumiel.dll)?", and the window's Settings shows it;
- `ZZZPSTools run --logger` and `--no-logger` turn it on or off;
- everything it makes is copied into each battle's folder (see "Battle logs" above).

**Each battle with a logger takes about 70 MB.** Nearly all of that is the logger's raw captures: `.tsv` files, which it marks as hidden. Neither ZZZPSTools nor ZZZ Combat Analytics reads those, so to free space you can delete the ones in old battle folders (`data\logs`, or `data\battlestats` on Kaysanrooms); FAQ.md has a command that does it. Keep the `.pb`, `_loadout.json`, `combat-log.json` and `battle.txt` files: the Battles screen shows a battle from them.

**Kaysanrooms** has a prebuilt logger as part of its patch, so there is nothing to set up: Settings and `status` show it as "part of Kaysanrooms", and ZZZPSTools copies its report into each battle folder, as it does for a kept logger. It also needs Node.js to make its files.

A logger needs Node.js to make its files. When Node.js isn't on the PC, ZZZPSTools offers to download it (about 40 MB from nodejs.org, checked against nodejs.org's own checksum) into `Combat Logs\.tools\node\` in the game folder. Nothing is installed on the rest of the PC, and there's no administrator prompt. On disk, Node.js takes about 100 MB in the game folder and another 100 MB in `toolchain/node/` in the ZZZPSTools folder, so another game folder needs no second download.
- It asks during `setup` (also when you keep the logger you have), when `run --logger` turns the logger on, when you answer Yes to keeping a logger that `run` asks about, and on **Turn it on** and **Use a newer file…** in Settings.
- On Kaysanrooms, `setup` asks too.
- If you say No, the logger stays in but can't make its files, and the battles' loose files stay in `data\logs` (`data\battlestats` on Kaysanrooms) until it can. `setup` asks again next time.
- When Node.js is missing, `run` says so before the game starts, and Play shows it on its card.

A logger made for another game version switches itself off. With the upstream Remielle server it's never used: the normal `thaumiel.dll` goes back in, and ZZZPSTools keeps its copy of the logger.

## Where it keeps things

Everything stays in the folder holding `ZZZPSTools.exe`:
- `state.zon`;
- `settings.zon`, the window's own settings (theme, and whether to show new updates);
- `webview/`, the window's own browser data;
- `toolchain/` (Zig, and Node.js in `toolchain/node/` once ZZZPSTools has downloaded it for the combat logger);
- `sources/` and `builds/`;
- `data/` (the servers' saves, and Battle-stats' battle logs in `data/logs`: a folder per session, with a folder per battle in it, such as `data/logs/2026-10-22_14-45-10/B01 53028 PHX-VEL-REM/`; see "Battle logs" above; Kaysanrooms' battles go in `data\battlestats\<session>\B..` folders the same way);
- `server-logs/` (only when server logs are on);
- `backups/`: saves backed up by `setup`, `update` and `rollback` (`Persistent-<date>` folders) and by `import-save`, the character unlock and Loadout's **Put on** (`USD_<uid>-<date>.bin` files; a second backup in the same second gets `-2`). To restore one, stop the servers, then copy a folder's contents back into `data\Persistent`, or use `ZZZPSTools import-save` with a file. To keep a `Persistent-<date>` folder for good, rename it: a renamed one is never tidied away;
- `names.json`, the last downloaded list of names (once one has been downloaded);
- `gameinfo.json` and `images/`, the window's names, rotations and pictures from zzz.nanoka.cc and zzz.gachabase.net, and the newest rotations' buff texts from endgame.moe. They're downloaded again when missing, so both are safe to delete;
- `commits.zon`, what ZZZPSTools has read about server and patch commits (their game versions and the like), so the next commit list loads quickly. It is only a cache: if it is missing or damaged it is read again, and it is safe to delete;
- `ZZZPSTools.log`, with the one before it as `ZZZPSTools.log.old`: what the last commands showed and found out. When a command fails, its last line points to this file; send it when asking for help. It contains folder paths, which include your Windows user name;
- `mirrors/`: ZZZPSTools' local copy of the Kaysanrooms repo (`mirrors\kaysanrooms\`), so gitlab.com's limit of 60 web requests an hour doesn't get in the way. It is downloaded again when missing, so it is safe to delete;
- `run.lock`, while `run`, `setup`, `update`, `rollback`, `import-save`, `clean`, `verify` or `live-audio` is active. The window's Settings buttons take it too while they work.

The game stays where you put it. Besides its own files, `setup` and `update` put `remielle.exe` and `thaumiel.dll` there (Battle-stats), or `kaysan.exe`, `kaysan_ui_<digits>.dll` and either `kaysan_base_<digits>.dll` (up to CNBetaWin3.5.2) or `zzzanalpromax.dll` (from 3.5.3) (Kaysanrooms). Node.js for the combat logger, if ZZZPSTools downloaded it, is in `Combat Logs\.tools\node\` there. With live audio on, the game folder also holds `live-audio` (the copy of the live audio, and second names for the beta's own audio files), and while you play the beta's audio files are swapped for the live ones; they're put back when the game closes. Updating with hdiff packages can also leave `<package name>_backup.tar.zst` (if you ticked Back up). While a package update runs, the game folder holds a file named `.zift-package-update`; it's removed when the update ends, and stays only after a crash during the swap or a swap that couldn't be put back (see "If it's stopped part-way" above). Zift's work folders (`.zift-work`, `.zift-work-<number>`) in the game folder are temporary, though `.zift-work` also remembers which files an update left as they were.

Keep that folder somewhere short that you own, such as `C:\ZZZPSTools`. It can't be inside Program Files, and its path can be at most 120 characters.

## Reporting a problem

Check [FAQ.md](FAQ.md) first. If it doesn't help, open an issue at <https://github.com/mcbeaver98/ZZZPSTools/issues> with:
- what you did and what ZZZPSTools said, with the code if it showed one ("report it with this code: ...");
- `ZZZPSTools.log` from the ZZZPSTools folder, and `ZZZPSTools.log.old` if the problem was the command before. Copy both somewhere else before you try again: `setup`, `update`, `run` and similar commands each start a new log, in the window too, and only one older log is kept;
- if it said the server or the patch didn't build: `build.log`, at the path it showed after "Full build log:". `ZZZPSTools.log` only has the end of it;
- if a server stopped or misbehaved while you played: the `.log` files in `server-logs\`. They're only there when server logs are on, so if there aren't any, tick **Save server logs** on Play (or use `run --logs`) and make the problem happen again.

The logs can contain folder paths, which include your Windows user name and your own folder names. Look them over, and replace anything you don't want public before you attach them.

## Credits and notice

ZZZPSTools brings together other people's work. Thanks to:
- **xeondev:** Remielle, the original server, and Thaumiel, its patch (git.xeondev.com);
- **analytics.moe:** the Battle-stats server and patch;
- **Kayson:** Kaysanrooms, the Remielle-based server and patch for the newest CN Beta clients, with its prebuilt combat logger (gitlab.com/na-group9403544/kaysanrooms);
- **DynamiByte:** Zift, which updates the game;
- **Kodie and Chewwy:** live audio follows the method of their LiveAudio script;
- **HatchZip** (github.com/xevrion/hatchzip): the idea of freeing an archive's space while it's unpacked;
- **kowa:** the window's Battles screen;
- **zzz.nanoka.cc, zzz.gachabase.net and endgame.moe:** the window's names, rotations and pictures, and the newest rotations' buff texts. The window downloads them for you and keeps them next to `ZZZPSTools.exe` (see "Where it keeps things"), never in this repository.

ZZZPSTools is not affiliated with or endorsed by HoYoverse. Zenless Zone Zero and its characters, names and artwork are trademarks and copyright of COGNOSPHERE PTE. LTD.

## Building

ZZZPSTools uses Zig 0.17.0 and the Zift fork, <https://github.com/mcbeaver98/Zift>, cloned next to this repo as `../Zift` and checked out at the commit in `.github/zift-commit`.

    zig build -Doptimize=ReleaseSafe
    zig build test --summary line

Every build has the window. Only the window needs Windows 10 version 1607 or later and the WebView2 Runtime; the command line runs on any Windows 10.

GitHub runs the tests on every push. Pushing a `vX.Y.Z` tag that matches the version in `build.zig.zon`, the one place it's written, builds `ZZZPSTools-vX.Y.Z.zip` into a draft release, which is published by hand. Both workflows check Zift out at the commit in `.github/zift-commit`.

## License

AGPL-3.0, because it builds in Zift's AGPL-3.0 code. See `LICENSE`.

`src/zig_git.zig` (and its test data in `src/git/testdata/`) is Zig 0.17.0's git client, under the MIT licence (Copyright (c) Zig contributors); its notice is at the top of that file.

`src/webview.zig` holds interface layouts and IDs from Microsoft's WebView2 SDK, under the BSD-3-Clause licence. Its notice, in full:

    Copyright (C) Microsoft Corporation. All rights reserved.

    Redistribution and use in source and binary forms, with or without
    modification, are permitted provided that the following conditions are
    met:

       * Redistributions of source code must retain the above copyright
    notice, this list of conditions and the following disclaimer.
       * Redistributions in binary form must reproduce the above
    copyright notice, this list of conditions and the following disclaimer
    in the documentation and/or other materials provided with the
    distribution.
       * The name of Microsoft Corporation, or the names of its contributors
    may not be used to endorse or promote products derived from this
    software without specific prior written permission.

    THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
    "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
    LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
    A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
    OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
    SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
    LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
    DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
    THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
    (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
    OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
