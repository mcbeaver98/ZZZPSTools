// The preview's fake engine. Open the page in an ordinary browser (there is no WebView2 there) and
// this answers the page's calls with made-up data, in the shapes the real engine sends: every
// command in the engine's table, every screen in its menu, the `facts`, `activity`, `task`,
// `theme`, `closing`, `stopping`, `stopped`, `changed` and `error` events, and tasks that run on timers with
// real progress and real questions, Play's run among them (its state in the task's snapshots). A
// small "Preview" control at the bottom right changes what the fake engine says, so every state of
// the window can be looked at.
//
// The exe serves an empty file here, and inside the window `chrome.webview` exists, so none of
// this runs there. Nothing here comes from a real PC: names, paths and numbers are made up.
(function () {
  "use strict";
  if (window.chrome && window.chrome.webview) return;

  // ---- Messages to the page ----

  const listeners = [];

  function send(message) {
    setTimeout(function () {
      listeners.forEach(function (fn) { fn({ data: message }); });
    }, 0);
  }

  function event(name, data) {
    send({ event: name, data: data });
  }

  // ---- What the fake PC is like (the Preview control changes these) ----

  const version = "0.1.0";
  const named = "CNBetaWin3.4.2";
  const cfg = { theme: "follow", show_updates: true, other_updates: false };
  // The page's address says which states to start in: #first,programfiles,blocked,buildfails,verifyproblems.
  const flags = window.location.hash.replace(/^#/, "").split(",");
  const world = {
    installed: flags.indexOf("first") >= 0 ? "none" : "battlestats", // an id in `serverInfo`, or "none"
    servers: "stopped",       // "stopped" | "here" | "terminal"
    game: false,              // the game is running
    logger: "on",             // "on" | "off" | "gone" | "unasked" | "none"
    live: "off",              // "on" | "off" | "none"
    held: flags.indexOf("held") >= 0 ? "10.9 GB" : null, // Kaysanrooms' held voices that take space
    unpacking: flags.indexOf("unpacking") >= 0, // a full client is part unpacked, its archive part used up
    folder: flags.indexOf("programfiles") >= 0 ? "program_files" : "ok", // the ZZZPSTools folder
    site: flags.indexOf("blocked") >= 0 ? "blocked" : "ok",               // a download site
    build: flags.indexOf("buildfails") >= 0 ? "fails" : "ok",             // the server's build
    verify: flags.indexOf("verifyproblems") >= 0 ? "problems" : "ok",     // Verify's result
    avail: "none",            // Update: "game" | "build" | "both" | "none" | "partway" | "stepped" | "mismatch"
    back: "none",             // Update's Go back: "can" | "cant" | "none"
    other: false,             // another server has a newer version
    offline: false,           // the sites can't be reached: the saved list of versions is used
    checking: false,          // the first check hasn't ended
    newer: null,              // a newer ZZZPSTools the window has heard of, e.g. "0.2.0"
    players: "several",       // Saves: "several" | "one" | "nobody"
    battles: "several",       // Battles: "several" (days) | "none" (yet) | "unreadable" (the build's reports)
    pictures: "all",          // the rotations and pictures got in the background after Setup and Update: "all" | "some" | "out"
    playFails: false,         // Play's run stops with an error while it checks (a port in use)
  };

  // The Change lane (src/gui/changes.zig): one change at a time, beside Play. The facts' `sending`,
  // and what the made-up server refuses (the Preview control changes these): the player is logged
  // out, or their bag is full; and whether it's an older one, without the loadout command.
  const lane = { busy: false, loggedOut: false, bagFull: false, oldServer: false };
  // The Character screen's made-up saves (the Preview control changes this): "ready", "none" (no
  // save yet) or "writing" (being written).
  // `noStats`: the build's stat tables can't be read, for Loadout.
  const charWorld = { save: "ready", noStats: false };

  // The update reminder was closed: hidden until the next launch.
  let reminderClosed = false;

  // catalog.offered: the servers Setup offers, in its order. Upstream remielle is off until its
  // zinni branch is supported; adding "upstream" turns it back on, here as in the engine.
  const offeredServers = ["battlestats", "kaysanrooms", "kaysanrooms-no-voices"];
  // Each server's Setup title, short name and notes (src/sourcetable.zig), and the versions
  // sentence setup.serverNotes ends its note with for the made-up list.
  const serverInfo = {
    "battlestats": {
      title: "Battle-stats (adds combat logs)", name: "Battle-stats",
      notes: "Remielle with battle stats added. After every battle it saves the battle's report and each agent's gear, shows a summary of damage, daze and anomaly, and fills the Battles screen. Works with a combat logger and ZZZ Combat Analytics.",
      versions: "One version: the newest CN Beta.",
    },
    "upstream": {
      title: "Upstream remielle", name: "Upstream remielle",
      notes: "The original Remielle server, by xeondev. It usually gets updates the soonest, but has the most limited feature set: no battle reports, summaries or Battles screen.",
      versions: "More versions to choose from, including Live (prod), which emulates the currently available live version of ZZZ.",
    },
    "kaysanrooms": {
      title: "Kaysanrooms", name: "Kaysanrooms",
      notes: "A Remielle-based server that supports the newest CN Beta clients first. It needs Python 3, and its patch installs a prebuilt combat logger.",
      versions: "One version: the newest CN Beta.",
    },
    "kaysanrooms-no-voices": {
      title: "Kaysanrooms (no voices)", name: "Kaysanrooms (no voices)",
      notes: "Kaysanrooms without voice downloads, and with different game fixes from Kaysanrooms. It needs Python 3, and its patch installs a prebuilt combat logger.",
      versions: "One version: the newest CN Beta.",
    },
  };
  // The first offered server that isn't installed, or null: only it is named under Other servers.
  function otherServer() {
    for (const id of offeredServers) if (id !== world.installed) return id;
    return null;
  }
  // Whether a server that isn't installed is offered.
  function otherOffered() { return otherServer() !== null; }

  // What the last check found, as updatescreen.News: "partway", "available", "tool", "other" or null.
  function newsOf() {
    if (world.installed === "none") return world.newer ? "tool" : null;
    if (world.avail === "partway" || world.avail === "stepped") return "partway";
    if (world.avail === "game" || world.avail === "build" || world.avail === "both") return "available";
    if (world.newer) return "tool";
    return world.other && otherOffered() ? "other" : null;
  }

  // The reminder and the dot, as the engine's checks.notice words them.
  function updateNotice() {
    const news = newsOf();
    if (!cfg.show_updates || running() || news === null) return { reminder: null, dot: false };
    let text;
    if (news === "partway") text = "An update stopped part-way.";
    else if (news === "available") text = "An update is available.";
    else if (news === "tool") text = "A new version of ZZZPSTools is available.";
    else if (!cfg.other_updates) return { reminder: null, dot: false };
    else text = otherName() + " has an update available.";
    return { reminder: reminderClosed ? null : text, dot: true };
  }

  // ---- The menu and the facts ----

  // One row per screen, as the engine's menu table has them. `needs` says what a row waits for.
  const screens = [
    { id: "play", label: "Play", group: "top", script: "screens/play.js" },
    { id: "battles", label: "Battles", group: "top", needs: "battlestats", script: "screens/battles.js" },
    { id: "character", label: "Character", group: "change", needs: "servers", script: "screens/character.js" },
    { id: "wengine", label: "W-Engine", group: "change", needs: "servers", script: "screens/wengine.js" },
    { id: "drivedisc", label: "Drive disc", group: "change", needs: "servers", script: "screens/drivedisc.js" },
    { id: "loadout", label: "Loadout", group: "change", needs: "servers", script: "screens/loadout.js" },
    { id: "rotations", label: "Shiyu Defense / Deadly Assault", group: "change", needs: "servers", script: "screens/rotations.js" },
    { id: "update", label: "Update", group: "manage", script: "screens/update.js" },
    { id: "setup", label: "Setup", group: "manage", script: "screens/setup.js" },
    { id: "saves", label: "Saves", group: "manage", script: "screens/saves.js" },
    { id: "settings", label: "Settings", group: "foot", script: "screens/settings.js" },
  ];

  function facts() {
    // No Battles screen without battle logs (sourcetable's battle_logs): only Battle-stats has them.
    const upstream = world.installed !== "battlestats" && world.installed !== "none";
    const notice = updateNotice();
    const menu = [];
    screens.forEach(function (screen) {
      if (screen.needs === "battlestats" && upstream) return;
      const off = screen.needs === "servers" && world.servers === "stopped";
      menu.push({
        id: screen.id, label: screen.label, group: screen.group, script: screen.script || null,
        off: off, hint: off ? "Start the servers to change this." : null, dot: screen.id === "update" && notice.dot,
      });
    });
    return {
      menu: menu,
      sending: lane.busy,
      servers: world.servers === "stopped" ? "Servers stopped" : "Servers running",
      game: world.game ? "Game running" : "Game not running",
      task: footerOf(current),
      set_up: world.installed !== "none",
      upstream: upstream,
      servers_state: world.servers,
      game_running: world.game,
      reminder: notice.reminder ? { text: notice.reminder, button: "Go to Update", screen: "update" } : null,
    };
  }

  let lastFacts = null;
  // Marks the Preview control's buttons again (the made-up run changes the servers and the game).
  let remark = function () {};

  // Sent only when they changed, as the engine does.
  function pushFacts() {
    if (world.servers === "stopped") rotationsStop();
    remark();
    const now = facts();
    const text = JSON.stringify(now);
    if (text === lastFacts) return;
    lastFacts = text;
    event("facts", now);
  }

  function dark() {
    return cfg.theme === "dark" || (cfg.theme === "follow" && !!window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches);
  }

  function theme() {
    return { setting: cfg.theme, dark: dark() };
  }

  if (window.matchMedia) {
    const query = window.matchMedia("(prefers-color-scheme: dark)");
    const changed = function () { if (cfg.theme === "follow") event("theme", theme()); };
    if (query.addEventListener) query.addEventListener("change", changed);
  }

  // ---- Settings' facts ----

  function busyReason() {
    if (world.servers === "terminal") return "The servers are running. Stop them in the command-line window they were started from first.";
    if (world.servers === "here") return "The servers are running. Stop them on Play first.";
    if (running()) return current.label + " is running. Wait for it to finish first.";
    return null;
  }

  function loggerPart() {
    if (world.installed === "kaysanrooms") {
      return { state: "bundled", note: "Part of Kaysanrooms: its patch brings its own combat logger, so there's nothing to switch here." };
    }
    if (world.installed !== "battlestats" || world.logger === "none") return null;
    return {
      state: world.logger,
      named: world.logger === "unasked" ? null : named,
      fits: true,
      has_copy: world.logger !== "gone",
    };
  }

  function livePart() {
    // Kaysanrooms puts in the live game's voices; its section shows with or without a copy.
    if (world.installed === "kaysanrooms") {
      return { copy: world.live === "none" ? null : "14.2 GB", on: false, imports: true, elsewhere: null, note: "Voices: Kaysanrooms downloads the game's voices (about 25 GB) at the login screen." };
    }
    if (world.live === "none") return null;
    return { copy: "14.2 GB", on: world.live === "on" };
  }

  // Setup's facts: what's installed (made up), and why its buttons are off.
  function setupFacts() {
    return {
      installed: world.installed === "none" ? null : {
        title: sourceName() + " for " + named,
        commits: "Server aaaa11112222, patch cccc33334444",
        folder: "D:\\Games\\ZZZ Beta",
      },
      busy: busyReason(),
      servers: world.servers,
      server_choice: offeredServers.length > 1,
    };
  }

  function settingsFacts() {
    return {
      theme: cfg.theme, show_updates: cfg.show_updates, other_updates: cfg.other_updates,
      others_usable: cfg.show_updates, version: version,
      newer: world.newer ? { text: "ZZZPSTools " + world.newer + " is available.", button: "Update ZZZPSTools", call: "update.tool" } : null,
      busy: busyReason(), logger: loggerPart(), live_audio: livePart(), held: world.held,
    };
  }

  // ---- The Update screen's facts (src/gui/updatescreen.zig's words, with made-up versions) ----

  const midGame = "CNBetaWin3.4.3";
  const newestGame = "CNBetaWin3.4.4";
  const olderGame = "CNBetaWin3.4.1";
  const otherNewest = "CNBetaWin3.4.5";
  const branch = "0.1.x";
  const finishFirst = "Finish the update that stopped first.";

  let checkedAt = Date.now() - 12 * 60000;
  let checkingNow = false;
  let builtNow = { server: "aaaa11112222", patch: "cccc33334444" };
  let previousBuild = { server: "1a2b3c4d5e6f", patch: "cccc33334444" };
  // The short id of a commit installed on purpose that isn't the newest, or null.
  let pickedCommit = null;
  // What the page last asked Update to do: {pick} ("finish" for Finish it), {commit}, or null.
  let updateArgs = null;

  function sourceName() { return (serverInfo[world.installed] || serverInfo.battlestats).name; }
  function otherName() { return serverInfo[otherServer() || "upstream"].name; }
  function numberPart(v) { return v.replace(/^[A-Za-z]+/, ""); }
  function partway() { return world.avail === "partway" || world.avail === "stepped"; }

  // updatescreen.checkedText.
  function checkedText() {
    const s = Math.floor((Date.now() - checkedAt) / 1000);
    if (s < 60) return "Checked just now";
    if (s < 3600) return "Last checked " + Math.floor(s / 60) + " min ago";
    if (s < 48 * 3600) return "Last checked " + Math.floor(s / 3600) + " h ago";
    return "Last checked " + Math.floor(s / 86400) + " days ago";
  }

  // updatescreen.likelyNote: `likely` is the game's version to `to`, oldest first.
  function likelyNote(from, to, likely) {
    if (likely.length < 2) return "Needs update files from " + from + ", one step at a time.";
    if (likely.length === 2) return "Needs an update file from " + from + " to " + to + ".";
    const steps = likely.length - 1;
    const words = ["two", "three", "four", "five", "six", "seven", "eight", "nine"];
    const parts = [];
    for (let i = 0; i < steps; i += 1) parts.push(likely[i] + " " + String.fromCharCode(0x2192) + " " + likely[i + 1]);
    return "Needs update files from " + from + ", probably " + (steps >= 2 && steps - 2 < words.length ? words[steps - 2] : steps) + ": " + parts.join(", then ") + ".";
  }

  function finishNote() {
    if (world.avail === "partway") return "The game is between " + named + " and " + midGame + ". The same .ziff file finishes it.";
    return "An update to " + newestGame + " stopped at " + midGame + ". Finish it carries on from there.";
  }

  // The made-up list of commits, newest first.
  const commitTitles = [
    "Tidy the made-up login step", "Speed up the made-up lobby", "Fix a made-up crash on exit", "Reword a made-up message",
    "Add a made-up debug switch", "Trim the made-up cache", "Update the made-up tables", "Smooth the made-up sync",
    "Rename a made-up helper", "Check a made-up edge case",
  ];
  const monthNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

  function hexId(n) {
    let x = (n * 2654435761 + 12345) >>> 0;
    let s = "";
    while (s.length < 40) {
      x = (Math.imul(x, 1103515245) + 12345) >>> 0;
      s += (x >>> 8).toString(16).padStart(6, "0");
    }
    return s.slice(0, 40);
  }

  const commitList = [];
  for (let i = 0; i < 30; i += 1) {
    const when = new Date(2026, 10, 12 - i * 2);
    const id = hexId(i + 1);
    commitList.push({
      id: id, short: id.slice(0, 12),
      title: commitTitles[i % 10] + (i >= 10 ? " " + (Math.floor(i / 10) + 1) : ""),
      details: i % 3 === 0 ? "Made-up details for this commit: what changed, and why it matters.\nA second made-up line." : null,
      date: when.getDate() + " " + monthNames[when.getMonth()] + (when.getFullYear() === new Date().getFullYear() ? "" : " " + when.getFullYear()),
      version: i < 6 ? named : i < 18 ? olderGame : i < 27 ? "CNBetaWin3.3.4" : "version unknown",
    });
  }

  // The task thrown when the sites can't be reached, or null (words.zig's words).
  function siteTrouble() {
    if (world.site === "blocked") return siteBlocked;
    if (world.offline) return siteOffline;
    return null;
  }

  function updateScreen() {
    const rows = [];
    let olderOff = null;
    if (partway()) {
      olderOff = finishFirst;
      rows.push({ kind: "finish", title: "An update stopped part-way", note: finishNote(), button: "Finish it", pick: "finish", commit: null });
    } else if (world.avail === "mismatch") {
      olderOff = "Set up again first: the game and the installed server are for different versions.";
      rows.push({
        kind: "mismatch", title: "The game is " + midGame + ", but the installed server is for " + named + ".",
        note: "Setup can update the game with a .ziff update file, or install a version for this game.", button: "Go to Setup", pick: null, commit: null,
      });
    } else {
      if (world.avail === "game" || world.avail === "both") {
        rows.push({
          kind: "game", title: newestGame + ": the newest game version", note: likelyNote(named, newestGame, [named, midGame, newestGame]),
          button: "Update", pick: "newest_game", commit: null,
        });
      }
      if (world.avail === "build" || world.avail === "both") {
        rows.push({
          kind: "build", title: "The newest server and patch for " + named,
          note: pickedCommit ? "No update file needed. It replaces the commit you picked on purpose." : "No update file needed.",
          button: "Update", pick: "newest_build", commit: commitList[0],
        });
      }
      if (!rows.length) rows.push({ kind: "none", title: "You're up to date", note: null, button: null, pick: null, commit: null });
    }
    let back;
    if (partway()) back = { can: false, reason: finishFirst };
    else if (world.back === "can") {
      back = { can: true, title: "The previous build", note: sourceName() + " for " + named + ": server " + previousBuild.server + ", patch " + previousBuild.patch + ".", button: "Roll back" };
    } else back = { can: false, reason: backReason() };
    const trouble = siteTrouble();
    return {
      installed: {
        title: sourceName() + " for " + named, commits: "Server " + builtNow.server + ", patch " + builtNow.patch,
        note: pickedCommit ? "You picked this commit on purpose. The newest on " + branch + " is " + commitList[0].short + "." : null,
      },
      failed: null,
      problem: trouble ? { text: isKaysan() ? "Can't reach gitlab.com to update ZZZPSTools' copy of Kaysanrooms, so its newest commits may be missing." : "Can't check for updates right now, so the saved list of versions is used. It may be out of date.", reason: trouble.words } : null,
      available: rows, older: { off: olderOff }, back: back, tool: toolSection(),
    };
  }

  // The ZZZPSTools section (updatescreen.zig's toolNews): the preview's newer release can be installed.
  function toolSection() {
    if (!world.newer) return null;
    return { title: "ZZZPSTools " + world.newer + " is available (this is " + version + ").", button: "Update ZZZPSTools", call: "update.tool" };
  }

  // Why Go back can't (rollback.reasonText, in the window's words).
  function backReason() {
    if (world.back === "cant") return "The previous build is for " + olderGame + ", but the game is now " + named + ". An update of the game can't be undone, so ZZZPSTools can't go back.";
    return "There's no previous build to go back to. One is kept when Update or Setup installs another.";
  }

  // The Update screen's facts.
  function updateFacts() {
    const setUp = world.installed !== "none";
    const label = running() ? current.label : null;
    const first = world.checking && setUp;
    return {
      checked: first ? null : checkedText(), checking: first || checkingNow,
      check_off: label ? label + " is running. Wait for it to finish first." : null,
      waiting: label && first ? "The update check waits until " + label + " has finished." : null,
      busy: busyReason(), servers: world.servers, set_up: setUp,
      screen: first ? null : setUp ? updateScreen() : {
        installed: null, failed: "ZZZPSTools isn't set up yet. Set it up first, in Setup.", problem: null, available: [],
        older: { off: null }, back: { can: false, reason: backReason() }, tool: toolSection(),
      },
      others: setUp && world.other && otherOffered() ? [{
        title: otherName() + " has an update",
        note: otherName() + " has " + otherNewest + ", which " + sourceName() + " doesn't have yet. You can switch servers in Setup.", button: "Go to Setup",
      }] : [],
    };
  }

  // What changed on the Update screen's account: the facts again, and the screen opened afresh.
  function updateChanged() {
    pushFacts();
    reshow();
  }

  // ---- The Activity ----

  const activity = [];

  function clock() {
    const now = new Date();
    return [now.getHours(), now.getMinutes(), now.getSeconds()].map(function (n) { return String(n).padStart(2, "0"); }).join(":");
  }

  function addActivity(level, text) {
    const line = { time: clock(), level: level, text: text };
    activity.push(line);
    if (activity.length > 3000) activity.shift();
    event("activity", line);
  }

  activity.push({ time: clock(), level: "info", text: "This is the preview, with made-up data." });

  // ---- Tasks (one at a time, on timers) ----

  // What a task throws to end early, as the engine's errors do.
  const INTERRUPTED = { name: "Interrupted" };
  const ABORTED = { name: "Aborted" };
  const REPORTED = { name: "Reported" };

  let lastTask = 0;
  let lastQuestion = 0;
  let current = null;

  function running() {
    return !!current && current.state !== "ended";
  }

  function percentOf(p) {
    if (!(p.total > 0)) return undefined;
    return Math.floor(Math.min(p.done, p.total) * 100 / p.total);
  }

  // The engine's words under a bar: "37% · 1.56 GB of 4.21 GB · 5,254 of 14,200 files · 312 MB/s".
  function sizeText(n) {
    if (n >= 1e9) return (n / 1e9).toFixed(2) + " GB";
    if (n >= 1e6) return Math.floor((n + 500000) / 1e6) + " MB";
    if (n >= 1e3) return Math.floor((n + 500) / 1e3) + " KB";
    return n + " bytes";
  }

  function grouped(n) {
    return String(n).replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  }

  function amount(n, unit) {
    return unit === "bytes" ? sizeText(n) : grouped(n);
  }

  function progressText(p) {
    const bits = [];
    const percent = percentOf(p);
    if (percent !== undefined) bits.push(percent + "%");
    if (p.total > 0) bits.push(amount(p.done, p.unit) + " of " + amount(p.total, p.unit));
    else if (p.done > 0) bits.push(amount(p.done, p.unit));
    if (p.files) bits.push(grouped(p.files.done) + " of " + grouped(p.files.total) + " files");
    if (p.speed) bits.push(sizeText(p.speed) + "/s");
    return bits.join(" · ");
  }

  // "8 s so far", "2 min 5 s so far".
  function soFar(seconds) {
    if (seconds < 60) return seconds + " s so far";
    return Math.floor(seconds / 60) + " min " + (seconds % 60) + " s so far";
  }

  function snapshot(t) {
    let progress = null;
    if (t.progress) {
      progress = { label: t.progress.label, done: t.progress.done, total: t.progress.total, unit: t.progress.unit };
      const percent = percentOf(t.progress);
      if (percent !== undefined) progress.percent = percent;
      if (t.progress.files) progress.files = { done: t.progress.files.done, total: t.progress.files.total };
      progress.text = progressText(t.progress);
    }
    // The real engine writes these words from the task's row (src/gui/commands.zig); a row that
    // says nothing gets the engine's own defaults.
    const own = t.ends || {};
    const stop = t.state === "ended" ? null : {
      button: own.stopButton || "Stop", question: own.stopQuestion || "Stop this?",
      note: own.stopNote || "A download or build already under way finishes first, so stopping can take a little while.",
      confirm: own.stopConfirm || "Stop", stopping: "Stopping after this step...",
    };
    const headings = Object.assign({ done: "Done", failed: "Stopped with an error", stopped: "Stopped", cancelled: "Cancelled" }, own.headings);
    // What hasn't changed: under a stop, a cancel, or a failure the task didn't explain itself.
    const reasoned = t.outcome === "failed" && !t.reported;
    const unchangedApplies = !t.changing && (t.outcome === "stopped" || t.outcome === "cancelled" || reasoned);
    const unchanged = unchangedApplies ? own.unchanged || null : null;
    const carryOn = t.outcome === "stopped" ? own.carryOn || null : null;
    const again = t.outcome && t.outcome !== "done" ? (own.again === undefined ? "Try again" : own.again) : null;
    const end = t.state === "ended" ? {
      heading: headings[t.outcome], unchanged: unchanged, carry_on: carryOn, again: again, back: own.back || "Back",
      file: t.outcome === "failed" ? t.fileLabel || null : null,
    } : null;
    const out = {
      id: t.id, name: t.name, label: t.label, title: t.title, screen: t.screen, state: t.state, step: t.step || null,
      lines: t.lines.map(function (line) { return { level: line.level, text: line.text }; }),
      progress: progress, waiting: t.quiet ? soFar(t.quiet) : null, question: t.question, outcome: t.outcome, stop: stop, end: end,
    };
    // A run task's state once `run` has said it, with the servers card's words (left out otherwise).
    if (t.run) out.run = Object.assign({}, t.run, { words: runWords(t.run, t.runSteps) });
    // An ended run task's reasons, as taskstate.reasonsOf picks them (left out otherwise).
    if (t.runTask && t.state === "ended") out.reasons = reasonsOf(out.lines);
    return out;
  }

  // taskstate.reasonsOf: the lines from the first failure to the end, or with none, the warnings.
  function reasonsOf(lines) {
    for (let i = 0; i < lines.length; i++) if (lines[i].level === "failure") return lines.slice(i);
    return lines.filter(function (line) { return line.level === "warning"; });
  }

  // taskstate.runWords: the servers card's words for `run`'s state and the steps it reported.
  // Per server: Kaysanrooms starts the game with kaysan.exe (sourcetable's launcher).
  function gameStepUnder() { return "Windows will ask for permission: " + (isKaysan() ? "kaysan.exe" : "remielle.exe") + " needs administrator rights to start the game with the patch."; }
  function isKaysan() { return world.installed.indexOf("kaysanrooms") === 0; }
  const bannerTip = "Next time, switch the voice language on the title screen: no kick needed.";
  const stepWords = {
    checking: "The game and the patch are ready.",
    filing: "Last session's battles are filed.",
    servers: "The servers are ready.",
    game: "Starting the game.",
  };

  function runWords(r, steps) {
    const w = { state: "", note: null, steps: [], live: null, logger: null, button: null, kick_off: null, live_off: null, language: null, replaced: null };
    if (r.phase === "starting") {
      w.state = "Starting";
      w.button = "stop";
      // Kick and Live audio are off while it starts; Kick too once it's stopping or stopped.
      w.kick_off = stillStarting;
      w.live_off = stillStarting;
      w.steps = steps.map(function (step, i) {
        return { text: stepWords[step], under: step === "game" ? gameStepUnder() : null, done: i + 1 < steps.length };
      });
    } else if (r.phase === "running" || r.phase === "confirm_stop") {
      // The local time the servers got ready.
      if (r.since !== null) {
        const at = new Date(r.since * 1000);
        w.state = "Running since " + pad2(at.getHours()) + ":" + pad2(at.getMinutes());
      } else w.state = "Running";
      w.note = "· the game is running";
      if (r.phase === "running") w.button = "stop_servers";
      // Play's banner, above the servers card and its Kick.
      if (r.language) {
        w.language = {
          title: "You added " + r.language + " voices. They're silent until the game has the rest of them:",
          steps: ["Click Kick below.", "Let the game download the rest on the title screen (once, 1 to 2 GB).", "Wait until live audio is back in, then log in."],
          tip: bannerTip,
        };
      }
      if (r.replaced) {
        w.replaced = {
          title: "The game put its own " + r.replaced + " voices over live audio's, because the voice language was switched in the game. They're silent until a kick:",
          steps: ["Click Kick below.", "Wait until live audio is back in, then log in."],
          tip: bannerTip,
        };
      }
      if (r.phase === "running" && r.live === "waiting") w.live = "Live audio goes in after the game's next file check.";
    } else if (r.phase === "stopping") {
      w.state = "Saving and stopping…";
      w.kick_off = kickStopped;
    } else if (r.live === "coming_out") {
      // `run` waits for the game to close to put the beta's audio back.
      w.state = "Stopped";
      w.note = "Waiting for the game to close, to put the beta's audio back.";
      w.button = "leave";
      w.kick_off = kickStopped;
    } else {
      w.state = "Stopped";
      w.button = "start";
      w.kick_off = kickStopped;
      if (r.saved === true) w.note = "Changes are saved. You can safely close the game now.";
      else if (r.saved === false) w.note = "Not every change could be saved. The Activity says why.";
    }
    if (r.logger && (r.phase === "starting" || r.phase === "running")) w.logger = "The combat logger is active.";
    return w;
  }

  // The menu's footer for the task running, or null.
  function footerOf(t) {
    if (!t || t.state === "ended") return null;
    if (t.state === "asking") return t.label + " needs an answer";
    const percent = t.progress ? percentOf(t.progress) : undefined;
    if (percent !== undefined) return t.label + " running \u00b7 " + percent + "%";
    return t.label + " running";
  }

  function postTask() {
    event("task", current ? snapshot(current) : null);
    pushFacts();
  }

  function sleep(t, ms) {
    return new Promise(function (resolve, reject) {
      setTimeout(function () {
        if (t.stopAsked) reject(INTERRUPTED);
        else resolve();
      }, ms);
    });
  }

  // What a task's steps can do.
  function apiFor(t) {
    const api = {
      say: function (level, text) {
        addActivity(level, text);
        t.lines.push({ level: level, text: text });
        t.said += 1;
        if (t.lines.length > 200) t.lines.shift();
        postTask();
      },
      sleep: function (ms) { return sleep(t, ms); },
      // The first launch's step the task has reached.
      step: function (name) { t.step = name; postTask(); },
      // A step with real progress, ten updates a second at most. `more` can name `files` (a count
      // beside the bytes), `speed` (bytes a second, said; true works it out) and `inner` (a step inside it).
      work: function (label, total, unit, ms, more) {
        const steps = Math.max(1, Math.round(ms / 100));
        const extra = more || {};
        function at(i) {
          const p = { label: label, done: Math.round(total * i / steps), total: total, unit: unit };
          if (extra.files) p.files = { done: Math.round(extra.files * i / steps), total: extra.files };
          if (extra.speed && i > 0 && i < steps) p.speed = extra.speed === true ? Math.round(total / (ms / 1000)) : extra.speed;
          return p;
        }
        t.progress = at(0);
        postTask();
        let i = 0;
        function next() {
          return sleep(t, 100).then(function () {
            i += 1;
            t.progress = at(i);
            postTask();
            return i < steps ? next() : undefined;
          });
        }
        return next().then(function () { t.progress = null; postTask(); });
      },
      // A quiet stretch (a build): no bar, only how long it has been going.
      quiet: function (ms) {
        t.quiet = 8;
        postTask();
        const timer = setInterval(function () { t.quiet += 1; postTask(); }, 1000);
        function over() { clearInterval(timer); t.quiet = null; postTask(); }
        return sleep(t, ms).then(over, function (err) { over(); throw err; });
      },
      // The task has started changing things: a stop or failure no longer says "nothing changed".
      changing: function () { t.changing = true; },
      // The player asked to stop (a cancelled question that was a Stop, not a Cancel).
      stopAsked: function () { return t.stopAsked; },
      // A file the ending can open.
      offer: function (label) { t.fileLabel = label; },
      // A step whose size isn't known: the bar cycles.
      wait: function (label, ms) {
        t.progress = { label: label, done: 0, total: 0, unit: "items" };
        postTask();
        return sleep(t, ms).then(function () { t.progress = null; postTask(); });
      },
      // A run task's state (Events.runState), kept in its snapshot with the steps it reported while
      // starting, each once, in order.
      runState: function (r) {
        if (r.phase === "starting" && t.runSteps.indexOf(r.step) < 0) t.runSteps.push(r.step);
        t.run = Object.assign({}, r);
        postTask();
      },
      // The page's next key for the play loop (play.key), or null.
      nextKey: function () { return t.keys.length ? t.keys.shift() : null; },
      // The UID box's text to kick (play.kick), once, or null.
      kickAsked: function () {
        const text = t.kickText;
        t.kickText = null;
        return text;
      },
      ask: function (question) {
        lastQuestion += 1;
        question.id = lastQuestion;
        // The lines since the last answer, as the engine's `before`; a question with a note shows the note instead.
        question.before = question.note ? [] : t.lines.slice(Math.max(0, t.lines.length - (t.said - t.answeredAt))).map(function (line) { return { level: line.level, text: line.text }; });
        t.question = question;
        t.state = "asking";
        postTask();
        return new Promise(function (resolve, reject) { t.waiting = { resolve: resolve, reject: reject, question: question }; });
      },
    };
    return api;
  }

  function outcomeOf(err, stopAsked) {
    if (err === null) return "done";
    if (err === INTERRUPTED || stopAsked) return "stopped";
    if (err === ABORTED) return "cancelled";
    return "failed";
  }

  // Settings' tasks end with Done and have no Try again.
  const settingsEnds = { stopNote: "Nothing else is changed.", back: "Done", again: null };

  // The background check after a Setup or Update that changed the install (src/gui/startcheck.zig): its
  // lines reach the Activity with no task and no bar, with made-up numbers (230 pictures and 93
  // rotations were missing). It says it's getting them once the first one has come, and the Preview
  // control picks how many it got (with gachabase out of reach, nanoka's still come). A task that starts
  // meanwhile pauses it, quietly, and it carries on once that task has ended.
  let background = null;
  let backgroundPaused = false;

  function picturesInBackground() {
    backgroundPaused = false;
    const got = { all: 230, some: 227, out: 37 }[world.pictures] || 230;
    background = setTimeout(function () {
      addActivity("info", "Getting rotations and pictures in the background...");
      background = setTimeout(function () {
        background = null;
        addActivity("info", "Got " + got + " pictures and 93 rotations.");
      }, 4000);
    }, 600);
  }

  function pauseBackground() {
    if (background === null) return;
    clearTimeout(background);
    background = null;
    backgroundPaused = true;
  }

  function launch(spec) {
    pauseBackground();
    lastTask += 1;
    const t = {
      id: lastTask, name: spec.name, label: spec.label || "Settings", title: spec.title, screen: spec.screen || "settings", ends: spec.ends || settingsEnds,
      state: "running", lines: [], said: 0, answeredAt: 0, progress: null, question: null, outcome: null, stopAsked: false, waiting: null,
      quiet: null, changing: false, fileLabel: null, reported: false,
      // Play's run: its state, the steps it reported, the page's keys and kick, and its close box's words.
      runTask: !!spec.runTask, closing: spec.closing || null, run: null, runSteps: [], keys: [], kickText: null,
    };
    current = t;
    postTask();
    const api = apiFor(t);
    Promise.resolve().then(function () { return spec.run(api); }).then(function () { return null; }, function (err) { return err || REPORTED; }).then(function (err) {
      // A run that returns has stopped the servers as asked: done, even after a window Stop.
      const outcome = t.runTask && err === null ? "done" : outcomeOf(err, t.stopAsked);
      t.reported = err === REPORTED;
      // An error the task didn't explain is explained as the engine does, in words.zig's.
      if (outcome === "failed" && err && err.words) api.say("failure", err.words);
      if (outcome === "stopped") api.say("warning", "Stopped.");
      else if (outcome === "cancelled") api.say("warning", "Cancelled.");
      t.state = "ended";
      t.outcome = outcome;
      t.question = null;
      t.waiting = null;
      postTask();
      taskEnded();
      const brought = (spec.name === "setup" || spec.name === "setup.first" || spec.name === "update") && t.changing;
      if ((brought || backgroundPaused) && world.installed !== "none") picturesInBackground();
    });
  }

  // Stop: the running task stops, and a waiting question is cancelled.
  function stopTask() {
    const t = current;
    if (!running()) return;
    t.stopAsked = true;
    if (t.waiting) {
      const waiting = t.waiting;
      t.waiting = null;
      t.question = null;
      waiting.reject(ABORTED);
    }
    t.state = "stopping";
    postTask();
  }

  function startTask(spec) {
    if (running()) return { text: current.label + " is running. Wait for it to finish, or stop it first." };
    launch(spec);
    return null;
  }

  const doesNotFit = { text: "That answer doesn't fit the question." };

  // Checks an answer against its question, as the engine does; throws when it doesn't fit.
  function parseAnswer(question, args) {
    if (args.kind === "cancel") return { cancel: true };
    if (args.kind !== "answer" || !("value" in args)) throw doesNotFit;
    const value = args.value;
    if (question.kind === "yes_no") {
      if (typeof value !== "boolean") throw doesNotFit;
    } else if (question.kind === "choose") {
      if (!Number.isInteger(value) || value < 0 || value >= question.choices.length) throw doesNotFit;
    } else if (question.kind === "text") {
      if (typeof value !== "string") throw doesNotFit;
    } else if (question.kind === "toggles") {
      if (!Array.isArray(value) || value.length !== question.items.length) throw doesNotFit;
      value.forEach(function (v) { if (typeof v !== "boolean") throw doesNotFit; });
    }
    return { cancel: false, value: value };
  }

  function answerQuestion(args) {
    const t = current;
    const waiting = t && t.waiting;
    if (!waiting || !args || typeof args !== "object" || args.question !== waiting.question.id) throw doesNotFit;
    const parsed = parseAnswer(waiting.question, args);
    t.answeredAt = t.said;
    t.waiting = null;
    t.question = null;
    t.state = t.stopAsked ? "stopping" : "running";
    postTask();
    if (parsed.cancel) waiting.reject(ABORTED);
    else waiting.resolve(parsed.value);
  }

  // ---- What the tasks do (made up) ----

  function needStopped(api) {
    if (world.servers === "stopped") return;
    api.say("failure", world.servers === "here"
      ? "The servers are running. Stop them first."
      : "The servers are running. Stop them first, in the command-line window they were started from.");
    throw REPORTED;
  }

  // The words below are the engine's, in the window's wording where src/gui/wording.zig has a row.
  const loggerFileQuestion = "The combat logger file (its thaumiel.dll)";

  // A file that doesn't fit the game: said and asked about as the engine does. A name with "old"
  // in it is made for an older game, to show the question. True when the logger goes in.
  async function fitsOrAsk(api, file) {
    if (!/old/i.test(file)) return true;
    api.say("warning", "It was made for CNBetaWin3.3.3, but the game is " + named + ", so it will switch itself off.");
    if (await api.ask({ kind: "yes_no", label: "Turn it on anyway?", default: false })) return true;
    api.say("info", "A logger made for " + named + " can be picked with Use a newer file.");
    return false;
  }

  const tasks = {
    "logger.on": {
      name: "logger.on", title: "Turning the combat logger on",
      run: async function (api) {
        needStopped(api);
        if (world.logger === "gone") {
          const file = await api.ask({ kind: "text", label: loggerFileQuestion, default: null });
          if (!file.trim()) {
            api.say("info", "The combat logger stays off.");
            return;
          }
          await api.sleep(700);
          if (!(await fitsOrAsk(api, file))) return;
        } else if (world.logger !== "on") {
          await api.sleep(700);
        }
        world.logger = "on";
        api.say("success", "The combat logger is on.");
      },
    },
    "logger.off": {
      name: "logger.off", title: "Switching to the normal .dll",
      run: async function (api) {
        needStopped(api);
        await api.sleep(800);
        world.logger = "off";
        api.say("info", "The combat logger is off. Turn it on again here in Settings.");
      },
    },
    "logger.file": {
      name: "logger.file", title: "Using a newer combat logger file",
      run: async function (api) {
        needStopped(api);
        const file = await api.ask({ kind: "text", label: loggerFileQuestion, default: null });
        let installed = false;
        if (!file.trim()) {
          api.say("info", "The combat logger stays as it was.");
        } else {
          await api.sleep(700);
          installed = await fitsOrAsk(api, file);
          if (installed) world.logger = "on";
        }
        // The engine says it's on only when it is.
        if (world.logger === "on") api.say("success", "The combat logger is on.");
      },
    },
    "liveaudio.delete": {
      name: "liveaudio.delete", title: "Deleting the live audio copy",
      run: async function (api) {
        if (world.live === "none") {
          api.say("failure", "There's no live audio copy to delete.");
          throw REPORTED;
        }
        if (world.live === "on") {
          api.say("failure", "Live audio is on, so its copy is in use. Turn live audio off first.");
          throw REPORTED;
        }
        if (!(await api.ask({ kind: "yes_no", label: "Delete the live audio copy (14.2 GB)? Turning live audio on again copies it again.", default: false }))) return;
        await api.sleep(1200);
        world.live = "none";
        api.say("success", "The live audio copy is deleted.");
      },
    },
    "voices.import": {
      name: "voices.import", title: "Putting in the live game's voices",
      run: async function (api) {
        api.say("info", "Voices: Kaysanrooms downloads the game's voices (about 25 GB) at the login screen.");
        api.say("info", "The live game on this PC has 14.2 GB of them, which can be put in first so only the rest is downloaded.");
        if (!(await api.ask({ kind: "yes_no", label: "Put in the live game's voices first?", default: true }))) return;
        await api.sleep(1200);
        api.say("success", "Put in 2 voice files (14.2 GB) from the live game. The game downloads the rest at the login screen.");
      },
    },
    "voices.delete": {
      name: "voices.delete", title: "Deleting the held voices",
      run: async function (api) {
        if (!world.held) {
          api.say("failure", "There are no held voices to delete.");
          throw REPORTED;
        }
        if (!(await api.ask({ kind: "yes_no", label: "Delete Kaysanrooms' held voices (" + world.held + ")? The game downloads them again when you go back to Kaysanrooms.", default: false }))) return;
        await api.sleep(1200);
        world.held = null;
        api.say("success", "Kaysanrooms' held voices are deleted.");
      },
    },
  };

  // Setup's words, as the engine's rows give them (src/gui/commands.zig).
  const setupEnds = {
    headings: { done: "Setup complete", failed: "Setup stopped with an error", stopped: "Setup stopped", cancelled: "Setup cancelled" },
    unchanged: "What was installed before is still installed, and the game folder hasn't been changed.",
    carryOn: "Starting setup again carries on from here.",
    back: "Done", stopQuestion: "Stop setup?",
  };
  const verifyEnds = {
    headings: { done: "Verify finished", failed: "Verify found a problem", stopped: "Verify stopped" },
    again: "Verify again", back: "Done", stopQuestion: "Stop verifying?", stopNote: "Nothing in the game folder is changed.",
  };
  const cleanEnds = {
    headings: { done: "Clean finished", failed: "Clean stopped with an error", stopped: "Clean stopped", cancelled: "Nothing was deleted" },
    back: "Done", stopQuestion: "Stop cleaning?", stopNote: "Files already deleted stay deleted.",
  };
  // The first launch's setup: the same task, in the first launch's words.
  const firstEnds = {
    headings: { done: "You're all set", failed: "Setup stopped with an error", stopped: "Setup stopped", cancelled: "Setup cancelled" },
    unchanged: "Nothing was installed.", carryOn: "Starting setup again carries on from here.",
    back: "Back to the start", again: "Try again", stopButton: "Cancel", stopQuestion: "Cancel setup?", stopConfirm: "Cancel setup",
    stopNote: "A download or build already under way finishes first, so stopping can take a little while.",
  };

  // ---- Setup's questions and steps (src/setup.zig, in the window's words) ----

  const gameFolder = "D:\\Games\\ZZZ Beta";
  const liveFolder = "D:\\Games\\ZZZ Live";
  const buildLog = "D:\\ZZZPSTools\\logs\\server-build.log";

  // What goes in the window when ZZZPSTools sits in a folder it can't work from.
  const rootProblem = {
    heading: "ZZZPSTools can't work from here",
    text: "ZZZPSTools can't work from inside Program Files, because writing there needs administrator rights.",
    note: "Move the ZZZPSTools folder somewhere shorter that you own, for example C:\\ZZZPSTools, then open it again.",
  };

  // words.zig's text for a blocked download site. Thrown, the task ends with it as its reason.
  const siteBlocked = {
    name: "SiteBlocked",
    words: "Something on this PC or network blocks a download site. Antivirus web protection, such as Malwarebytes, or a router filter usually does this.",
  };

  // setup.serverNotes: what the offered servers do, then one note for each choice.
  const serverNotes = {
    question: offeredServers.length === 2
      ? "Both run the game, and both let you change characters, gear and Shiyu Defense / Deadly Assault while you play. You can switch later in Setup."
      : "Each runs the game and lets you change characters, gear and Shiyu Defense / Deadly Assault while you play. You can switch later in Setup.",
    choices: offeredServers.map(function (id) { return serverInfo[id].notes + " " + serverInfo[id].versions; }),
  };

  const liveLabel = "Live (prod): emulates the currently available live version of ZZZ";

  // A question for a file or folder, answered with typed (or browsed) text.
  async function askPath(api, label, hint, types, note) {
    const q = { kind: "text", label: label, default: null, path: hint };
    if (types) q.types = types;
    if (note) q.note = note;
    const typed = await api.ask(q);
    return typed.trim().replace(/^"|"$/g, "");
  }

  // unpackFreeing: the archive is used up while the game comes out.
  async function unpackFreeing(api, archive) {
    const carrying = world.unpacking;
    world.unpacking = true;
    if (!carrying) {
      await api.work("Checking the archive", 78300000000, "bytes", 2500, { files: 12133, speed: 900000000 });
    }
    await api.work("Unpacking", carrying ? 45000000000 : 78300000000, "bytes", 3500, { files: carrying ? 7013 : 12133, speed: 420000000 });
    if (/full/i.test(archive) && !carrying) {
      api.say("warning", "Unpacking stopped: 5120 of 12133 files are out. Part of the archive is used up, so don't delete either. Set up again to carry on.");
      throw REPORTED;
    }
    world.unpacking = false;
    api.say("success", "The archive is deleted.");
    return "D:\\Games\\ZZZ Unpacked";
  }

  // pickGame: one that was being unpacked, the current folder, another one, or a full client unpacked now.
  async function pickGame(api, hasCurrent, version) {
    api.step("game");
    for (;;) {
      const choices = [];
      const means = [];
      if (world.unpacking) { choices.push("Carry on unpacking CNBetaWin3.5.3.zip into D:\\Games\\ZZZ Unpacked"); means.push("carry_on"); }
      if (hasCurrent) { choices.push("Keep the current game folder (" + gameFolder + ")"); means.push("keep"); }
      choices.push("A game folder I already have", "A full-client archive (.zip or .tar.zst) to unpack");
      means.push("have", "unpack");
      const picked = means[await api.ask({ kind: "choose", label: "Game", choices: choices, default: 0 })];
      let folder;
      if (picked === "carry_on") {
        folder = await unpackFreeing(api, "CNBetaWin3.5.3.zip");
      } else if (picked === "keep") {
        folder = gameFolder;
      } else if (picked === "have") {
        folder = await askPath(api, "Game folder (type it, or drag it here)", "folder");
      } else {
        const archive = await askPath(api, "Full-client archive (type it, or drag it here)", "file", [".zip", ".tar.zst"]);
        folder = await askPath(api, "Empty or new folder to unpack it into", "folder");
        const zip = !/\.tar\.zst$/i.test(archive);
        if (zip) api.say("info", "The archive's space can be freed while the game comes out. That needs about 3.1 GB free instead of 78.3 GB; D: has 85.0 GB. The archive is used up on the way and can't be brought back.");
        const remove = await api.ask({ kind: "yes_no", label: zip ? "Delete the archive while unpacking?" : "Delete the archive once the game is unpacked?", default: false });
        if (zip && remove) {
          folder = await unpackFreeing(api, archive);
        } else {
          api.say("info", "Unpacking " + archive + "...");
          await api.work("Unpacking", 17400000000, "bytes", 3000, { files: 14200, speed: 240000000 });
          if (remove && !/wrong/i.test(folder)) api.say("success", "The archive is deleted.");
        }
      }
      if (!/wrong/i.test(folder)) {
        if (picked === "carry_on" || picked === "unpack") api.say("info", "The game is unpacked in " + folder + ". If Setup stops before it's done, pick that folder next time, with \"A game folder I already have\".");
        return folder;
      }
      api.say("failure", folder + " isn't a Zenless Zone Zero game folder: it has no ZenlessZoneZeroBeta.exe or ZenlessZoneZero.exe.");
      if ((await api.ask({ kind: "choose", label: "What now?", choices: ["Pick another game folder", "Cancel setup"], default: 0 })) !== 0) throw ABORTED;
    }
  }

  // A game older than the version: the update files are asked for.
  async function askUpdate(api, from, to) {
    api.say("info", "The game is " + from + ", so it needs updating to " + to + " first.");
    if (!(await api.ask({ kind: "yes_no", label: "Do you have a .ziff update file for " + from + " to " + to + "?", default: false }))) {
      api.say("failure", "Without an update file the game can't be brought to " + to + ", so nothing was changed.");
      throw REPORTED;
    }
    const file = await askPath(api, "Update file (.ziff)", "file", [".ziff"]);
    api.say("info", "Checked " + file + ": it updates " + from + " to " + to + ".");
  }

  // The questions between the game and the install: the combat logger and live audio.
  async function askExtras(api, battlestats) {
    api.step("extras");
    const extras = { logger: false, live: false };
    api.say("info", "Live audio: the beta can play with the voices and sound effects of the live game installed on this PC. Its audio (about 14 GB) is copied once into the game folder. The newest agents of the beta's own version stay silent with it.");
    if (await api.ask({ kind: "yes_no", label: "Use the live game's voices and sounds?", default: world.live === "on" })) {
      let chosen = null;
      if (await api.ask({ kind: "yes_no", label: "Use the live game in " + liveFolder + "?", default: true })) chosen = liveFolder;
      while (chosen === null) {
        const typed = await askPath(api, "Live game folder (the one with ZenlessZoneZero.exe)", "folder");
        if (typed === "") {
          api.say("info", "Live audio stays off. Turn it on later on Play.");
          break;
        }
        chosen = typed;
      }
      if (chosen !== null) {
        api.say("info", "The live game's audio is 14.2 GB; the game's drive has 212.4 GB free.");
        extras.live = true;
      }
    } else {
      api.say("info", "Live audio stays off. Turn it on later on Play.");
    }
    if (battlestats && (await api.ask({ kind: "yes_no", label: "Do you have a combat logger (a custom thaumiel.dll)?", default: false }))) {
      const file = await askPath(api, "The combat logger file (its thaumiel.dll)", "file", [".dll"]);
      extras.logger = file !== "";
    }
    return extras;
  }

  // The names line that follows the patch in Setup and Update, before any new-characters question. The
  // rotations and pictures come in the background after the task (`picturesInBackground`).
  function namesLine(api) {
    api.say("info", "Names and game details updated from zzz.nanoka.cc.");
  }

  // Setup.run, as the window plays it: the same task for the first launch and for Change setup.
  async function runSetup(api) {
    if (world.folder === "program_files") {
      api.say("failure", rootProblem.text);
      api.say("info", rootProblem.note);
      throw REPORTED;
    }
    needStopped(api);
    api.say("info", "Checking which versions are available...");
    await api.sleep(800);

    api.step("server");
    let server = offeredServers[0];
    if (offeredServers.length > 1) {
      const source = await api.ask({
        kind: "choose", label: "Server", choices: offeredServers.map(function (id) { return serverInfo[id].title; }),
        default: Math.max(0, offeredServers.indexOf(world.installed)),
        note: serverNotes.question, choice_notes: serverNotes.choices,
      });
      server = offeredServers[source];
    } else api.say("info", "Upstream remielle is unavailable for now, so Battle-stats is used.");
    // Only Battle-stats asks about a combat logger: the Kaysanrooms entries bring their own.
    const battlestats = server === "battlestats";

    api.step("version");
    const versions = [named + " - CN Beta"];
    if (server === "upstream") versions.push("OSPRODWin3.2.0 - " + liveLabel);
    versions.push("An older commit...");
    const version = await api.ask({ kind: "choose", label: "Version", choices: versions, default: 0 });
    if (version === versions.length - 1) api.say("info", "Older commits can't be picked in the preview; the newest version is used.");
    const picked = version >= versions.length - 1 ? named : versions[version].split(" - ")[0];

    const folder = await pickGame(api, world.installed !== "none", picked);
    if (/old/i.test(folder)) await askUpdate(api, "CNBetaWin3.3.4", picked);
    const extras = await askExtras(api, battlestats);

    api.step("install");
    api.say("info", "Setting up " + picked + ".");
    api.say("info", "Downloading the server's source...");
    if (world.site === "blocked") {
      await api.sleep(900);
      throw siteBlocked;
    }
    await api.work("Downloading the server's source", 48200000, "bytes", 2200, { speed: true });
    api.say("info", "Downloading Zig 0.14.0...");
    await api.work("Downloading Zig", 85400000, "bytes", 2200, { speed: true });
    api.say("info", "Building the server...");
    await api.quiet(4200);
    if (world.build === "fails") {
      api.offer("Open build log");
      api.say("failure", "The server didn't build, so nothing was changed: what was installed before is still installed.");
      api.say("info", "The end of the build log:\nsrc\\net\\listener.zig:212:25: error: expected type 'u16', found 'usize'\n        const port: u16 = count;\n                          ^~~~~\nreferenced by:\n    main: src\\main.zig:48:5\nerror: the following command exited with error code 1:");
      api.say("info", "Full build log: " + buildLog);
      throw REPORTED;
    }
    api.say("info", "Building the patch...");
    await api.quiet(2600);

    api.changing();
    api.say("info", "Installing the patch into the game folder...");
    await api.work("Installing the patch", 214, "items", 1500);
    if (extras.live) {
      api.say("info", "Copying the live game's audio into the game folder...");
      await api.work("Copying the live audio", 14200000000, "bytes", 3000, { files: 5254, speed: 190000000 });
      world.live = "on";
    }
    world.installed = server;
    if (!battlestats) world.logger = "none";
    else if (extras.logger) world.logger = "on";
    else if (world.logger === "none") world.logger = "unasked";
    namesLine(api);
    api.say("success", "Setup complete.");
  }

  // Made-up Setup, Verify and Clean: they show on the Setup screen.
  const setupTasks = {
    "setup": { name: "setup", label: "Setup", title: "Setting up", screen: "setup", ends: setupEnds, run: runSetup },
    "verify": {
      name: "verify", label: "Verify", title: "Verifying the game's files", screen: "setup", ends: verifyEnds,
      run: async function (api) {
        needStopped(api);
        api.say("info", "Checking every game file against the game's own file list (pkg_version). This reads the whole game folder, so it can take a while.");
        await api.work("Verifying", 9870000000, "bytes", 3500, { files: 14200, speed: 612000000 });
        if (world.verify === "problems") {
          const audio = "ZenlessZoneZeroBeta_Data\\StreamingAssets\\Audio\\Windows\\Full\\En\\";
          api.say("warning", "Verification: " + audio + "Voice_0042.pck is missing");
          api.say("warning", "Verification: " + audio + "Voice_0077.pck has the wrong MD5");
          api.say("warning", "Verification: ZenlessZoneZeroBeta_Data\\StreamingAssets\\Video\\Opening.usm has size 1048576, expected 2097152");
          api.say("warning", "Verify found 3 problems.");
          api.say("failure", "Some game files are missing or damaged (listed above). Restore them from your full-client archive or a backup of the game folder, then verify again.");
          throw REPORTED;
        }
        api.say("success", "Every game file is there and matches the game's file list.");
      },
    },
    "clean": {
      name: "clean", label: "Clean", title: "Cleaning leftover files", screen: "setup", ends: cleanEnds,
      run: async function (api) {
        needStopped(api);
        api.say("info", "Cleaning removes files in the game's StreamingAssets folder that the game's own file list (pkg_version) doesn't name, such as leftovers from older versions. Nothing outside that folder is touched, so the patch and saves are safe.");
        await api.work("Checking", 214, "items", 1200);
        api.say("info", "Files to remove: 3 (48 MB)");
        api.say("info", "    ZenlessZoneZeroBeta_Data\\StreamingAssets\\Audio\\Windows\\Full\\En\\Voice_0001_old.pck");
        api.say("info", "    ZenlessZoneZeroBeta_Data\\StreamingAssets\\Audio\\Windows\\Full\\En\\Voice_0002_old.pck");
        api.say("info", "    ZenlessZoneZeroBeta_Data\\StreamingAssets\\Video\\Opening_old.usm");
        // Zift's confirmation: a no is the player cancelling.
        if (!(await api.ask({ kind: "yes_no", label: "Continue?", default: false }))) throw ABORTED;
        api.changing();
        await api.work("Cleaning", 48000000, "bytes", 1600, { files: 3 });
        api.say("success", "Clean finished.");
      },
    },
  };
  Object.keys(setupTasks).forEach(function (name) { tasks[name] = setupTasks[name]; });

  tasks["setup.first"] = { name: "setup.first", label: "Setup", title: "Setting up ZZZPSTools", screen: "welcome", ends: firstEnds, run: runSetup };

  // Update and Roll back, as the window plays them (src/update.zig, src/older.zig, src/rollback.zig).
  const updateEnds = {
    headings: { done: "Update complete", failed: "Update stopped with an error", stopped: "Update stopped", cancelled: "Nothing was updated" },
    unchanged: "The previous build stays active, and the game folder hasn't been changed.",
    carryOn: "Starting the update again carries on from here.",
    back: "Done", stopQuestion: "Stop the update?",
  };
  const rollbackEnds = {
    headings: { done: "Switched back to the previous build", failed: "Roll back stopped with an error", stopped: "Roll back stopped", cancelled: "Nothing was changed" },
    unchanged: "The build that was active is still active.",
    back: "Done", stopQuestion: "Stop rolling back?", stopNote: "Nothing else is changed.",
  };
  // Update ZZZPSTools's words (src/gui/commands.zig).
  const toolEnds = {
    headings: { done: "ZZZPSTools updated", failed: "ZZZPSTools wasn't updated", stopped: "Update stopped", cancelled: "Nothing was changed" },
    unchanged: "The version you have was kept.",
    back: "Done", stopQuestion: "Stop updating ZZZPSTools?",
  };

  // Import a save's words (src/gui/commands.zig).
  const importEnds = {
    headings: { done: "Save imported", failed: "Import stopped with an error", stopped: "Import stopped", cancelled: "Nothing was imported" },
    unchanged: "No save was changed.",
    back: "Done", stopQuestion: "Stop importing?",
    stopNote: "If the save has been replaced already, it stays replaced, and the one before it is in the backups folder.",
  };
  // The Saves screen's facts, made up (src/gui/savesscreen.zig).
  // The made-up players: 667 has no save yet, 668 has no name. `line` is the import question's wording.
  const madePlayers = [
    { uid: 666, title: "UID 666 · tester", note: "Last saved 5 Nov, 00:26 · 66 KB", saved: true, line: "UID 666  tester  save 66 KB, 2026-11-05" },
    { uid: 667, title: "UID 667 · friend", note: "No save yet", saved: false, line: "UID 667  friend  no save yet" },
    { uid: 668, title: "UID 668 · (name unknown)", note: "Last saved 2 Nov, 18:40 · 41 KB", saved: true, line: "UID 668  (name unknown)  save 41 KB, 2026-11-02" },
  ];
  function nowPlayers() {
    if (world.installed === "none" || world.players === "nobody") return [];
    return world.players === "one" ? madePlayers.slice(0, 1) : madePlayers;
  }
  function savesFacts() {
    const setUp = world.installed !== "none";
    const players = nowPlayers();
    const busy = busyReason();
    let empty = null;
    if (!setUp) empty = "ZZZPSTools isn't set up yet.";
    else if (players.length === 0) empty = "Nobody has logged in to this server yet.";
    let note = null;
    if (setUp) {
      note = players.length === 0
        ? "There's no player to import it for yet. Log in once with the account you want it for, close the game, then import it."
        : "The save it replaces is kept in the backups folder first.";
    }
    return {
      set_up: setUp, servers: world.servers, busy: busy,
      players: players.map(function (p) { return { uid: p.uid, title: p.title, note: p.note, saved: p.saved }; }),
      empty: empty, problem: null,
      "import": { off: busy || empty, note: note },
    };
  }

  // ---- The Battles screen's battles, made up (src/gui/battlesscreen.zig and battlecard.zig's words) ----
  // The mock-up's made-up teams and numbers, over three dates and four sessions. There are no
  // pictures here, so every picture is a letter tile. The view is applied the simple way: the
  // engine's rules (battlelist.zig) are the real ones.

  const fakeSets = {
    rank: { name: "Rank Stele", bonus: "DEF +16%" },
    wood: { name: "Woodpecker Electro", bonus: "CRIT Rate +8%" },
    yunk: { name: "Yunkui Tales", bonus: "HP +10%" },
    wuth: { name: "Wuthering Salon", bonus: "Wind DMG +10%" },
    moon: { name: "Moonlight Lullaby", bonus: "Energy Regen +20%" },
    aria: { name: "Shining Aria", bonus: "Ether DMG +10%" },
  };
  // m: Mindscape; w and r: the W-Engine and its refine; sets: the 4-piece set first.
  const fakeAgents = {
    SBR: { name: "Sunbringer", m: 0, w: "Sunbringer's Exclusive W-Engine", r: 1, sets: ["rank", "wood"], mains: ["Crit Rate", "Fire DMG", "DEF%"], subs: [["Crit Rate", 12], ["DEF%", 12], ["Crit DMG", 10]] },
    NOR: { name: "Norma", m: 0, w: "Chief Sidekick", r: 1, sets: ["yunk", "wuth"], mains: ["Crit Rate", "PEN Ratio", "Impact%"], subs: [["Crit Rate", 10], ["Crit DMG", 8], ["ATK%", 6]] },
    ROB: { name: "Robin", m: 2, w: "Robin's Exclusive W-Engine", r: 1, sets: ["moon", "aria"], mains: ["HP%", "HP%", "Energy Regen%"], subs: [["HP%", 12], ["HP", 12], ["Crit Rate", 8]] },
    CLA: { name: "Claret", m: 0, w: "Crimson Thirst", r: 1, sets: ["wood", "aria"], mains: ["Crit Rate", "Electric DMG", "DEF%"], subs: [["Crit Rate", 12], ["DEF%", 12], ["Crit DMG", 10]] },
    KAF: { name: "Kafka", m: 1, w: "Chief Sidekick", r: 1, sets: ["wood", "yunk"], mains: ["Crit DMG", "Ether DMG", "ATK%"], subs: [["Crit DMG", 11], ["Crit Rate", 9], ["ATK%", 5]] },
  };
  // A Bangboo names.json lacks gets a plain name, as the engine words it.
  const fakeBoos = { jake: "Ultra Jake", peng: "Penguinboo", shar: "Sharkboo", unkn: "Bangboo 54024" };
  // ago: days before today; session: when its session started; at: when the battle started; time:
  // the results screen's seconds; clock: the logger's battle clock (with the logger only); team:
  // [agent, damage share, Daze share, anomaly share, damage with the logger]; boo: [Bangboo,
  // damage share, Daze share, anomaly share, damage with the logger]. Shares are percentages.
  const fakeBattles = [
    // With the logger, and a dummy run: 92.5M damage is far beyond what 2,151 allows.
    { ago: 0, session: "21-02-11", number: 3, at: "21:48", score: 2151, time: 183, clock: 185.4, boo: ["jake", 9, 3.5, 5.4, 8506400], team: [["SBR", 58, 21, 0, 53612004], ["NOR", 22, 62, 76, 20288517], ["ROB", 11, 13, 18, 10104310]] },
    // Without the logger.
    { ago: 0, session: "21-02-11", number: 2, at: "21:32", score: 1987, time: 191, boo: ["peng", 7.5, 4.1, 3.3], team: [["KAF", 54, 18, 40], ["NOR", 28, 62, 40], ["ROB", 10, 16, 16]] },
    // Unfinished: no score.
    { ago: 0, session: "21-02-11", number: 1, at: "21:12", unfinished: true, time: 48, boo: ["jake", 3, 1, 0], team: [["SBR", 70, 30, 0], ["NOR", 20, 55, 90], ["ROB", 7, 14, 10]] },
    // Not a completed run: under 160 s.
    { ago: 1, session: "19-02-37", number: 2, at: "19:40", score: 429, time: 112, boo: ["shar", 5, 2, 1], team: [["SBR", 61, 22, 0], ["NOR", 24, 60, 80], ["ROB", 10, 16, 19]] },
    { ago: 1, session: "19-02-37", number: 1, at: "19:18", score: 2175, time: 178, boo: ["unkn", 6.2, 2, 1.5], team: [["CLA", 40, 30, 20], ["NOR", 34, 50, 60], ["ROB", 20, 18, 19]] },
    { ago: 1, session: "14-45-03", number: 1, at: "15:02", score: 1204, time: 200, boo: ["peng", 4.8, 3, 2.2], team: [["CLA", 44, 28, 20], ["NOR", 31, 52, 60], ["ROB", 20, 17, 18]] },
    // Its combat log couldn't be read.
    { ago: 4, session: "21-30-52", number: 2, at: "22:06", score: 1912, time: 177, log: "unreadable", boo: ["jake", 2, 1, 1], team: [["CLA", 37, 30, 20], ["SBR", 60, 50, 60], ["ROB", 1, 19, 19]] },
    // With the logger, and not a dummy run.
    { ago: 4, session: "21-30-52", number: 1, at: "21:58", score: 1840, time: 176, clock: 176.2, boo: ["jake", 2, 1, 1, 803522], team: [["CLA", 35, 30, 20, 13502118], ["SBR", 62, 50, 60, 24311906], ["ROB", 1, 19, 19, 196240]] },
  ];

  const battleSorts = [
    { value: "recent", label: "Most recent first" },
    { value: "number", label: "Battle number" },
    { value: "score", label: "Score" },
    { value: "damage", label: "Total damage" },
  ];
  const battleOnly = [{ value: "dummy", label: "Dummy runs" }, { value: "completed", label: "Completed runs" }];
  const goneBattle = "That battle's folder isn't there any more.";

  function pad2(n) { return String(n).padStart(2, "0"); }

  function dayOf(ago) {
    const d = new Date();
    d.setDate(d.getDate() - ago);
    return d.getFullYear() + "-" + pad2(d.getMonth() + 1) + "-" + pad2(d.getDate());
  }

  // As the engine's dayLabel.
  function dayLabel(ago) {
    const d = new Date();
    d.setDate(d.getDate() - ago);
    const text = d.getDate() + " " + monthNames[d.getMonth()];
    if (ago === 0) return "Today, " + text;
    if (ago === 1) return "Yesterday, " + text;
    return d.getFullYear() === new Date().getFullYear() ? text : text + " " + d.getFullYear();
  }

  // "58%", "30.1%", "3.5%"; an anomaly share of 0 is "—".
  function shareText(n) { return String(Math.round(n * 10) / 10) + "%"; }
  function anomalyText(n) { return n ? shareText(n) : "—"; }
  function millions(n) { return (Math.round(n / 1e5) / 10).toFixed(1) + "M"; }
  function clockText(s) { return Math.floor(s / 60) + ":" + pad2(s % 60); }
  function letterPic(name) { return { name: name, picture: null, letter: name.charAt(0) }; }

  // A made-up battle as the engine would read it today: with "reports unreadable", the reports'
  // score, result, time, shares and Bangboo are gone (the team then comes from the loadout).
  function readBattle(b) {
    const reports = world.battles !== "unreadable";
    const logged = b.log !== "unreadable" && b.clock !== undefined;
    const team = b.team.map(function (t) {
      return { code: t[0], shares: reports ? { damage: t[1], daze: t[2], anomaly: t[3] } : null, damage: logged ? t[4] : null };
    });
    const boo = reports ? { key: b.boo[0], shares: { damage: b.boo[1], daze: b.boo[2], anomaly: b.boo[3] }, damage: logged ? (b.boo[4] || 0) : null } : null;
    let total = null;
    if (logged) {
      total = boo ? boo.damage : 0;
      team.forEach(function (t) { total += t.damage; });
    }
    const day = dayOf(b.ago);
    return {
      // fresh: it ended while the servers ran here (its turn, 1 for the first), so it's newer than
      // every made-up one; 0 for those.
      fresh: b.fresh || 0,
      day: day, session: day + "_" + b.session, sessionLabel: "Session from " + b.session.slice(0, 2) + ":" + b.session.slice(3, 5),
      folder: "B" + pad2(b.number) + " " + (b.score ? b.score : "----") + " " + b.team.map(function (t) { return t[0]; }).join("-"),
      number: b.number, at: b.at, start: day + " " + b.at, ago: b.ago,
      score: reports && !b.unfinished ? b.score : null, unfinished: reports && !!b.unfinished,
      seconds: reports ? b.time : (logged ? Math.floor(b.clock) : null), clock: logged ? b.clock : null,
      total: total, team: team, boo: boo, logUnreadable: b.log === "unreadable",
    };
  }

  // The viewer's rules, the simple way.
  function isDummy(b) { return !!(b.total && b.score && b.total * 90000 / b.score > 2e9); }
  function isCompleted(b) {
    if (b.clock !== null) return b.clock > 160;
    return !b.unfinished && b.seconds !== null && b.seconds > 160;
  }

  // Every word must match: B07 or 7 is a battle number, "battle" is skipped, any other word is
  // inside an agent's name.
  function searchMatches(b, words) {
    return words.every(function (word) {
      if (word.toLowerCase() === "battle") return true;
      if (/^[Bb]?\d+$/.test(word)) return parseInt(word.replace(/^[Bb]/, ""), 10) === b.number;
      return b.team.some(function (t) { return fakeAgents[t.code].name.toLowerCase().indexOf(word.toLowerCase()) >= 0; });
    });
  }

  function recentFirst(a, b) {
    // The servers' own battles are the newest, the last to end first, whatever time the made-up
    // ones say.
    if (a.fresh !== b.fresh) return b.fresh - a.fresh;
    if (a.start !== b.start) return a.start < b.start ? 1 : -1;
    return b.number - a.number;
  }

  // Every battle the engine would read now: the made-up ones (none with "none yet") and the ones
  // that ended while the servers ran here.
  function allBattles() {
    return (world.battles === "none" ? [] : fakeBattles).concat(freshBattles).map(readBattle);
  }

  function highestFirst(get) {
    return function (a, b) {
      const x = get(a);
      const y = get(b);
      if (x !== null && y !== null && x !== y) return y - x;
      if (x !== null && y === null) return -1;
      if (x === null && y !== null) return 1;
      return recentFirst(a, b);
    };
  }

  const battleOrders = {
    recent: recentFirst,
    number: function (a, b) { return a.number !== b.number ? a.number - b.number : recentFirst(b, a); },
    score: highestFirst(function (b) { return b.score; }),
    damage: highestFirst(function (b) { return b.total; }),
  };

  function fakeMember(t) {
    const a = fakeAgents[t.code];
    let line1 = "M" + a.m;
    let line2 = null;
    if (t.shares) {
      line1 += " · " + (t.damage !== null ? millions(t.damage) + " dmg (" + shareText(t.shares.damage) + ")" : shareText(t.shares.damage) + " dmg");
      line2 = "Daze " + shareText(t.shares.daze) + " · Anomaly " + anomalyText(t.shares.anomaly);
    } else if (t.damage !== null) {
      line1 += " · " + millions(t.damage) + " dmg";
    }
    return {
      pic: letterPic(a.name), invest: String(a.m) + String(a.r), line1: line1, line2: line2,
      gear: {
        weapon: { pic: letterPic(a.w), line: "R" + a.r + " · Lv60" },
        sets: a.sets.map(function (key, i) { return { pic: letterPic(fakeSets[key].name), pc: i === 0 ? "4pc" : "2pc", bonus: fakeSets[key].bonus }; }),
        mains: a.mains.map(function (stat, i) { return "[" + (i + 4) + "] " + stat; }),
        subs: a.subs.map(function (s) { return s[0] + " ×" + s[1]; }),
      },
    };
  }

  function fakeCard(b, best) {
    const members = b.team.map(fakeMember);
    const boo = b.boo;
    return {
      key: b.session + "/" + b.folder, session: b.session, folder: b.folder,
      title: "Battle " + b.number, at: b.at, best: best,
      score: b.score !== null ? grouped(b.score) : null, unfinished: b.unfinished,
      time: b.seconds !== null ? clockText(b.seconds) : null,
      damage: b.total !== null ? grouped(b.total) : null, damage_short: b.total !== null ? millions(b.total) : null,
      team_line: members.map(function (m) { return m.invest + " " + m.pic.name; }).join(", "),
      members: members,
      bangboo: boo ? {
        pic: letterPic(fakeBoos[boo.key]),
        line: "Damage " + shareText(boo.shares.damage) + " · Daze " + shareText(boo.shares.daze) + " · Anomaly " + anomalyText(boo.shares.anomaly),
      } : null,
      notes: b.logUnreadable ? ["This battle's combat log couldn't be read, so its damage isn't shown."] : [],
    };
  }

  function notUnderstood() { return refused("ZZZPSTools didn't understand that message."); }

  // battles.list: {day?, search?, sort?, dummy?, completed?}, as the engine takes them.
  function battlesList(args) {
    const a = args === null ? {} : args;
    if (!a || typeof a !== "object" || Array.isArray(a)) throw notUnderstood();
    Object.keys(a).forEach(function (key) {
      if (["day", "search", "sort", "dummy", "completed"].indexOf(key) < 0) throw notUnderstood();
    });
    if ("day" in a && a.day !== null && typeof a.day !== "string") throw notUnderstood();
    if ("search" in a && typeof a.search !== "string") throw notUnderstood();
    if ("sort" in a && !battleOrders[a.sort]) throw notUnderstood();
    if (("dummy" in a && typeof a.dummy !== "boolean") || ("completed" in a && typeof a.completed !== "boolean")) throw notUnderstood();
    const view = { day: null, search: a.search || "", sort: a.sort || "recent", dummy: a.dummy === true, completed: a.completed === true };
    const reply = { set_up: false, upstream: false, view: view, sorts: battleSorts, only: battleOnly, days: [], cards: [], summary: [], empty: null, note: null, problem: null };
    if (world.installed === "none") {
      reply.empty = "ZZZPSTools isn't set up yet.";
      return reply;
    }
    reply.set_up = true;
    if (world.installed === "upstream") {
      reply.upstream = true;
      reply.empty = "Upstream remielle doesn't save battles; Battle-stats does. You can switch servers in Setup.";
      return reply;
    }
    const all = allBattles();
    if (!all.length) {
      reply.empty = "No battles yet. They appear here when a battle ends while the servers run.";
      return reply;
    }
    if (world.battles === "unreadable") reply.note = "This build's battle reports can't be read, so scores and shares aren't shown.";
    // Whether the view's search and Show only would show a battle (whichever date is picked).
    const searchWords = view.search.split(/[\s,]+/).filter(Boolean);
    const wouldShow = function (b) {
      return (!searchWords.length || searchMatches(b, searchWords)) && (!view.dummy || isDummy(b)) && (!view.completed || isCompleted(b));
    };

    // Best: each date's highest score above 0.
    const top = {};
    all.forEach(function (b) { if (b.score) top[b.day] = Math.max(top[b.day] || 0, b.score); });
    const isBest = function (b) { return !!b.score && top[b.day] === b.score; };

    // The dates newest first, sessions newest first, battles highest number first.
    const tree = all.slice().sort(function (x, y) {
      if (x.fresh !== y.fresh) return y.fresh - x.fresh;
      if (x.session !== y.session) return x.session < y.session ? 1 : -1;
      return y.number - x.number;
    });
    tree.forEach(function (b) {
      let d = reply.days[reply.days.length - 1];
      if (!d || d.day !== b.day) {
        d = { day: b.day, label: dayLabel(b.ago), count: 0, sessions: [] };
        reply.days.push(d);
      }
      let s = d.sessions[d.sessions.length - 1];
      if (!s || s.name !== b.session) {
        s = { name: b.session, label: b.sessionLabel, battles: [] };
        d.sessions.push(s);
      }
      d.count += 1;
      s.battles.push({
        key: b.session + "/" + b.folder, number: "B" + pad2(b.number), best: isBest(b),
        score: b.score !== null ? grouped(b.score) : null, unfinished: b.unfinished, shown: wouldShow(b),
        line: [b.seconds !== null ? clockText(b.seconds) : null, b.team.map(function (t) { return t.code; }).join("-")].filter(Boolean).join(" · "),
      });
    });
    reply.days.forEach(function (d) { d.sessions.forEach(function (s) { delete s.name; }); });
    view.day = reply.days.some(function (d) { return d.day === a.day; }) ? a.day : reply.days[0].day;

    // The pool: every match while searching, else the picked date; then Show only.
    const words = view.search.split(/[\s,]+/).filter(Boolean);
    const pool = all.filter(function (b) { return words.length ? searchMatches(b, words) : b.day === view.day; });
    const shown = pool.filter(function (b) { return (!view.dummy || isDummy(b)) && (!view.completed || isCompleted(b)); });
    shown.sort(battleOrders[view.sort]);
    reply.cards = shown.map(function (b) { return fakeCard(b, isBest(b)); });

    let bestScore = null;
    let bestDamage = null;
    shown.forEach(function (b) {
      if (b.score !== null) bestScore = Math.max(bestScore || 0, b.score);
      if (b.total !== null) bestDamage = Math.max(bestDamage || 0, b.total);
    });
    reply.summary = [
      shown.length === pool.length ? shown.length + (shown.length === 1 ? " battle" : " battles") : shown.length + " of " + pool.length + " battles",
      "Best score: " + (bestScore !== null ? grouped(bestScore) : "—"),
      "Best damage: " + (bestDamage !== null ? grouped(bestDamage) : "—"),
    ];
    if (!reply.cards.length) reply.empty = "No battles match.";
    return reply;
  }

  // battle.open and battle.drag: {"session","folder"} of a battle that's there.
  function fakeFolder(args) {
    if (!args || typeof args !== "object" || Array.isArray(args) || Object.keys(args).length !== 2 ||
      typeof args.session !== "string" || typeof args.folder !== "string") throw notUnderstood();
    const there = world.installed === "battlestats" && allBattles().some(function (b) {
      return b.session === args.session && b.folder === args.folder;
    });
    if (!there) throw refused(goneBattle);
    return args.folder;
  }

  // Offline: the name of a download site can't be found.
  const siteOffline = { name: "SiteNameNotFound", words: "A download site's name can't be found. Check the internet connection." };

  // The sites are reached, or the task ends with the reason (words.zig's).
  async function needSites(api) {
    const trouble = siteTrouble();
    if (!trouble) return;
    await api.sleep(900);
    throw trouble;
  }

  // The game's .ziff files, one for each step: the question, the files, Back up / Verify / Force, then applying.
  async function gameUpdate(api, versions, finishing) {
    const from = versions[0];
    const to = versions[versions.length - 1];
    if (finishing) {
      api.say("info", finishNote());
    } else {
      api.say("info", "The game is " + from + ", so it needs updating to " + to + ".");
    }
    // The engine asks for the file straight away, with the likely-files line under the question.
    for (let i = 0; i + 1 < versions.length; i += 1) {
      const note = !finishing && i === 0 ? likelyNote(from, to, versions) : null;
      const file = await askPath(api, "Update file (.ziff)", "file", [".ziff"], note);
      if (!file) {
        api.say("failure", "Without an update file the game can't be brought to " + to + ", so nothing was changed.");
        throw REPORTED;
      }
      api.say("info", "Checked " + file + ": it updates " + versions[i] + " to " + versions[i + 1] + ".");
    }
    const options = await api.ask({
      kind: "toggles", title: "Options",
      items: [{ label: "Back up", checked: true }, { label: "Verify", checked: false }, { label: "Force", checked: false }],
    });
    if (options[2]) api.say("info", "Force is on, so every file is written again.");
    // Zift's confirmation: the window has Yes as the default.
    if (!(await api.ask({ kind: "yes_no", label: "Continue?", default: true }))) throw ABORTED;
    for (let i = 0; i + 1 < versions.length; i += 1) {
      api.say("info", "Updating the game from " + versions[i] + " to " + versions[i + 1] + "...");
      if (options[0]) {
        api.say("info", "Backing up the files this update changes...");
        await api.work("Backing up", 2400000000, "bytes", 1800, { files: 640, speed: true });
      }
      api.changing();
      await api.work("Applying the update", 6840000000, "bytes", 3200, { files: 2410, speed: true });
      if (options[1] && i + 2 === versions.length) {
        api.say("info", "Checking every game file against the game's own file list (pkg_version)...");
        await api.work("Verifying", 9870000000, "bytes", 2500, { files: 14200, speed: 612000000 });
      }
      api.say("info", "The game is now " + versions[i + 1] + ".");
    }
  }

  // The new server and patch: sources, two builds, the switch, the newest names, then the unlock question.
  async function serverStage(api, shortId) {
    api.say("info", "Downloading the server's source...");
    await needSites(api);
    await api.work("Downloading the server's source", 48200000, "bytes", 2200, { speed: true });
    api.say("info", "Downloading the patch's source...");
    await api.work("Downloading the patch's source", 21400000, "bytes", 1600, { speed: true });
    api.say("info", "Building the server...");
    await api.quiet(3200);
    if (world.build === "fails") {
      api.offer("Open build log");
      api.say("failure", "The server didn't build, so nothing was changed: what was installed before is still installed.");
      api.say("info", "The end of the build log:\nsrc\\net\\listener.zig:212:25: error: expected type 'u16', found 'usize'\n        const port: u16 = count;\n                          ^~~~~\nreferenced by:\n    main: src\\main.zig:48:5\nerror: the following command exited with error code 1:");
      api.say("info", "Full build log: " + buildLog);
      throw REPORTED;
    }
    api.say("info", "Building the patch...");
    await api.quiet(2400);
    api.changing();
    api.say("info", "Making the new build active...");
    await api.work("Installing the build", 214, "items", 1200);
    namesLine(api);
    previousBuild = builtNow;
    builtNow = { server: shortId, patch: "c4d5e6f70819" };
    world.back = "can";
    if (await api.ask({ kind: "yes_no", label: "Add the 2 new characters to UID 666's save? (Ben and Seth)", default: true })) {
      api.say("info", "The save before this is in backups\\USD_666-2026-11-14_09-30-12.bin.");
    }
  }

  // A commit made for another game version: What now? (setup.olderGame, without the game folder choice).
  async function otherVersionAsk(api, version) {
    api.say("warning", "That commit is for " + version + ", but the game in " + gameFolder + " is " + named + ".");
    api.say("info", "A game can't be taken back to an older version, and a " + numberPart(named) + " game can't connect to a server made for " + numberPart(version) + ".");
    const picked = await api.ask({
      kind: "choose", label: "What now?", default: 0,
      choices: ["Pick another commit", "Install it anyway (the game most likely won't connect)", "Cancel"],
    });
    if (picked === 0) {
      api.say("info", "Nothing was changed. Pick another commit from the list.");
      throw ABORTED;
    }
    if (picked !== 1) throw ABORTED;
    api.say("warning", "Installing it anyway. The game most likely won't connect until the game and the server are the same version.");
  }

  async function runUpdate(api) {
    needStopped(api);
    const args = updateArgs || {};
    if (args.commit) {
      const typed = String(args.commit).toLowerCase();
      // The commit installed now: nothing changes, and the window ends it as nothing updated.
      if (builtNow.server.indexOf(typed) === 0 || typed.indexOf(builtNow.server) === 0) {
        api.say("info", "That's the commit installed now, so nothing changes.");
        if (!pickedCommit && builtNow.server !== commitList[0].short) {
          pickedCommit = builtNow.server;
          api.say("info", "It's now marked as picked on purpose: the Update screen still offers the newest, but doesn't remind you of it.");
        }
        throw ABORTED;
      }
      const found = commitList.find(function (c) { return c.id.indexOf(typed) === 0; }) || null;
      if (!found) {
        api.say("failure", "No commit " + typed + " in " + (serverInfo[world.installed] || serverInfo.battlestats).title + ".");
        throw REPORTED;
      }
      const version = found.version;
      const id = found.id;
      if (version !== named && version !== "version unknown") await otherVersionAsk(api, version);
      await serverStage(api, id.slice(0, 12));
      pickedCommit = id === commitList[0].id ? null : id.slice(0, 12);
      world.avail = pickedCommit ? "build" : "none";
    } else if (args.pick === "newest_game") {
      await gameUpdate(api, [named, midGame, newestGame], false);
      await serverStage(api, commitList[0].short);
      pickedCommit = null;
      world.avail = "none";
    } else if (args.pick === "newest_build") {
      await serverStage(api, commitList[0].short);
      pickedCommit = null;
      world.avail = "none";
    } else if (world.avail === "partway") {
      await gameUpdate(api, [named, midGame], true);
      namesLine(api);
      world.avail = "none";
    } else if (world.avail === "stepped") {
      await gameUpdate(api, [midGame, newestGame], true);
      await serverStage(api, commitList[0].short);
      world.avail = "none";
    } else {
      // Finish it, with the update finished elsewhere since the screen showed it.
      api.say("info", "There's no stopped update to finish now, so nothing was changed.");
      throw ABORTED;
    }
    api.say("success", "Update complete. Start the game from Play.");
  }

  tasks["update"] = { name: "update", label: "Update", title: "Updating", screen: "update", ends: updateEnds, run: runUpdate };
  tasks["import-save"] = {
    name: "import-save", label: "Import", title: "Importing a save", screen: "saves", ends: importEnds,
    run: async function (api) {
      const file = await askPath(api, "Save file (USD_<number>.bin)", "file", [".bin"]);
      const name = file.split(/[\\/]/).pop();
      if (!/^USD_\d+(-\d{4}-\d\d-\d\d_\d\d-\d\d-\d\d(-\d+)?)?\.bin$/i.test(name)) {
        api.say("warning", name + " isn't named like a save (USD_<number>.bin). Check it's the file you meant.");
      }
      const players = nowPlayers();
      let who;
      if (players.length === 1) {
        who = players[0];
        api.say("info", "This server's only player: " + who.line);
        if (!(await api.ask({ kind: "yes_no", label: "Replace that player's save with it?", default: true }))) throw ABORTED;
      } else {
        const choices = players.map(function (p) { return p.line; });
        choices.push("Cancel");
        const picked = await api.ask({ kind: "choose", label: "Whose save should it replace?", choices: choices, default: 0 });
        if (picked >= players.length) throw ABORTED;
        who = players[picked];
      }
      if (!who.saved) {
        api.say("failure", "UID " + who.uid + " has no save yet: that account hasn't been saved on this server.");
        api.say("info", "Log in once with it, close the game, then try again. Otherwise its first login would overwrite the imported save.");
        throw REPORTED;
      }
      await api.sleep(500);
      api.changing();
      api.say("success", "Imported " + name + " as UID " + who.uid + "'s save. The save it replaced is in backups\\USD_" + who.uid + "-2026-11-14_21-14-03.bin.");
      // The made-up save lacks two characters, for UID 666 only. A Cancel here counts as No (as the engine does), a Stop does not.
      if (who.uid === 666) {
        let add = false;
        try {
          add = await api.ask({ kind: "yes_no", label: "Add the 2 new characters to UID 666's save? (Ben and Seth)", default: true });
        } catch (err) {
          if (err !== ABORTED || api.stopAsked()) throw err;
        }
        if (add) {
          api.say("success", "Added Ben and Seth to UID 666's save. They'll show the next time UID 666 logs in. The save before this is in backups\\USD_666-2026-11-14_21-14-03-2.bin.");
        }
      }
    },
  };
  tasks["rollback"] = {
    name: "rollback", label: "Roll back", title: "Rolling back", screen: "update", ends: rollbackEnds,
    run: async function (api) {
      needStopped(api);
      if (partway() || world.back !== "can") {
        api.say("failure", partway() ? finishFirst : backReason());
        throw REPORTED;
      }
      await api.sleep(800);
      api.changing();
      const now = builtNow;
      builtNow = previousBuild;
      previousBuild = now;
      if (world.avail === "none") world.avail = "build";
      pickedCommit = null;
      api.say("success", "Switched back to the previous build: " + (serverInfo[world.installed] || serverInfo.battlestats).title +
        " for " + named + " (server commit " + builtNow.server + ", patch commit " + builtNow.patch + ").");
      api.say("info", "Roll back again to switch to the other build.");
    },
  };

  // Update ZZZPSTools (src/selfupdate.zig), made up: the preview's page isn't reopened.
  tasks["update.tool"] = {
    name: "update.tool", label: "Update ZZZPSTools", title: "Updating ZZZPSTools", screen: "update", ends: toolEnds,
    run: async function (api) {
      needStopped(api);
      const next = world.newer;
      if (!next) {
        api.say("info", "ZZZPSTools " + version + " is the newest release.");
        return;
      }
      await api.work("ZZZPSTools " + next, 2956761, "bytes", 2000, { speed: true });
      api.say("success", "ZZZPSTools was updated to " + next + ".");
      api.say("info", "The window is reopening on the new version.");
    },
  };

  // Tasks for looking at the page: they show on the Settings screen.
  const demos = {
    progress: {
      name: "preview.progress", title: "Downloading a made-up update",
      run: async function (api) {
        api.say("info", "Looking for what to download.");
        await api.wait("Checking the game folder", 1400);
        api.say("info", "Found 3 files, 1.56 GB in all.");
        await api.work("Downloading", 1560000000, "bytes", 12000);
        api.say("success", "Downloaded.");
        await api.work("Unpacking", 214, "items", 4000);
      },
    },
    yes_no: {
      name: "preview.yes_no", title: "Putting a made-up logger in",
      run: async function (api) {
        api.say("info", "Found a different combat logger in the game folder.");
        const keep = await api.ask({ kind: "yes_no", label: "Keep the combat logger?", default: false });
        api.say("info", keep ? "Kept it." : "Put the normal file back.");
        await api.sleep(500);
      },
    },
    choose: {
      name: "preview.choose", title: "Finding a made-up live game",
      run: async function (api) {
        const choices = ["D:\\Games\\ZZZ Live", "D:\\Games\\ZZZ Live (older copy)", "Another folder\u2026"];
        api.say("info", "Found two live games.");
        const index = await api.ask({ kind: "choose", label: "Which live game should its audio come from?", choices: choices, default: 0 });
        api.say("info", "Using " + choices[index] + ".");
        await api.sleep(500);
      },
    },
    text: {
      name: "preview.text", title: "Asking for a made-up file",
      run: async function (api) {
        const typed = await api.ask({ kind: "text", label: "The made-up file's path", default: null });
        api.say("info", typed.trim() ? "Got " + typed.trim() + "." : "Nothing was typed.");
        await api.sleep(500);
      },
    },
    toggles: {
      name: "preview.toggles", title: "Updating a made-up server",
      run: async function (api) {
        const picked = await api.ask({
          kind: "toggles", title: "Update options",
          items: [
            { label: "Back up my saves first", checked: true },
            { label: "Check the files afterwards", checked: false },
            { label: "Download everything again", checked: false },
          ],
        });
        api.say("info", picked.filter(Boolean).length + " of 3 options picked.");
        await api.sleep(500);
      },
    },
    fails: {
      name: "preview.fails", title: "Opening a made-up folder",
      run: async function (api) {
        api.say("info", "Opening the game folder.");
        await api.sleep(900);
        api.say("failure", "The game folder couldn't be read. Check that it still exists.");
        throw REPORTED;
      },
    },
  };

  // ---- Play's run, made up (src/run.zig as the window runs it) ----
  // Start servers and game: the four steps over about 5 s with `run`'s state in the task's
  // snapshots, then the game running. The page's keys (a, v, q) and the UID box's kick reach the
  // play loop; q with the game open asks the stop question; a window Stop asks nothing; live audio
  // goes in about 9 s after the game starts (or with Put it in now), and comes out and goes in again
  // after a kick; a made-up battle ends every 25 s or so. The words are the engine's, in the window's
  // wording.

  const stopQuestionWords = "The game is still running. Stop the servers anyway? Changes are saved first.";
  const liveStaysIn = "Live audio stays in the game until it closes; the next ZZZPSTools command puts the beta's audio back.";
  // The session the servers named last (state.zon's battle_session, "HH-MM-SS"), the last UID
  // kicked (its last_uid), and the UID the Kick task kicks.
  let playSession = null;
  let playUid = "666";
  let kickWanted = "";
  // The voice language the Preview control added in the game, until the run takes it; and the ones
  // it adds, in turn. The same for the one it switched to in the game, whose own voices the game
  // put over live's.
  let languageAdded = null;
  const languages = ["English", "Japanese", "Korean"];
  let voicesSwitched = null;
  const switchedTo = ["Japanese", "English", "Chinese", "Korean"];
  // The battles that ended while the servers ran, oldest first (fakeBattles' shape).
  const freshBattles = [];
  // What the next ones look like, in turn.
  const freshShapes = [
    { score: 2034, time: 179, clock: 180.2, boo: ["jake", 8, 3, 4.1, 7100250], team: [["SBR", 57, 20, 0, 50210333], ["NOR", 23, 63, 77, 19840115], ["ROB", 12, 14, 19, 9877120]] },
    { score: 1876, time: 188, clock: 188.6, boo: ["peng", 6.5, 4, 3, 5302114], team: [["KAF", 52, 19, 41, 41022560], ["NOR", 29, 61, 42, 22870391], ["ROB", 12, 16, 15, 9450012]] },
    { unfinished: true, time: 64, clock: 64.3, boo: ["jake", 2, 1, 0, 610004], team: [["CLA", 66, 31, 20, 18304412], ["NOR", 22, 52, 61, 6110290], ["ROB", 8, 15, 12, 2210004]] },
  ];

  // A wait that a Stop doesn't cut short (api.sleep does).
  function wait(ms) {
    return new Promise(function (resolve) { setTimeout(resolve, ms); });
  }

  function clockNow() {
    const d = new Date();
    return pad2(d.getHours()) + ":" + pad2(d.getMinutes());
  }

  function sessionNow() {
    const d = new Date();
    return pad2(d.getHours()) + "-" + pad2(d.getMinutes()) + "-" + pad2(d.getSeconds());
  }

  // A battle ends while the servers run: the newest, in the servers' session, read with the
  // logger's numbers only when the logger is on. `say` says so.
  function battleEnds(say) {
    if (playSession === null) playSession = sessionNow();
    const shape = freshShapes[freshBattles.length % freshShapes.length];
    const number = freshBattles.filter(function (b) { return b.session === playSession; }).length + 1;
    const b = Object.assign({}, shape, { ago: 0, session: playSession, number: number, at: clockNow(), fresh: freshBattles.length + 1 });
    if (world.logger !== "on") delete b.clock;
    freshBattles.push(b);
    say("info", "Battle " + number + " finished" + (b.unfinished ? ", unfinished," : " with a score of " + grouped(b.score) + ",") + " in " + clockText(b.time) + ".");
  }

  // The UID box's kick, as run's kick says it; a UID is remembered for the box. Whether it kicked.
  function kickSay(api, text) {
    const uid = text.trim();
    if (!/^\d+$/.test(uid)) {
      api.say("warning", text + " isn't a UID, so nobody was kicked.");
      return false;
    }
    playUid = String(Number(uid));
    api.say("info", "Kicking UID " + playUid + "...");
    api.say("success", "Kicked UID " + playUid + ". Changes are saved; log in again to keep playing.");
    charKicked(Number(playUid));
    return true;
  }

  // `jump`: straight to the game running (the Preview control's "Started in the window").
  async function runPlay(api, jump) {
    if (world.installed === "none") {
      api.say("failure", "ZZZPSTools isn't set up yet.");
      throw REPORTED;
    }
    if (world.servers !== "stopped") {
      api.say("failure", "The servers are running. Stop them first, in the command-line window they were started from.");
      throw REPORTED;
    }
    const battlestats = world.installed === "battlestats";
    // puttingBack: after the stop, waiting for the game to close to put the beta's audio back.
    const live = { setUp: world.live !== "none", on: world.live === "on", planned: world.live === "on", swapped: false, wasIn: false, puttingBack: false };
    const r = { phase: "starting", step: "checking", game: false, logger: false, live_on: null, live: "no", since: null, saved: null, language: null, replaced: null };
    // run.zig's liveStage.
    function stage() {
      if (live.puttingBack) return "coming_out";
      if (live.swapped) return "in";
      if (!live.planned) return "no";
      if (r.phase === "running") return r.game ? "waiting" : "planned";
      return r.phase === "starting" || r.phase === "confirm_stop" ? "planned" : "no";
    }
    function report() {
      // As run.zig's Shown.send: only while it runs, and live audio still goes in.
      if (!live.planned || (r.phase !== "running" && r.phase !== "confirm_stop")) {
        r.language = null;
        r.replaced = null;
      }
      r.live_on = live.setUp ? live.on : null;
      r.live = stage();
      api.runState(r);
    }
    function swapIn() {
      live.swapped = true;
      r.language = null;
      r.replaced = null;
      api.say("success", live.wasIn ? "Live audio is back in. Log in to keep playing." : "Live audio is in. Enter the game.");
      live.wasIn = true;
      report();
    }

    // run.lock: from here the servers are this window's.
    world.servers = "here";
    r.logger = battlestats && world.logger === "on";
    report();
    let started = false;
    try {
      if (!jump) await api.sleep(1300);
      // The Preview control's "Play: the start fails": a port the servers need is in use, as
      // servers.checkPorts says it (in the window's words).
      if (world.playFails) {
        api.say("failure", "Port 20501, needed by the game server, is already in use by madeup-server.exe (process 4242).");
        api.say("info", "Close that program, then use Start servers and game again. If it's " + (isKaysan() ? "remielle-dpsv.exe, remielle-sdksv.exe, remielle-gamesv.exe or python.exe" : "remielle-dpsv.exe, remielle-sdksv.exe or remielle-gamesv.exe") + ", servers started some other way are still running.");
        throw REPORTED;
      }
      if (!jump) {
        if (battlestats) {
          r.step = "filing";
          report();
          await api.sleep(1200);
        }
      }
      r.step = "servers";
      report();
      started = true;
      if (battlestats) playSession = sessionNow();
      if (!jump) await api.sleep(1300);
      api.say("success", "The servers are ready.");
      r.since = Math.floor(Date.now() / 1000);
      r.step = "game";
      report();
      api.say("info", "Starting the game. Windows asks for permission first, because " + (isKaysan() ? "kaysan.exe" : "remielle.exe") + " needs administrator rights.");
      if (!jump) await api.sleep(1400);
    } catch (err) {
      // A Stop while starting asks nothing: nobody could have played, so nothing is saved.
      if (started) {
        r.phase = "stopping";
        report();
        api.say("info", "Stopping the servers...");
        await wait(700);
        api.say("success", "The servers have stopped.");
      }
      r.phase = "stopped";
      report();
      world.servers = "stopped";
      throw err;
    }

    world.game = true;
    r.game = true;
    r.phase = "running";
    api.say("success", "The game is running.");
    api.say("info", "The servers also stop by themselves when the game closes.");
    report();
    const gameAt = Date.now();
    let nextBattle = gameAt + 15000;
    let liveAt = gameAt + 9000;
    languageAdded = null;
    voicesSwitched = null;
    let ending = null;
    try {
      for (;;) {
        await wait(250);
        // A window Stop (Stop and close, or the Preview control) asks nothing.
        if (api.stopAsked()) break;
        if (!world.game) {
          r.game = false;
          report();
          api.say("info", "The game has closed.");
          break;
        }
        const key = api.nextKey();
        if (key === "a" && live.setUp) {
          // Remembered at once, for the next start too.
          live.on = !live.on;
          world.live = live.on ? "on" : "off";
          if (live.on) api.say("info", "Live audio is on from the next start.");
          else if (live.planned && !live.swapped) {
            live.planned = false;
            api.say("info", "Live audio is off; it won't go in this time.");
          } else api.say("info", "Live audio is off from the next start.");
          report();
        } else if (key === "v" && live.planned && !live.swapped) {
          swapIn();
        } else if (key === "q") {
          // Asked only while the game runs, which it does here.
          r.phase = "confirm_stop";
          report();
          let stop = true;
          try {
            stop = await api.ask({ kind: "yes_no", label: stopQuestionWords, default: false });
          } catch (err) {
            // A window Stop cancels the question, and the servers stop.
            if (!api.stopAsked()) throw err;
          }
          if (stop) break;
          r.phase = "running";
          report();
        }
        const kick = api.kickAsked();
        if (kick !== null && kickSay(api, kick) && live.swapped) {
          live.swapped = false;
          liveAt = Date.now() + 9000;
          report();
        }
        // One notice at a time on the banner: the later one replaces the earlier.
        if (languageAdded !== null) {
          if (live.swapped) {
            r.language = languageAdded;
            r.replaced = null;
            api.say("info", "You added " + languageAdded + " voices. They're silent until the game has the rest of them: kick yourself, let the game download the rest on the title screen (once, 1 to 2 GB), and log in when live audio is back in.");
            report();
          } else note("Only with live audio in: turn Live audio on, start the servers in the window, and wait 9 s.");
          languageAdded = null;
        }
        if (voicesSwitched !== null) {
          if (live.swapped) {
            r.replaced = voicesSwitched;
            r.language = null;
            api.say("info", "The game put its own " + voicesSwitched + " voices over live audio's, because the voice language was switched in the game, so they're silent until a kick: kick yourself, and log in when live audio is back in. Switching on the title screen needs no kick.");
            report();
          } else note("Only with live audio in: turn Live audio on, start the servers in the window, and wait 9 s.");
          voicesSwitched = null;
        }
        if (live.planned && !live.swapped && Date.now() >= liveAt) swapIn();
        if (battlestats && Date.now() >= nextBattle) {
          battleEnds(api.say);
          nextBattle = Date.now() + 25000;
        }
      }
    } catch (err) {
      // The question cancelled from another screen's box: the servers still stop, saving first.
      ending = err;
    }
    r.phase = "stopping";
    report();
    api.say("info", "Stopping the servers...");
    await wait(1300);
    api.say("success", "The servers have stopped.");
    r.saved = true;
    r.phase = "stopped";
    live.planned = false;
    report();
    // The game is never closed. With live audio in and the game open, a window Stop leaves the
    // audio for the next command; otherwise `run` waits for the game to close to put the beta's
    // audio back, until the game closes or a Stop (Leave it for next time) leaves it. run.lock is
    // held meanwhile.
    if (live.swapped) {
      if (!world.game) {
        live.swapped = false;
      } else if (api.stopAsked()) {
        api.say("warning", liveStaysIn);
      } else {
        api.say("info", "Waiting for the game to close, to put the beta's audio back. Use Leave it for next time on Play to leave that until the next start.");
        live.puttingBack = true;
        report();
        for (;;) {
          await wait(250);
          if (api.stopAsked()) {
            api.say("warning", liveStaysIn);
            break;
          }
          if (!world.game) {
            live.swapped = false;
            break;
          }
        }
        live.puttingBack = false;
      }
      report();
    }
    world.servers = "stopped";
    if (ending) throw ending;
  }

  // The play task in its play loop (running, or asking its stop question), for a key or a kick;
  // refused in the engine's words otherwise.
  const notHere = "The servers aren't running from this window.";
  const stillStarting = "The servers are still starting.";
  const kickStopped = "Start the servers to kick a player.";

  function playingTask() {
    const t = current;
    if (!t || !t.runTask || t.state === "ended") throw refused(notHere);
    if (!t.run || t.run.phase === "starting") throw refused(stillStarting);
    if (t.run.phase === "running" || t.run.phase === "confirm_stop") return t;
    throw refused(notHere);
  }

  // Play's words (src/gui/playscreen.zig): its close box, its box while stopping, and its ending.
  const playClosing = {
    title: "The servers are running", text: "Stop them and close ZZZPSTools? Changes are saved first.", keep: "Cancel", stop: "Stop and close",
    stoppingTitle: "Saving and stopping…", stoppingText: "Every player is kicked first, so their changes are saved.",
  };
  const playEnds = { headings: { done: "Servers stopped", stopped: "Servers stopped", cancelled: "Servers stopped" }, again: null, back: "Done" };

  tasks["play"] = {
    name: "play", label: "Play", title: "Play", screen: "play", ends: playEnds, runTask: true, closing: playClosing,
    run: function (api) { return runPlay(api, false); },
  };
  // The UID box's Kick for servers started from a terminal.
  tasks["kick"] = {
    name: "kick", label: "Kick", title: "Kick", screen: "play", ends: { again: null, back: "Done" },
    run: async function (api) {
      await api.sleep(500);
      kickSay(api, kickWanted);
    },
  };

  // The stopped box's words, by whether every player was saved first.
  function stoppedText(saved) {
    if (saved === null || saved === undefined) return "The servers are stopped.";
    return saved ? "Changes are saved. You can safely close the game now." : "Not every change could be saved. The Activity says why.";
  }

  // ---- What the Change screens' made-up answers share (src/gui/changeparts.zig and changes.zig) ----

  // A made-up picture: a plain wide shape in a colour of its own.
  function shapePic(name, n) {
    const svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 80 60" fill="none" stroke="hsl(' + (n * 47) % 360 + ' 60% 58%)" stroke-width="7">' +
      '<circle cx="40" cy="30" r="' + (15 + (n % 3) * 4) + '"/><path d="M4 ' + (12 + (n % 4) * 12) + 'H76"/></svg>';
    return { name: name, picture: "data:image/svg+xml," + encodeURIComponent(svg), letter: name.charAt(0) };
  }

  // A view's arguments, checked as the engine checks them (changeparts.wantOf).
  const viewArgKeys = ["uid", "q", "attribute", "specialty", "rarity", "selected", "by_id"];
  function viewArgs(args) {
    const a = args === null ? {} : args;
    if (typeof a !== "object" || Array.isArray(a)) throw notUnderstood();
    Object.keys(a).forEach(function (key) {
      const v = a[key];
      if (viewArgKeys.indexOf(key) < 0) throw notUnderstood();
      if (key === "selected" ? !(v === null || Number.isInteger(v)) : (key === "uid" || key === "q") ? typeof v !== "string" : !(v === null || typeof v === "string")) throw notUnderstood();
    });
    if (world.installed === "none") throw refused("ZZZPSTools isn't set up yet.");
    return a;
  }

  // The UID box's text as a number, or null.
  function uidNumber(text) {
    return typeof text === "string" && /^\s*\d+\s*$/.test(text) ? Number(text.trim()) : null;
  }

  const noUid = "Type the player's UID first.";

  // Whose UID it is, as the engine's `uid` says it.
  function uidLine(uid) {
    const player = uid === null ? null : nowPlayers().filter(function (p) { return p.uid === uid; })[0];
    const name = player ? player.title.split(" · ")[1] : null;
    return { name: name === "(name unknown)" ? null : name, note: uid !== null && !player ? "not on this server yet" : null };
  }

  function chipsOf(values, picked) {
    return values.map(function (v) { return { value: v, label: v, icon: null, on: v === picked }; });
  }
  const specialties = ["Attack", "Stun", "Anomaly", "Support", "Defense", "Rupture", "Armorer"];

  // The ID box: a listed ID jumps, another from `low` to `high` opens by ID, anything else is refused.
  const openedById = "Opened by ID. It isn't in this list yet.";
  function byIdOf(text, what, listed, low, high) {
    if (typeof text !== "string") return { id: null, refused: null };
    const t = text.trim();
    if (!/^\d+$/.test(t)) return { id: null, refused: { refused: "Type the " + what + " ID as a number." } };
    const id = Number(t);
    if (listed.indexOf(id) >= 0 || (id >= low && id <= high)) return { id: id, refused: null };
    return { id: null, refused: { refused: "The active build has no " + what + " with ID " + id + "." } };
  }

  // The UID a change goes to, from the box's text.
  function changeUid(args) {
    if (!args || typeof args !== "object" || Array.isArray(args) || typeof args.uid !== "string") throw notUnderstood();
    const uid = uidNumber(args.uid);
    if (uid === null) throw refused(noUid);
    return uid;
  }

  // A change of `screen` on the made-up lane: started at once (refused while another is sent), it
  // runs a moment later, and may take its time (a promise); its lines go to the Activity, its warnings
  // and failures to one card, then `changed`. As in the engine, the facts' `sending` goes off at its next
  // read of them, after that.
  function startChange(screen, run) {
    if (world.installed === "none") throw refused("ZZZPSTools isn't set up yet.");
    if (lane.busy) throw refused("A change is still being sent. Wait a moment.");
    lane.busy = true;
    pushFacts();
    const card = [];
    const say = function (level, text) {
      addActivity(level, text);
      if (level === "warning" || level === "failure") card.push(text);
    };
    setTimeout(async function () {
      try {
        await run(say);
      } catch (err) {
        say("failure", "Something unexpected went wrong. If it keeps happening, report it with this code: " + (err && err.name ? err.name : String(err)));
      }
      if (card.length) event("error", { text: card.join(" ") });
      lane.busy = false;
      event("changed", { screen: screen, ok: card.length === 0 });
      setTimeout(pushFacts, 1000);
    }, 900);
    return null;
  }

  // ctl's refusals in the window's words, said when they apply: the servers don't answer, the
  // player isn't logged in, and for something added, their bag is full. False when one was said.
  function serversAnswer(say) {
    if (world.servers !== "stopped") return true;
    say("warning", "The game server isn't answering, so nothing was changed. Are the servers still running?");
    return false;
  }
  function loggedIn(say, uid) {
    if (!lane.loggedOut) return true;
    say("warning", "UID " + uid + " isn't logged in, so nothing was changed. Log in to the game first.");
    return false;
  }
  function roomFor(say, uid) {
    if (!lane.bagFull) return true;
    say("warning", "UID " + uid + " already has as many as the server allows, so nothing was added.");
    return false;
  }

  // ---- The W-Engine screen, made up (src/gui/wenginescreen.zig) ----
  // Every specialty, S, A and B, lowest ID first. The last is one the made-up sites don't know yet:
  // no name, no facts and no picture.

  const madeEngines = [
    [15001, "Tin Whistle", "Attack", "B"], [15002, "Paper Kite", "Stun", "B"], [15003, "Spare Fuse", "Anomaly", "B"],
    [15004, "Rope and Pulley", "Support", "B"], [15005, "Dented Kettle", "Defense", "B"],
    [16001, "Quiet Furnace", "Attack", "A"], [16002, "Harbour Bell", "Stun", "A"], [16003, "Moth Engine", "Anomaly", "A"],
    [16004, "Copper Lantern", "Support", "A"], [16005, "Stone Umbrella", "Defense", "A"], [16006, "Thorn Dial", "Rupture", "A"],
    [16007, "Rivet Crown", "Armorer", "A"], [16008, "Glass Orchard", "Support", "A"],
    [17001, "Lamplighter's Hook", "Attack", "S"], [17002, "Slow Comet", "Stun", "S"], [17003, "Violet Static", "Anomaly", "S"],
    [17004, "The Ninth Tram to Nowhere", "Support", "S"], [17005, "Winter Gate", "Defense", "S"], [17006, "Marrow Clock", "Rupture", "S"],
    [17007, "Anvil Choir", "Armorer", "S"], [17990, null, null, null],
  ].map(function (e, n) {
    const name = e[1] || "W-Engine " + e[0];
    return { id: e[0], name: name, specialty: e[2], rarity: e[3], pic: e[1] ? shapePic(name, n) : letterPic(name) };
  });
  const engineRows = [
    { key: "level", label: "Level", kind: "step", min: 1, max: 60, start: 60 },
    { key: "modification", label: "Modification", kind: "seg", min: 1, max: 5, start: 5 },
    { key: "phase", label: "Phase", kind: "seg", min: 1, max: 5, start: 1 },
  ];
  const engineLow = 10000;
  const engineHigh = 19999;

  function madeEngine(id) {
    return madeEngines.filter(function (e) { return e.id === id; })[0] || null;
  }

  function wengineView(args) {
    const a = viewArgs(args);
    const uid = uidNumber(a.uid || "");
    const listed = madeEngines.map(function (e) { return e.id; });
    if (Number.isInteger(a.selected) && listed.indexOf(a.selected) < 0 && (a.selected < engineLow || a.selected > engineHigh)) throw notUnderstood();
    const q = (a.q || "").toLowerCase();
    const tiles = madeEngines.filter(function (e) {
      return e.name.toLowerCase().indexOf(q) >= 0 && (!a.specialty || e.specialty === a.specialty) && (!a.rarity || e.rarity === a.rarity);
    }).map(function (e) { return { id: e.id, pic: e.pic, sub: null, locked: false, hover: e.name }; });
    const box = byIdOf(a.by_id, "W-Engine", listed, engineLow, engineHigh);
    const id = box.id !== null ? box.id : Number.isInteger(a.selected) ? a.selected : tiles.length ? tiles[0].id : null;
    let panel = null;
    if (id !== null) {
      const e = madeEngine(id);
      const name = e ? e.name : "W-Engine " + id;
      panel = {
        id: id, pic: e ? e.pic : letterPic(name), name: name,
        facts: !e ? openedById : e.specialty ? e.specialty + " · " + e.rarity + "-rank" : "",
        rows: engineRows,
        note: "Adds a new copy to the player. It doesn't change one they already have, so you can add as many as you like.",
        button: "Add to player",
      };
    }
    return {
      uid: uidLine(uid), no_uid: uid === null ? noUid : null,
      chips: { specialty: chipsOf(specialties, a.specialty), rarity: chipsOf(["S", "A", "B"], a.rarity) },
      tiles: tiles, empty: tiles.length ? null : "No W-Engine matches.", by_id: box.refused, panel: panel,
    };
  }

  function wengineAdd(args) {
    if (!args || typeof args !== "object" || Array.isArray(args) || Object.keys(args).length !== 5) throw notUnderstood();
    const within = function (v, min, max) { return Number.isInteger(v) && v >= min && v <= max; };
    if (!within(args.id, engineLow, engineHigh) || !engineRows.every(function (row) { return within(args[row.key], row.min, row.max); })) throw notUnderstood();
    const uid = changeUid(args);
    const e = madeEngine(args.id);
    return startChange("wengine", function (say) {
      if (!serversAnswer(say) || !loggedIn(say, uid) || !roomFor(say, uid)) return;
      say("success", "Added " + (e ? e.name : "W-Engine " + args.id) + " to UID " + uid + ".");
    });
  }

  // ---- The disc sets and the disc form, made up (src/gui/discscreen.zig and discform.zig) ----
  // A dozen sets, lowest ID first, with bonuses in the game's way: its white, three colours and a term
  // with hover text. The last is one the made-up sites don't know yet: no name, bonuses or picture.

  const white = "#FFFFFF";
  const ember = "#FF6A3D";
  const tide = "#4FC3FF";
  const moss = "#8BE05A";
  const glow = { term: "Glow: made up. A glowing enemy takes a little more damage for 8 s, and it doesn't stack." };
  // A bonus from its pieces: text, or [text, a colour or a term].
  function bonusOf(pieces) {
    return pieces.map(function (p) {
      const plain = typeof p === "string";
      const mark = plain ? null : p[1];
      return {
        text: plain ? p : p[0], color: typeof mark === "string" && mark !== white ? mark : null,
        strong: !plain, hover: mark && mark.term ? mark.term : null,
      };
    });
  }
  const discSets = [
    // Its 4-piece fills six lines in a small window, as a real one can, so the right side scrolls there.
    [343, "Velvet Arc", [["Fire DMG", ember], " +8%."],
      ["After a dodge, ", ["Fire DMG", ember], " rises by ", ["12%", white], " for 10 s, up to 2 times.\nAt 2 times, hits also leave the enemy with ", ["Glow", glow],
        ". While the wearer is off the field, whoever took their place keeps half of the ", ["Fire DMG", ember], " for ", ["6 s", white], ", once every 20 s. Back on the field, the wearer starts again."]],
    [401, "Grey Harbour", ["DEF +", ["14%", white], "."], ["While shielded, the wearer takes ", ["9%", white], " less damage."]],
    [402, "Tin Comet", [["Ice DMG", tide], " +8%."], ["The first hit after a switch deals ", ["22%", white], " more ", ["Ice DMG", tide], ", once every 12 s."]],
    [403, "Paper Tide", ["ATK +", ["9%", white], "."], ["A Chain Attack raises the squad's ATK by ", ["11%", white], " for 15 s."]],
    [404, "Moss Parade", [["Wind DMG", moss], " +8%."], ["Every third ", ["Wind DMG", moss], " hit strikes twice. The second deals ", ["30%", white], " of the first."]],
    [405, "Lantern Fugue", ["Anomaly Proficiency +", ["25", white], "."], ["An enemy with ", ["Glow", glow], " is hurt ", ["16%", white], " more by Anomalies."]],
    [406, "Salt Almanac", ["HP +", ["9%", white], "."], ["Healing anyone in the squad raises Energy Regen by ", ["0.2", white], " a second for 8 s."]],
    [407, "Rooftop Semaphore", ["Crit Rate +", ["7%", white], "."], ["A crit raises Crit DMG by ", ["5%", white], " for 6 s, up to 5 times."]],
    [408, "The Long Way Round the Reservoir", ["Impact +", ["5%", white], "."], ["A stunned enemy stays stunned ", ["1 s", white], " longer."]],
    [409, "Cinder Waltz", [["Fire DMG", ember], " +8%."], ["Below half HP, ", ["Fire DMG", ember], " +", ["20%", white], ". Above it, ", ["Ice DMG", tide], " +", ["10%", white], "."]],
    [410, "Quiet Turnstile", ["PEN Ratio +", ["7%", white], "."], []],
    [411, null, [], []],
  ].map(function (s, n) {
    const name = s[1] || "Disc set " + s[0];
    return { id: s[0], name: name, two: bonusOf(s[2]), four: bonusOf(s[3]), pic: s[1] ? shapePic(name, n + 3) : letterPic(name) };
  });
  const setLow = 100;
  const setHigh = 654;

  function discSet(id) {
    return discSets.filter(function (s) { return s.id === id; })[0] || null;
  }

  function isSet(id) { return Number.isInteger(id) && id >= setLow && id <= setHigh; }

  // A set's bonuses as hover text has them, after a name or other words (changeparts.bonusLines).
  function bonusLines(s) {
    const line = function (label, bonus) {
      return bonus.length ? "\n\n" + label + bonus.map(function (p) { return p.text; }).join("") : "";
    };
    return line("2-piece: ", s.two) + line("4-piece: ", s.four);
  }

  // The grid's tiles, with the bonuses on hover.
  function setTiles() {
    return discSets.map(function (s) { return { id: s.id, pic: s.pic, sub: null, locked: false, hover: s.name + bonusLines(s) }; });
  }

  function discView(args) {
    const a = viewArgs(args);
    if (a.q || a.attribute || a.specialty || a.rarity) throw notUnderstood();
    const uid = uidNumber(a.uid || "");
    const listed = discSets.map(function (s) { return s.id; });
    if (Number.isInteger(a.selected) && !isSet(a.selected)) throw notUnderstood();
    // The sites write 343 as 34300.
    const long = typeof a.by_id === "string" && /^\s*\d{5}\s*$/.test(a.by_id) ? Number(a.by_id) : 0;
    const box = byIdOf(long >= 10000 && long <= 65499 ? String(Math.floor(long / 100)) : a.by_id, "disc set", listed, setLow, setHigh);
    const id = box.id !== null ? box.id : Number.isInteger(a.selected) ? a.selected : listed[0];
    const s = discSet(id);
    const name = s ? s.name : "Disc set " + id;
    return {
      uid: uidLine(uid), no_uid: uid === null ? noUid : null, tiles: setTiles(), empty: null, by_id: box.refused,
      panel: { id: id, pic: s ? s.pic : letterPic(name), name: name, note: s ? null : openedById, two: s ? s.two : [], four: s ? s.four : [] },
    };
  }

  // The stats a disc can have: [ID, name, the slots it can be the main stat on, whether it can be a substat].
  const discStats = [
    ["11", "Flat HP", [1], true], ["12", "HP%", [4, 5, 6], true], ["21", "Flat ATK", [2], true], ["22", "ATK%", [4, 5, 6], true],
    ["31", "Flat DEF", [3], true], ["32", "DEF%", [4, 5, 6], true], ["41", "Flat PEN", [], true], ["51", "Anomaly Proficiency", [4], true],
    ["52", "Crit DMG", [4], true], ["53", "Crit Rate", [4], true], ["61", "PEN Ratio", [5], false], ["62", "Electric DMG Bonus", [5], false],
    ["71", "Energy Regen", [6], false], ["72", "Impact", [6], false],
  ];
  const customOption = { value: "custom", label: "Custom…" };
  function statOption(s) { return { value: s[0], label: s[1] }; }
  function mainOptions(slot) {
    return discStats.filter(function (s) { return s[2].indexOf(slot) >= 0; }).map(statOption).concat(customOption);
  }
  const subOptions = [{ value: "", label: "(none)" }].concat(discStats.filter(function (s) { return s[3]; }).map(statOption), customOption);
  function offers(options, pick) {
    return options.some(function (o) { return o.value === pick; });
  }

  const blankMain = { pick: "", id: "", value: "" };
  const blankSub = { pick: "", id: "", value: "", rolls: 1 };
  const blankDisc = { slot: 1, level: 15, disc: { main: blankMain, subs: [blankSub, blankSub, blankSub, blankSub] } };

  // What the page sent in the blank form's shape (discform.parse): what's missing is blank, null is the
  // blank form, and anything else is refused. A blank null is a number or null.
  function formOf(blank, sent) {
    if (sent === undefined) sent = blank;
    if (blank === null && sent === null) return null;
    if (typeof blank === "boolean") {
      if (typeof sent !== "boolean") throw notUnderstood();
      return sent;
    }
    if (blank === null || typeof blank !== "object") {
      if (typeof blank === "string" ? typeof sent !== "string" : !(Number.isInteger(sent) && sent >= 0)) throw notUnderstood();
      return sent;
    }
    if (Array.isArray(blank)) {
      if (!Array.isArray(sent) || sent.length > blank.length) throw notUnderstood();
      return blank.map(function (b, i) { return formOf(b, sent[i]); });
    }
    if (sent === null) sent = blank;
    if (typeof sent !== "object" || Array.isArray(sent) || Object.keys(sent).some(function (key) { return !(key in blank); })) throw notUnderstood();
    const out = {};
    Object.keys(blank).forEach(function (key) { out[key] = formOf(blank[key], sent[key]); });
    return out;
  }

  // The form with its slot, level and picks checked, and its main stat settled: kept when the slot has
  // it or it's Custom…, else the slot's first (discscreen.settled).
  function settledDisc(sent) {
    const f = formOf(blankDisc, sent);
    if (f.slot < 1 || f.slot > 6 || f.level > 15) throw notUnderstood();
    const main = f.disc.main;
    if (!offers(mainOptions(f.slot), main.pick)) {
      if (main.pick && !discStats.some(function (s) { return s[0] === main.pick && s[2].length; })) throw notUnderstood();
      main.pick = mainOptions(f.slot)[0].value;
    }
    checkSubs(f.disc);
    return f;
  }
  function checkSubs(disc) {
    disc.subs.forEach(function (s) {
      if (!offers(subOptions, s.pick) || s.rolls < 1 || s.rolls > 6) throw notUnderstood();
    });
  }

  function within(text, min, max) { return /^ *\d+ *$/.test(text) && Number(text) >= min && Number(text) <= max; }

  // Why a disc can't be sent yet, or null (discform.check).
  function customWaits(disc) {
    const unfinished = [disc.main].concat(disc.subs).some(function (s) {
      return s.pick === "custom" && !(within(s.id, 1, 65535) && within(s.value, 0, 4095));
    });
    return unfinished ? "Custom… needs a stat ID from 1 to 65535 and a value from 0 to 4095." : null;
  }

  // The form of a `form` look's arguments, {"form"}, read by `read`.
  function formArg(args, read) {
    const a = args === null ? {} : args;
    if (typeof a !== "object" || Array.isArray(a) || Object.keys(a).some(function (key) { return key !== "form"; })) throw notUnderstood();
    const f = read(a.form);
    if (world.installed === "none") throw refused("ZZZPSTools isn't set up yet.");
    return f;
  }

  function discForm(args) {
    const f = formArg(args, settledDisc);
    return {
      form: f,
      rows: [
        { key: "slot", label: "Slot", kind: "seg", min: 1, max: 6, start: 1 },
        { key: "level", label: "Level", kind: "step", min: 0, max: 15, start: 15 },
      ],
      mains: mainOptions(f.slot), stats: subOptions, rolls: { min: 1, max: 6 },
      note: "A substat can have 1 to 6 rolls. The game shows 0 for more than that.",
      button: "Add to player", why: customWaits(f.disc),
    };
  }

  function discAdd(args) {
    if (!args || typeof args !== "object" || Array.isArray(args) || Object.keys(args).length !== 3 || !isSet(args.id) || !("form" in args)) throw notUnderstood();
    const f = settledDisc(args.form);
    const uid = changeUid(args);
    const s = discSet(args.id);
    return startChange("drivedisc", function (say) {
      const why = customWaits(f.disc);
      if (why) return say("warning", why);
      if (!serversAnswer(say) || !loggedIn(say, uid) || !roomFor(say, uid)) return;
      say("success", "Added " + (s ? s.name : "Disc set " + args.id) + " (slot " + f.slot + ") to UID " + uid + ".");
    });
  }

  // ---- The Loadout screen, made up (src/gui/rollrules.zig, loadoutform.zig, loadoutscreen.zig and
  // loadoutactions.zig, and src/sheet.zig and puton.zig) ----
  // The rules for rolls, for loading and for what putting it on needs are the engine's. The characters are
  // the Character screen's, with gear by specialty, and their stats are made up and worked out more simply.

  const setBoxes = {
    four: { pc: "4pc", where: "Discs 1 to 4", title: "Choose the 4-piece set", first: "Choose the 4-piece set first.", from: 0, to: 4 },
    two: { pc: "2pc", where: "Discs 5 and 6", title: "Choose the 2-piece set", first: "Choose the 2-piece set first.", from: 4, to: 6 },
  };
  // names.json's roll_order.
  const rollOrder = ["52", "53", "22", "51", "12", "32", "21", "11", "31", "41"];
  const six = [0, 1, 2, 3, 4, 5];
  const noLoadout = {
    who: null, four: null, two: null, own: [null, null, null, null, null, null], level: 15, discs: six.map(function () { return blankDisc.disc; }),
    standard: true, effective: 3, plus: null,
  };

  function halfOf(i) { return i < 4 ? "four" : "two"; }
  function setOf(f, i) { return f[halfOf(i)] !== null ? f[halfOf(i)] : f.own[i]; }
  function setNameOf(id) { return (discSet(id) || { name: "Disc set " + id }).name; }
  // The one main stat a disc can have (1 to 3), or null.
  function fixedMain(n) { return n <= 3 ? mainOptions(n)[0] : null; }
  function statName(key) { return (discStats.filter(function (s) { return s[0] === key; })[0] || [0, "Stat " + key])[1]; }
  // The stat a main stat or a substat is; a Custom… one by its ID, "" while there's none.
  function keyOf(s) { return s.pick !== "custom" ? s.pick : within(s.id, 1, 65535) ? String(Number(s.id)) : ""; }
  function mainKey(disc, n) { return keyOf(disc.main) || (fixedMain(n) && !disc.main.pick ? fixedMain(n).value : ""); }

  // ---- The rolls (rollrules.zig) ----

  function rollsOn(f, key) {
    return f.discs.reduce(function (sum, disc) { return disc.subs.reduce(function (n, s) { return keyOf(s) === key ? n + s.rolls : n; }, sum); }, 0);
  }
  function mostOf(f, key) {
    if (!f.standard) return null;
    const less = [3, 4, 5].filter(function (i) { return mainKey(f.discs[i], i + 1) === key; }).length * 2;
    return Math.min(14, 14 - less + (f.effective === 2 && String(f.plus) === key ? 2 : 0));
  }
  function addedOf(f) { return rollOrder.reduce(function (n, key) { return n + Math.max(0, rollsOn(f, key) - 2); }, 0); }
  function totalOf(f) { return rollOrder.reduce(function (n, key) { return n + rollsOn(f, key); }, 0); }
  function whyAtMost(f, key) {
    const most = mostOf(f, key);
    if (most === null) return null;
    if (rollsOn(f, key) >= most) return statName(key) + " is at its most, " + most + (most < 14 ? ": it's also a main stat, which takes 2 off for each." : ".");
    return rollsOn(f, key) >= 2 && addedOf(f) >= 28 ? "All 28 added rolls are used. Take one off another substat first." : null;
  }
  // Where one more roll goes: a line with room, else a new one, on a disc whose main stat it is last.
  function placeFor(f, key) {
    let found = null;
    f.discs.forEach(function (disc) { disc.subs.forEach(function (s) { if (!found && s.pick === key && s.rolls < 6) found = s; }); });
    [false, true].forEach(function (same) {
      f.discs.forEach(function (disc, i) {
        if (found || (mainKey(disc, i + 1) === key) !== same || disc.subs.some(function (s) { return keyOf(s) === key; })) return;
        found = disc.subs.filter(function (s) { return !s.pick; })[0] || null;
      });
    });
    return found;
  }
  function whyNotMore(f, key) { return whyAtMost(f, key) || (placeFor(f, key) ? null : "No disc has a free line for it."); }
  function rollMore(f, key) {
    const s = placeFor(f, key);
    if (!s) return;
    s.rolls = s.pick ? s.rolls + 1 : 1;
    s.pick = key;
  }
  function rollLess(f, key) {
    const lines = [];
    f.discs.forEach(function (disc) { disc.subs.forEach(function (s) { if (s.pick === key) lines.push(s); }); });
    const last = lines.pop();
    if (!last) return false;
    if (last.rolls > 1) last.rolls -= 1;
    else Object.assign(last, blankSub);
    return true;
  }
  function overSaid(f) {
    if (!f.standard) return null;
    const over = rollOrder.filter(function (key) { return rollsOn(f, key) > mostOf(f, key); })[0];
    if (over) return statName(over) + " has " + rollsOn(f, over) + " rolls and the most is " + mostOf(f, over) + ". Take " + (rollsOn(f, over) - mostOf(f, over)) + " off.";
    return addedOf(f) > 28 ? addedOf(f) + " rolls are added and the most is 28. Take " + (addedOf(f) - 28) + " off." : null;
  }

  // ---- What the made-up characters have on ----

  // By specialty: the 4-piece and the 2-piece set, the main stats of discs 4 to 6, and each disc's substats as "stat rolls".
  const madeGear = {
    Attack: [403, 410, ["53", "61", "22"], ["52 6, 53 6, 22 6, 21 2", "52 6, 53 3, 22 5, 12 2", "52 2, 11 2, 32 2, 31 2", "41 2, 51 2", "", ""]],
    Stun: [408, 407, ["53", "61", "72"], ["52 6, 53 6, 22 6, 21 2", "52 6, 53 4, 22 6, 12 2", "11 2, 32 2, 31 2, 41 2", "51 2", "", ""]],
    Anomaly: [405, 403, ["51", "62", "71"], ["51 6, 22 6, 21 6, 52 2", "51 6, 22 6, 12 2, 53 2", "51 2, 22 2, 11 2, 32 2", "31 2, 41 2", "", ""]],
    Support: [406, 401, ["12", "12", "71"], ["22 6, 12 6, 51 6, 52 2", "22 6, 12 4, 51 4, 53 2", "22 2, 21 2, 11 2, 32 2", "31 2, 41 2", "", ""]],
    Defense: [401, 407, ["53", "32", "32"], ["52 6, 53 6, 32 6, 22 2", "52 6, 53 4, 32 4, 12 2", "52 2, 21 2, 11 2, 51 2", "31 2, 41 2", "", ""]],
    Rupture: [406, 407, ["53", "12", "12"], ["52 6, 53 6, 12 6, 22 2", "52 6, 53 4, 12 4, 21 2", "52 2, 11 2, 32 2, 51 2", "31 2, 41 2", "", ""]],
    Armorer: [401, 407, ["53", "62", "32"], ["52 6, 32 6, 53 6, 22 2", "52 6, 32 6, 53 2, 12 2", "52 2, 21 2, 11 2, 51 2", "31 2, 41 2", "", ""]],
  };
  // Whose each W-Engine is.
  const signatures = { 1811: 17003, 1791: 17006, 1771: 17005, 1751: 17001, 1731: 16004, 1711: 16002, 1691: 17007, 1671: 16001, 1651: 17002, 1631: 16003, 1611: 16005, 1591: 17004 };

  function starFor(level) { return Math.max(1, Math.floor((level - 1) / 10)); }
  function copyOf(value) { return JSON.parse(JSON.stringify(value)); }

  // {engine, discs: [{set, level, disc} or null ×6]}. Hollis's sets are laid out another way, Kit has a stat
  // names.json doesn't, and Bramble has nothing on.
  function madeWorn(agent) {
    const gear = madeGear[agent.specialty];
    if (agent.name === "Bramble") return { engine: null, discs: six.map(function () { return null; }) };
    const discs = six.map(function (i) {
      const subs = gear[3][i].split(", ").filter(Boolean).map(function (s) { return Object.assign({}, blankSub, { pick: s.split(" ")[0], rolls: Number(s.split(" ")[1]) }); });
      while (subs.length < 4) subs.push(Object.assign({}, blankSub));
      return { set: i < 4 ? gear[0] : gear[1], level: 15, disc: { main: Object.assign({}, blankMain, { pick: i < 3 ? "" : gear[2][i - 3] }), subs: subs } };
    });
    if (agent.name === "Hollis") [2, 4].forEach(function (i) { discs[i].set = i === 2 ? gear[1] : gear[0]; });
    if (agent.name === "Kit") discs[4].disc.subs[0] = { pick: "custom", id: "777", value: "5", rolls: 2 };
    return { engine: { id: signatures[agent.id], level: 60, star: 5, phase: 1 }, discs: discs };
  }

  // What each player's characters have on, and what lies in their bag, by UID: kept from when it's first asked.
  const wornBy = {};
  function gearOf(uid) {
    if (!wornBy[uid]) {
      wornBy[uid] = { on: {}, bag: [] };
      madeAgents.forEach(function (agent) { wornBy[uid].on[agent.id] = madeWorn(agent); });
    }
    return wornBy[uid];
  }

  // One disc or W-Engine as the server compares them: the order of the substats and lines with nothing don't count.
  function discMark(slot, worn) {
    if (!worn) return null;
    const line = function (s) { return keyOf(s) + "/" + (s.pick === "custom" ? s.value : "") + "/" + (s.rolls || 0); };
    return JSON.stringify([slot, worn.set, worn.level, mainKey(worn.disc, slot), worn.disc.subs.filter(function (s) { return s.pick; }).map(line).sort()]);
  }
  function engineMark(e) { return e ? JSON.stringify([e.id, e.level, e.star || starFor(e.level), e.phase]) : null; }

  // ---- The form (loadoutform.zig) ----

  function loadoutOf(sent) {
    const own = sent && typeof sent === "object" && !Array.isArray(sent) ? Object.assign({}, sent) : sent;
    const engine = own && own.engine !== undefined ? own.engine : null;
    if (own) delete own.engine;
    const f = Object.assign({ who: null, engine: null }, formOf(noLoadout, own));
    if (engine !== null) f.engine = Object.assign({ star: null }, formOf({ id: 0, level: 60, star: null, phase: 1 }, engine));
    const e = f.engine;
    if (e && (e.id < engineLow || e.id > engineHigh || e.level < 1 || e.level > 60 || e.phase < 1 || e.phase > 5 || (e.star !== null && e.star > 5))) throw notUnderstood();
    if (f.level > 15 || (f.effective !== 2 && f.effective !== 3) || (f.plus !== null && rollOrder.indexOf(String(f.plus)) < 0)) throw notUnderstood();
    f.own.concat(f.four, f.two).forEach(function (id) { if (id !== null && !isSet(id)) throw notUnderstood(); });
    f.discs.forEach(function (disc, i) {
      if (disc.main.pick && !offers(mainOptions(i + 1), disc.main.pick)) throw notUnderstood();
      checkSubs(disc);
    });
    return f;
  }
  function newLoadout(f) {
    f.discs = copyOf(noLoadout.discs);
    if (f.standard) rollOrder.forEach(function (key) { rollMore(f, key); rollMore(f, key); });
    return Object.assign(f, { four: null, two: null, own: copyOf(noLoadout.own), level: 15 });
  }
  function loadGear(f, on) {
    newLoadout(f);
    f.engine = copyOf(on.engine);
    if (!on.discs.some(Boolean)) return;
    f.discs = on.discs.map(function (d) { return d ? copyOf(d.disc) : copyOf(blankDisc.disc); });
    f.own = on.discs.map(function (d) { return d ? d.set : null; });
    const levels = on.discs.filter(Boolean).map(function (d) { return d.level; });
    f.level = levels.every(function (n) { return n === levels[0]; }) ? levels[0] : 15;
    Object.keys(setBoxes).forEach(function (half) {
      const own = f.own.slice(setBoxes[half].from, setBoxes[half].to);
      if (own[0] === null || own.some(function (id) { return id !== own[0]; })) return;
      f[half] = own[0];
      for (let i = setBoxes[half].from; i < setBoxes[half].to; i++) f.own[i] = null;
    });
    if (f.effective !== 2 || !overSaid(f)) return;
    const before = f.plus;
    f.plus = Number(rollOrder.filter(function (key) { f.plus = Number(key); return !overSaid(f); })[0]) || before;
  }
  function clickOn(f, uid, act) {
    const a = formOf({ do: "", id: null, key: null, disc: null }, act);
    const save = uid === null ? null : charSaveOf(uid).save;
    const onNow = function (id) { return save && save.chars[id] ? gearOf(uid).on[id] : null; };
    if (a.do === "who") {
      const on = onNow(a.id);
      if (!on) return;
      f.who = a.id;
      f.effective = ["Support", "Anomaly", "Defense"].indexOf(charAgent(a.id).specialty) >= 0 ? 2 : 3;
      f.plus = null;
      loadGear(f, on);
    } else if (a.do === "clear" && a.disc) {
      f.discs[a.disc - 1] = copyOf(blankDisc.disc);
    } else if (a.do === "clear") {
      newLoadout(f);
      f.engine = f.who !== null && onNow(f.who) ? copyOf(onNow(f.who).engine) : null;
    } else if ((a.do === "more" || a.do === "less") && rollOrder.indexOf(String(a.key)) >= 0) {
      const key = String(a.key);
      if (a.do === "less") rollLess(f, key);
      else if (!whyNotMore(f, key)) rollMore(f, key);
    } else if (a.do === "engine" && a.id !== null) {
      if (f.who !== null) f.engine = { id: a.id, level: 60, star: null, phase: 1 };
    } else throw notUnderstood();
  }

  // Why disc `n` can't be sent yet, or null.
  function sixWaits(f, n) {
    const disc = f.discs[n - 1];
    if (setOf(f, n - 1) === null) return setBoxes[halfOf(n - 1)].first;
    if (!disc.main.pick && !fixedMain(n)) return "Choose disc " + n + "'s main stat first.";
    const why = customWaits(disc);
    return why ? "Disc " + n + "'s " + why : null;
  }
  // Why the whole set can't be yet, or null: what's still to choose, then the first disc's own.
  function setWaits(f) {
    if (six.some(function (i) { return setOf(f, i) === null || (!f.discs[i].main.pick && !fixedMain(i + 1)); })) return "Choose both sets and the main stats for discs 4 to 6 first.";
    return six.map(function (i) { return sixWaits(f, i + 1); }).filter(Boolean)[0] || null;
  }

  // ---- What putting it on needs (puton.zig) ----

  // {why, needs: [6 discs then the W-Engine, each "on", "spare", "new" or null], allOn}.
  function putOf(f, uid) {
    if (f.who === null) return { why: "Choose a character first.", needs: null, allOn: false };
    const waits = setWaits(f);
    if (waits) return { why: waits, needs: null, allOn: false };
    const found = uid === null ? { kind: "typed" } : charSaveOf(uid);
    const over = overSaid(f);
    if (found.kind !== "ready") return { why: over || (found.kind === "typed" ? noUid : noSaveSaid(found.kind, uid)), needs: null, allOn: false };
    const all = gearOf(uid);
    const on = all.on[f.who];
    const need = function (now, wanted) { return wanted === null ? null : now === wanted ? "on" : all.bag.indexOf(wanted) >= 0 ? "spare" : "new"; };
    const wanted = six.map(function (i) { return { set: setOf(f, i), level: f.level, disc: f.discs[i] }; });
    const needs = wanted.map(function (d, i) { return need(discMark(i + 1, on.discs[i]), discMark(i + 1, d)); }).concat(need(engineMark(on.engine), engineMark(f.engine)));
    const odd = isKaysan() && f.discs.some(function (disc, i) {
      const keys = disc.subs.map(keyOf).filter(Boolean);
      return needs[i] !== "on" && (disc.main.pick === "custom" || disc.subs.some(function (s) { return s.pick === "custom"; }) || keys.some(function (key, k) { return keys.indexOf(key) !== k; }));
    });
    const allOn = needs.every(function (n) { return n === null || n === "on"; });
    return {
      why: over || (odd ? "This server won't put on a Custom… stat, or a disc with the same substat twice. Create the discs instead, and put them on in the game." : allOn ? charName(f.who) + " has all of this on already." : null),
      needs: needs, allOn: allOn && !over && !odd,
    };
  }
  function noSaveSaid(kind, uid) {
    return kind === "none" ? "UID " + uid + " has no save on this server yet. Log in to the game, then Kick to save." : "UID " + uid + "'s save is being written. It shows again in a moment.";
  }
  function countNeeds(needs, which) { return needs.filter(function (n) { return n === which; }).length; }
  function noteOf(needs) {
    const engine = { spare: "W-Engine from your inventory", new: "New W-Engine" }[needs[6]];
    const discs = needs.slice(0, 6);
    if (!engine && countNeeds(discs, "on") === 6) return "All of this is on already";
    const parts = engine ? [engine] : [];
    let noun = true;
    [["new", " new", ""], ["spare", "", " from your inventory"], ["on", "", " unchanged"]].forEach(function (w) {
      const n = countNeeds(discs, w[0]);
      if (!n) return;
      parts.push(n + w[1] + (noun ? (n === 1 ? " disc" : " discs") : "") + w[2]);
      noun = false;
    });
    return parts.join(", ");
  }

  // ---- The stats, made up (sheet.zig) ----

  // At level 60 with nothing on: HP, ATK, DEF, Impact, Crit Rate, Crit DMG, Anomaly Mastery and Proficiency, and Energy Regen.
  const madeStats = {
    Attack: [7600, 930, 610, 93, 19.4, 50, 94, 93, 1.2], Stun: [7700, 750, 600, 119, 5, 50, 92, 94, 1.2], Anomaly: [7600, 860, 610, 86, 5, 50, 150, 118, 1.2],
    Support: [7900, 760, 600, 84, 5, 50, 95, 96, 1.2], Defense: [8000, 730, 720, 95, 5, 50, 90, 90, 1.2],
    Rupture: [8300, 870, 440, 93, 19.4, 50, 92, 90, 0], Armorer: [5700, 630, 720, 93, 19.4, 50, 78, 77, 0],
  };
  // What one roll gives, and a main stat at level 15.
  const rollGives = { 11: 112, 12: 3, 21: 19, 22: 3, 31: 15, 32: 4.8, 41: 9, 51: 9, 52: 4.8, 53: 2.4 };
  const mainGives = { 11: 2200, 12: 30, 21: 316, 22: 30, 31: 184, 32: 48, 51: 92, 52: 48, 53: 24, 61: 24, 62: 30, 71: 60, 72: 18 };
  // The 2-piece bonuses that are plain stats: [stat, amount], or an attribute's DMG Bonus.
  const setGives = { 343: ["Fire", 8], 401: ["32", 14], 402: ["Ice", 8], 403: ["22", 9], 404: ["Wind", 8], 405: ["51", 25], 406: ["12", 9], 407: ["53", 7], 408: ["72", 5], 409: ["Fire", 8], 410: ["61", 7] };
  // A W-Engine's first stat, and its second by specialty.
  const engineGives = { Attack: ["53", 24], Stun: ["72", 18], Anomaly: ["22", 30], Support: ["71", 60], Defense: ["32", 48], Rupture: ["12", 30], Armorer: ["32", 48] };

  function grouped(n) { return Math.floor(n + 1e-6).toLocaleString("en-US"); }
  function percentOf(n) { return (Math.round(n * 10) / 10).toFixed(1).replace(/\.0$/, "") + "%"; }
  const wholeStats = ["11", "21", "31", "41", "51"];
  function amountOf(key, n) { return wholeStats.indexOf(key) >= 0 ? grouped(n) : percentOf(n); }
  function engineStats(e) {
    const known = madeEngine(e.id) || {};
    const second = engineGives[known.specialty] || ["22", 30];
    const star = e.star || starFor(e.level);
    const top = known.specialty === "Armorer" ? 448 : { S: 713, A: 624, B: 475 }[known.rarity] || 713;
    return { of: known.specialty === "Armorer" ? "DEF" : "ATK", first: Math.floor(top * (0.06 + 0.94 * e.level / 60)), key: second[0], second: second[1] * (1 + 0.3 * star) / 2.5 };
  }
  function engineSaid(e) {
    const g = engineStats(e);
    return g.of + " " + grouped(g.first) + " · " + statName(g.key).replace(/%$/, "") + " " + percentOf(g.second);
  }
  function madeSheet(f, entry) {
    const agent = charAgent(f.who);
    const b = madeStats[agent.specialty];
    const scale = 0.3 + 0.7 * entry.level / 60;
    const base = { HP: b[0] * scale, ATK: b[1] * scale, DEF: b[2] * scale };
    const a = {};
    const add = function (key, n) { a[key] = (a[key] || 0) + n; };
    const of = function (key) { return a[key] || 0; };
    if (f.engine) {
      const g = engineStats(f.engine);
      base[g.of] += g.first;
      add(g.key, g.second);
    }
    const counts = {};
    f.discs.forEach(function (disc, i) {
      const set = setOf(f, i);
      if (set === null && !disc.main.pick && !disc.subs.some(function (s) { return s.pick; })) return;
      if (set !== null) counts[set] = (counts[set] || 0) + 1;
      const main = mainKey(disc, i + 1);
      if (mainGives[main]) add(main, mainGives[main] * (1 + 0.2 * f.level) / 4);
      disc.subs.forEach(function (s) { if (rollGives[keyOf(s)]) add(keyOf(s), rollGives[keyOf(s)] * s.rolls); });
    });
    Object.keys(counts).forEach(function (set) { if (counts[set] >= 2 && setGives[set]) add(setGives[set][0], setGives[set][1]); });

    const hp = base.HP + Math.ceil(base.HP * of("12") / 100) + of("11");
    const atk = base.ATK + Math.floor(base.ATK * of("22") / 100) + of("21");
    const rows = [["HP", grouped(hp)], ["ATK", grouped(atk)], ["DEF", grouped(base.DEF * (1 + of("32") / 100) + of("31"))], ["Impact", grouped(b[3] * (1 + of("72") / 100))]];
    const dmg = b[5] + of("52");
    const from = agent.specialty === "Armorer" ? Math.floor(dmg * 35 + 1e-6) / 100 : 0;
    rows.push(["Crit Rate", percentOf(b[4] + of("53") + from), from ? "Includes " + percentOf(from) + " from Crit DMG: 0.35% for every 1%." : null], ["Crit DMG", percentOf(dmg)]);
    if (agent.specialty === "Armorer") rows.push(["Laceration DMG", "150%"]);
    rows.push(["Anomaly Mastery", grouped(b[6])], ["Anomaly Proficiency", grouped(b[7] + of("51"))]);
    if (agent.specialty === "Rupture") {
      rows.push(["Sheer Force", grouped(Math.floor(atk * 0.3) + Math.floor(hp * 0.1)), "Includes " + grouped(atk * 0.3) + " from ATK: 30% of it.\nIncludes " + grouped(hp * 0.1) + " from HP: 10% of it."]);
    } else rows.push(["PEN Ratio", percentOf(of("61"))], ["Flat PEN", grouped(of("41"))]);
    if (of("62")) add("Electric", of("62"));
    rows.push([agent.attribute + " DMG Bonus", percentOf(of(agent.attribute))]);
    ["Physical", "Fire", "Ice", "Electric", "Wind", "Ether"].forEach(function (name) { if (name !== agent.attribute && of(name)) rows.push([name + " DMG Bonus", percentOf(of(name))]); });
    if (b[8]) rows.push(["Energy Regen", (b[8] * (1 + of("71") / 100)).toFixed(2).replace(/\.?0+$/, "")]);
    return rows.map(function (r) { return { label: r[0], value: r[1], hover: r[2] || null }; });
  }

  // ---- The looks (loadoutscreen.zig) ----

  function loadoutView(args) {
    const a = args === null ? {} : args;
    if (typeof a !== "object" || Array.isArray(a) || Object.keys(a).some(function (key) { return ["uid", "who", "all"].indexOf(key) < 0; })) throw notUnderstood();
    if (typeof (a.uid || "") !== "string" || !(a.who === undefined || a.who === null || Number.isInteger(a.who)) || ["undefined", "boolean"].indexOf(typeof a.all) < 0) throw notUnderstood();
    if (world.installed === "none") throw refused("ZZZPSTools isn't set up yet.");
    const uid = uidNumber(a.uid || "");
    const found = uid === null ? { kind: "typed", save: null } : charSaveOf(uid);
    const kind = Number.isInteger(a.who) && charAgent(a.who) ? charAgent(a.who).specialty : null;
    const own = signatures[a.who];
    const all = !!a.all || kind === null;
    const engines = madeEngines.filter(function (e) { return all || e.specialty === kind; }).sort(function (x, y) { return (y.id === own) - (x.id === own) || y.id - x.id; });
    return {
      uid: uidLine(uid), no_uid: uid === null ? noUid : null,
      who: {
        title: "Choose a character", empty: found.kind === "none" || found.kind === "writing" ? noSaveSaid(found.kind, uid) : null,
        tiles: found.save ? madeAgents.filter(function (x) { return found.save.chars[x.id]; }).map(function (x) {
          return { id: x.id, pic: letterPic(x.name), sub: "M" + rowValue(uid, x.id, found.save, "mindscape"), locked: false, hover: null };
        }) : [],
      },
      engines: {
        title: "Choose a W-Engine" + (kind ? " for " + charName(a.who) : ""), empty: null,
        tiles: engines.map(function (e) { return { id: e.id, pic: e.pic, sub: e.id === own ? "Signature" : null, locked: false, hover: e.name }; }),
        chips: (kind ? [{ value: "own", label: kind, icon: null, on: !all }] : []).concat({ value: "all", label: "All", icon: null, on: all }),
        note: all && kind ? "Any character can wear any W-Engine, but its effect only works for its own specialty." : null,
      },
      sets: { four: setBoxes.four.title, two: setBoxes.two.title, tiles: setTiles(), empty: null },
    };
  }

  function setBoxOf(f, half) {
    const spec = setBoxes[half];
    const s = f[half] === null ? null : discSet(f[half]);
    const own = !s && f.own.slice(spec.from, spec.to).some(function (id) { return id !== null; });
    return {
      id: s ? s.id : null, pic: s ? s.pic : null, name: s ? s.name : own ? "Different sets" : "Choose a set", lines: [], pc: spec.pc, where: spec.where,
      two: s ? s.two : [], four: s && half === "four" ? s.four : [], off: false,
      hover: s ? "Click to choose another set" + bonusLines(s) : own ? "Click to choose one set for them" : "Click to choose a set",
    };
  }
  function plainBox(name, lines, hover, off) {
    return { id: null, pic: null, name: name, lines: lines, pc: null, where: null, two: [], four: [], hover: hover, off: !!off };
  }

  function loadoutForm(args) {
    const a = args === null ? {} : args;
    if (typeof a !== "object" || Array.isArray(a) || Object.keys(a).some(function (key) { return ["uid", "form", "acts"].indexOf(key) < 0; }) || typeof (a.uid || "") !== "string") throw notUnderstood();
    if (a.acts !== undefined && !Array.isArray(a.acts)) throw notUnderstood();
    const f = a.form === undefined || a.form === null ? newLoadout(loadoutOf(null)) : loadoutOf(a.form);
    if (world.installed === "none") throw refused("ZZZPSTools isn't set up yet.");
    const uid = uidNumber(a.uid || "");
    const found = uid === null ? { kind: "typed", save: null } : charSaveOf(uid);
    // Only a save that was read says they aren't in it: a slip in the UID box loses nothing.
    if (f.who !== null && found.save && !found.save.chars[f.who]) f.who = null;
    if (f.who === null) f.engine = null;
    (a.acts || []).forEach(function (act) { clickOn(f, uid, act); });

    const agent = f.who === null ? null : charAgent(f.who);
    const name = f.who === null ? null : charName(f.who);
    const entry = f.who !== null && found.save ? Object.assign({}, found.save.chars[f.who], { level: rowValue(uid, f.who, found.save, "level"), core_skill: rowValue(uid, f.who, found.save, "core_skill") }) : null;
    const engine = f.engine ? madeEngine(f.engine.id) || { name: "W-Engine " + f.engine.id, pic: letterPic("W-Engine") } : null;
    const put = putOf(f, uid);
    const over = overSaid(f);
    const again = "Click to choose another one";
    const theirs = "Click to choose someone else, or the same one again to put back what they have on." +
      (entry ? "\n\nFrom UID " + uid + "'s save, last saved " + savedWhen(found.save.at) + ". Kick saves it, so this catches up." : "");
    return {
      form: f,
      who: !agent ? plainBox("Choose a character", ["To see their stats, and to put gear on them"], "Click to choose a character", uid === null)
        : Object.assign(plainBox(name, [agent.attribute + " · " + agent.specialty].concat(entry ? "Level " + entry.level + " · Core Skill " + entry.core_skill : []), theirs), { id: f.who, pic: letterPic(name) }),
      engine: !agent ? plainBox("W-Engine", ["Choose a character first"], "Choose a character first.", true) : !engine ? plainBox("No W-Engine", ["Click to choose one"], "Click to choose a W-Engine")
        : Object.assign(plainBox(engine.name, [(signatures[f.who] === f.engine.id ? "Signature · " : "") + "Phase " + f.engine.phase, engineSaid(f.engine)], again), { id: f.engine.id, pic: engine.pic }),
      four: setBoxOf(f, "four"), two: setBoxOf(f, "two"),
      engine_rows: f.engine ? { level: engineRows[0], phase: engineRows[2], modification: "Modification " + (f.engine.star || starFor(f.engine.level)) } : null,
      no_engine: f.engine ? null : agent ? "Choose a W-Engine first." : "Choose a character to change their W-Engine.",
      mains: [4, 5, 6].map(function (n) { return { disc: n, label: "Disc " + n, options: [{ value: "", label: "(choose)" }].concat(mainOptions(n)) }; }),
      stats: subOptions, line_rolls: { min: 1, max: 6 },
      rolled: { title: "Rolls for the whole set", text: (f.standard ? addedOf(f) + " of 28 added · " : "") + totalOf(f) + " in total", part: Math.min(100, Math.floor(addedOf(f) * 100 / 28)), over: !!over },
      rolls: rollOrder.map(function (key) {
        const count = rollsOn(f, key);
        const most = mostOf(f, key);
        return { key: Number(key), label: statName(key), sum: count ? amountOf(key, rollGives[key] * count) : "", count: count, limit: most, low: most !== null && most < 14, over: most !== null && count > most, more: whyNotMore(f, key) };
      }),
      standard: {
        label: "TC standard", hover: "28 added rolls, 48 in total, and at most 14 on one substat, as on ZZZ Combat Analytics. Off, every line can have 6.",
        effective: { label: "Effective substats", options: [{ value: "3", label: "3 or more" }, { value: "2", label: "2" }] },
        plus: f.standard && f.effective === 2 ? {
          label: "+2 rolls on", hover: "Adds 2 to the most this substat can have, up to 14. It only helps one that is also a main stat.",
          options: [{ value: "", label: "(none)" }].concat(rollOrder.map(function (key) { return { value: key, label: statName(key) }; })),
        } : null,
        over: over,
      },
      sheet: !agent ? { title: "Stats with this gear", rows: [], note: "Choose a character to see their stats, as the game shows them.", wait: false }
        : !entry ? { title: name + "'s stats with this gear", rows: [], note: null, wait: true }
          : {
            title: name + "'s stats with this gear", rows: charWorld.noStats ? [] : madeSheet(f, entry), note: charWorld.noStats ? "This build's stats couldn't be read, so they can't be shown." : null, wait: false,
          },
      level: { key: "level", label: "Disc level, all six", kind: "step", min: 0, max: 15, start: 15 },
      put: { label: "Put on " + (name || "a character"), why: put.why, note: put.needs && (!put.why || put.allOn) ? noteOf(put.needs) : "" },
      all: { label: "Create all six", why: setWaits(f) || over },
      discs: f.discs.map(function (disc, i) {
        const set = setOf(f, i);
        const lines = {};
        const order = [];
        disc.subs.forEach(function (s) {
          const key = keyOf(s);
          if (!key) return;
          if (!(key in lines)) order.push(key);
          lines[key] = (lines[key] || 0) + s.rolls;
        });
        return {
          disc: i + 1, title: "Disc " + (i + 1), set: set === null ? "No set yet" : setNameOf(set), pic: set === null ? null : (discSet(set) || { pic: letterPic("Disc") }).pic,
          main: mainKey(disc, i + 1) ? statName(mainKey(disc, i + 1)) : "No main stat yet",
          mark: put.needs ? { spare: "From inventory", new: "New" }[put.needs[i]] || null : null,
          lines: order.map(function (key) { return { label: statName(key), count: lines[key] }; }), none: "No substats", why: sixWaits(f, i + 1),
          more: disc.subs.map(function (s) {
            if (!s.pick) return null;
            return s.rolls >= 6 ? "6 is the most on one line: with more, the game shows 0." : rollOrder.indexOf(keyOf(s)) >= 0 ? whyAtMost(f, keyOf(s)) : null;
          }),
        };
      }),
    };
  }

  // ---- Create, and Put on (loadoutactions.zig) ----

  // What stops Create all six part-way, or null: the Preview control's switches and servers.
  function stopsPartWay(uid) {
    if (world.servers === "stopped") return "The game server stopped answering.";
    if (lane.loggedOut) return "UID " + uid + " isn't logged in any more.";
    return lane.bagFull ? "UID " + uid + " already has as many as the server allows." : null;
  }

  // One disc, or all six one by one with a pause before disc 4, so a refusal can be switched on while
  // they're sent: it stops there, and the card says which discs exist.
  function loadoutCreate(args) {
    if (!args || typeof args !== "object" || Array.isArray(args) || Object.keys(args).length !== 3 || !("form" in args)) throw notUnderstood();
    const which = args.which;
    if (!Number.isInteger(which) || which < 0 || which > 6) throw notUnderstood();
    const f = loadoutOf(args.form);
    const uid = changeUid(args);
    const loggedOut = lane.loggedOut;
    const bagFull = lane.bagFull;
    return startChange("loadout", async function (say) {
      const why = which ? sixWaits(f, which) : setWaits(f) || overSaid(f);
      if (why) return say("warning", why);
      if (!serversAnswer(say) || (loggedOut && !loggedIn(say, uid)) || (bagFull && !roomFor(say, uid))) return undefined;
      const made = function (i) { gearOf(uid).bag.push(discMark(i + 1, { set: setOf(f, i), level: f.level, disc: f.discs[i] })); };
      if (which) {
        made(which - 1);
        return say("success", "Created disc " + which + " for UID " + uid + ".");
      }
      [0, 1, 2].forEach(made);
      await wait(3000);
      const reason = stopsPartWay(uid);
      if (reason) return say("warning", "Discs 1 to 3 were created for UID " + uid + ", but discs 4 to 6 weren't: use Create on each of those, so none is added twice. " + reason);
      [3, 4, 5].forEach(made);
      return say("success", "Created all six discs for UID " + uid + ".");
    });
  }

  function loadoutPutOn(args) {
    if (!args || typeof args !== "object" || Array.isArray(args) || Object.keys(args).length !== 2 || !("form" in args)) throw notUnderstood();
    const f = loadoutOf(args.form);
    const uid = changeUid(args);
    return startChange("loadout", async function (say) {
      const put = putOf(f, uid);
      if (put.why) return say("warning", put.why);
      if (!serversAnswer(say)) return undefined;
      const all = gearOf(uid);
      const name = charName(f.who);
      const inSave = lane.loggedOut || lane.oldServer;
      if (inSave) {
        say("info", lane.loggedOut ? "UID " + uid + " isn't logged in, so it goes into the save file." : "This server version can't put gear on while you play, so it goes into the save file. That kicks you from the game.");
        await wait(1200);
      }
      if (countNeeds(put.needs, "new") && !roomFor(say, uid)) return undefined;
      // What comes off goes into the bag, and what was spare comes out of it.
      const on = all.on[f.who];
      const swap = function (now, wanted, need) {
        if (need === null || need === "on") return;
        if (now !== null) all.bag.push(now);
        if (need === "spare") all.bag.splice(all.bag.indexOf(wanted), 1);
      };
      six.forEach(function (i) {
        const wanted = { set: setOf(f, i), level: f.level, disc: copyOf(f.discs[i]) };
        swap(discMark(i + 1, on.discs[i]), discMark(i + 1, wanted), put.needs[i]);
        on.discs[i] = wanted;
      });
      swap(engineMark(on.engine), engineMark(f.engine), put.needs[6]);
      if (f.engine) on.engine = copyOf(f.engine);
      const counts = [["new", "new"], ["spare", "from the inventory"], ["on", "unchanged"]].map(function (w) {
        const n = countNeeds(put.needs, w[0]);
        return n ? n + " " + w[1] : "";
      }).filter(Boolean).join(", ");
      if (!inSave) return say("success", name + " has it on now: " + counts + ".");
      const d = new Date();
      const backup = "USD_" + uid + "-" + d.getFullYear() + "-" + pad2(d.getMonth() + 1) + "-" + pad2(d.getDate()) + "_" + pad2(d.getHours()) + "-" + pad2(d.getMinutes()) + "-" + pad2(d.getSeconds()) + ".bin";
      return say("success", name + " has it on in UID " + uid + "'s save: " + counts + ". Log in to see it. The save before this is in backups\\" + backup + ".");
    });
  }

  // ---- The Shiyu Defense / Deadly Assault screen, made up (src/rotations.zig, src/gui/rotationsscreen.zig and
  // rotationcard.zig) ----
  // The rules are the engine's, over made-up rotations, bosses and buffs. The build's zones, newest first:
  // one that's coming, one tested and one live, each with a hard mode; 990541 only as a copy; one without
  // details yet, some that ended, and one the made-up sites don't list. Trials 2 holds a copy, and Trials 3
  // and Critical Node 3 an ID left over from an older build.

  const rotWorld = { saved: "saved", refuses: false }; // `saved`: CALENDAR.bin is "saved" | "not_yet" | "unreadable"

  // [rmctl's name, its number, the name]
  const rotEntries = [
    ["boss_challenge_trial_1", 9, "Deadly Assault Trials 1"], ["boss_challenge_trial_2", 10, "Deadly Assault Trials 2"],
    ["boss_challenge_trial_3", 11, "Deadly Assault Trials 3"], ["boss_challenge_adversity_1", 16, "Deadly Assault Adversity 1"],
    ["hadal_zone_scheduled_1", 1, "Shiyu Defense: Critical Node 1"], ["hadal_zone_scheduled_2", 13, "Shiyu Defense: Critical Node 2"],
    ["hadal_zone_scheduled_3", 14, "Shiyu Defense: Critical Node 3"], ["hadal_zone_stable", 2, "Shiyu Defense: Stable Node"],
    ["hadal_zone_ambush", 3, "Shiyu Defense: Ambush Node"], ["hadal_zone_defensive", 4, "Shiyu Defense: Disputed Node"],
  ].map(function (e) {
    return {
      entrance: e[0], number: e[1], name: e[2], short: e[2].replace(/^(Deadly Assault |Shiyu Defense: )/, ""),
      kind: e[0].indexOf("boss_challenge") === 0 ? "deadly_assault" : "shiyu", hard: /^boss_challenge_(adversity|hard)/.test(e[0]),
    };
  });

  // The build's table, lowest ID first: [zone, the entries it's under, its layers' own names].
  const rotZones = [
    [96001, [2], ["96001_LayerName1"]], [97001, [9], ["OfficialName_Monster_GravelDuchess", "OfficialName_Monster_TinHusk"]],
    [98030, [1], ["98030_LayerName1"]], [98036, [1], []], [98037, [1, 13], []], [98064, [1], []], [98065, [1], []], [98066, [1], []], [98067, [1], []],
    [99050, [9], []], [99051, [9], []], [99052, [9], ["OfficialName_Monster_KilnWarden", "OfficialName_Monster_MarshCantor", "OfficialName_Monster_PaperColossus"]],
    [980671, [13], []], [990502, [16], []], [990551, [9], []], [990552, [16], []], [990561, [9], []], [990562, [16], []], [990571, [9], []], [990572, [16], []],
    [9905411, [9], []], [9905421, [16], []], [9905612, [10], []],
  ].map(function (z) { return { id: z[0], entries: z[1], names: z[2] }; });

  function attributePic(color) {
    return "data:image/svg+xml," + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><path d="M8 1l6 7-6 7-6-7z" fill="' + color + '"/></svg>');
  }
  // Wind's picture isn't kept yet.
  const attributePics = { Physical: attributePic("#e0b040"), Fire: attributePic(ember), Ice: attributePic(tide), Electric: attributePic("#5a8cff"), Ether: attributePic("#d060c0") };

  // [name, its picture's number (null: none kept), weak, resists]
  const foes = {
    duchess: ["Gravel Duchess", 1, ["Fire", "Ice"], ["Ether"]], cantor: ["The Marsh Cantor of Low Water", 2, ["Electric", "Wind"], ["Ice"]],
    heron: ["Clockwork Heron", 4, ["Fire"], ["Physical", "Wind"]], postmaster: ["Ashen Postmaster", null, ["Ice", "Ether"], ["Fire"]],
    warden: ["Kiln Warden", 5, ["Ice"], []], ferryman: ["Wrong-Way Ferryman - Second Crossing", 6, [], []],
    colossus: ["Paper Colossus", null, ["Physical", "Fire", "Electric"], ["Ether"]], unnamed: [null, 8, ["Fire"], []],
    rat: ["Tin Rat", 9, ["Fire"], []], thief: ["Lamp Thief", null, ["Ether"], []], sentry: ["Bent Sentry - Left Handed", 10, ["Ice"], []], imp: ["Puddle Imp", null, ["Electric"], []],
  };
  // Deadly Assault: HP at its last level, in total and its levels, DEF and stun; 0 when the sites have none.
  function foe(key, level, hp, total, levels, def, stun) {
    const f = foes[key];
    return { name: f[0], shape: f[1], weak: f[2], resists: f[3], level: level, hp: hp, hp_total: total || hp, hp_levels: levels || 0, def: def || 0, stun: stun || 0 };
  }

  const zoneBuffs = {
    lamps: [null, ["· Kind to anyone of the ", ["Stun", ember], " specialty.\n· A lit lamp deals ", ["40% more Daze", moss], " to the boss, and goes out after 12 s."]],
    tide: ["Low water", ["· The boss takes ", ["25% more Ice DMG", tide], " while it wades. An enemy with ", ["Glow", glow], " wades twice as long, and climbs out when its ", ["shell", white],
      " breaks.\n· Breaking the shell within 60 s gives ", ["1,730 made-up points", white], ", four times at most."]],
    crowd: [null, ["· Whoever waves at the crowd gets Crit DMG +", ["35%", white], " until the clapping ends."]],
    empty: [null, []],
  };
  const pickBuffs = {
    ember: ["Warm hands", [["Fire DMG", ember], " +", ["20%", white], ". After a dodge, another ", ["10%", white], " for 8 s."]],
    tide: ["Cold feet", [["Ice DMG", tide], " +", ["20%", white], ", and an enemy with ", ["Glow", glow], " is slowed."]],
    moss: ["Green thumb", ["Every third hit heals the one who struck it, a little."]],
    long: ["A very patient audience", ["Standing still for 3 s raises the squad's ATK by ", ["35%", white], " until somebody moves. The squad counts as one, so who moves doesn't matter, and the count starts again when the boss is stunned."]],
  };
  function madeBuffs(all, keys) {
    return keys.map(function (key) { return { title: all[key][0], text: bonusOf(all[key][1]) }; });
  }

  function trialStage(boss, buffs, title) { return { title: title || null, boss: boss, buffs: madeBuffs(zoneBuffs, buffs) }; }
  function trialMode(id, hard, stages, picks, ranks) { return { id: id, hard: hard, stages: stages, picks: madeBuffs(pickBuffs, picks), ranks: ranks || [0, 0, 0] }; }
  function floorSide(enemies, buffs) { return { enemies: enemies, buffs: madeBuffs(zoneBuffs, buffs) }; }
  const threePicks = ["ember", "tide", "long"];
  const normalRanks = [18500, 12200, 5300];
  const hardRanks = [27400, 18800, 9100];

  // What the made-up sites list, with each one's details once they're kept. Its dates, as days from today, put
  // it before, in or after them. They run for 11 or 51 days, which no real one does.
  function listed(kind, from, until, live, details) {
    const dated = from !== null;
    return { kind: kind, name: kind === "shiyu" ? "Node" : "Trial", begin: dated ? dayOf(-from) + " 04:00:00" : null, end: dated ? dayOf(-until) + " 03:59:59" : null, live: live, details: details };
  }
  const rotListed = {
    990571: listed("deadly_assault", 9, 20, false, { modes: [
      trialMode(990572, true, [trialStage(foe("heron", 73, 99540167, 128401765, 17, 1604, 95004), ["lamps", "crowd"])], ["ember", "moss"], hardRanks),
      trialMode(990571, false, [trialStage(foe("duchess", 64, 35903671, 973746709, 13, 903, 32533), ["tide"]), trialStage(foe("ferryman", 64, 22325511, 224832431, 13, 689, 0), ["lamps", "empty"]), trialStage(foe("warden", 64, 5925177, 5925177, 1, 0, 0), [])], threePicks, normalRanks),
    ] }),
    990561: listed("deadly_assault", -20, 31, false, { modes: [
      trialMode(990562, true, [trialStage(foe("colossus", 73, 25196218, 555256108, 17, 7342, 14578), ["tide", "crowd"])], threePicks, hardRanks),
      trialMode(990561, false, [trialStage(foe("cantor", 64, 7742084, 273835398, 13, 511, 99344), ["lamps", "tide"]), trialStage(foe("heron", 64, 12135235, 808773519, 13, 143, 83323), ["crowd"]), trialStage(foe("postmaster", 64, 36423550, 360555197, 13, 272, 80021), ["tide"])], threePicks, normalRanks),
    ] }),
    990551: listed("deadly_assault", -3, 8, true, { modes: [
      trialMode(990552, true, [trialStage(foe("ferryman", 73, 66562581, 320696193, 17, 8242, 13568), ["lamps"])], threePicks, hardRanks),
      trialMode(990551, false, [trialStage(foe("warden", 64, 1288612, 157679447, 13, 399, 87465), ["crowd"]), trialStage(foe("unnamed", 64, 46791897, 623532976, 13, 852, 25159), ["tide"]), trialStage(foe("colossus", 64, 44951294, 946192330, 13, 656, 84271), ["lamps"])], threePicks, normalRanks),
    ] }),
    990541: listed("deadly_assault", -16, -5, true, { modes: [
      trialMode(990542, true, [trialStage(foe("duchess", 73, 24099368, 327620555, 17, 4016, 56449), ["crowd"])], threePicks, hardRanks),
      trialMode(990541, false, [trialStage(foe("postmaster", 64, 5932606, 564699286, 13, 419, 64638), ["lamps"]), trialStage(foe("duchess", 64, 92812318, 339577866, 13, 502, 68065), ["tide"]), trialStage(foe("cantor", 64, 88644257, 334395927, 13, 548, 74701), ["crowd"])], threePicks, normalRanks),
    ] }),
    99052: listed("deadly_assault", -29, -18, true, null),
    99051: listed("deadly_assault", -42, -31, true, { modes: [
      trialMode(99051, false, [trialStage(foe("heron", 64, 5389146), ["crowd"]), trialStage(foe("warden", 64, 3446665), ["lamps"]), trialStage(foe("ferryman", 0, 0), [])], ["moss"]),
    ] }),
    99050: listed("deadly_assault", -55, -44, true, { modes: [
      trialMode(990502, true, [trialStage(foe("cantor", 73, 12863733, 615856639, 17, 5313, 85286), ["tide"])], [], hardRanks),
      trialMode(99050, false, [trialStage(foe("colossus", 64, 3352021, 332725404, 13, 640, 39086), ["lamps"]), trialStage(foe("heron", 64, 8670148, 612308303, 13, 245, 16136), [], "The Heron's Rehearsal"), trialStage(foe("duchess", 64, 6835187, 541303272, 13, 907, 83926), ["crowd"])], threePicks, normalRanks),
    ] }),
    98067: listed("shiyu", -20, 31, false, { floor: { number: 5, shared: madeBuffs(zoneBuffs, ["crowd", "tide"]), sides: [
      floorSide([foe("duchess", 64, 48923155), foe("rat", 64, 25578514), foe("thief", 64, 5792030)], ["lamps"]), floorSide([foe("postmaster", 64, 32140577), foe("sentry", 64, 55962232), foe("imp", 64, 9994447)], ["tide"]),
      floorSide([foe("cantor", 64, 90072125), foe("thief", 64, 3677465), foe("sentry", 64, 2929671), foe("rat", 64, 0)], ["crowd"]),
    ] } }),
    98066: listed("shiyu", 9, 20, false, { floor: { number: 5, shared: [], sides: [
      floorSide([foe("colossus", 64, 31433056), foe("imp", 64, 86834494)], ["tide"]), floorSide([foe("unnamed", 64, 99176300)], ["lamps"]), floorSide([foe("heron", 64, 86963948), foe("rat", 64, 9353177)], ["crowd"]),
    ] } }),
    98065: listed("shiyu", -3, 8, true, { floor: { number: 5, shared: madeBuffs(zoneBuffs, ["crowd"]), sides: [
      floorSide([foe("warden", 64, 69671507), foe("sentry", 64, 62763765)], ["lamps"]), floorSide([foe("ferryman", 64, 41171542)], ["tide"]), floorSide([foe("duchess", 64, 61882758)], ["crowd"]),
    ] } }),
    98064: listed("shiyu", -16, -5, true, { floor: { number: 5, shared: [], sides: [floorSide([foe("cantor", 64, 22090146)], ["tide"]), floorSide([], ["lamps"]), floorSide([foe("postmaster", 64, 83619347), foe("thief", 64, 875972)], [])] } }),
    98037: listed("shiyu", -341, -330, true, { floor: { number: 7, shared: madeBuffs(zoneBuffs, ["tide", "lamps"]), sides: [floorSide([foe("heron", 52, 27757594), foe("rat", 52, 5856739), foe("imp", 52, 280565)], []), floorSide([foe("colossus", 52, 53935853)], [])] } }),
    98036: listed("shiyu", -354, -343, true, { floor: { number: 7, shared: madeBuffs(zoneBuffs, ["crowd"]), sides: [floorSide([foe("duchess", 52, 12489734)], []), floorSide([foe("warden", 52, 63415519), foe("sentry", 52, 9518996)], [])] } }),
    98030: listed("shiyu", null, null, true, null),
    // Only the sites have it.
    98042: listed("shiyu", -40, -26, true, { floor: { number: 7, shared: madeBuffs(zoneBuffs, ["crowd"]), sides: [floorSide([foe("warden", 52, 63415519), foe("imp", 52, 9518996)], []), floorSide([foe("heron", 52, 12489734)], [])] } }),
  };

  // What the server's file has for each entry's number, and what was sent to the servers running now.
  const calendar = { 9: 99051, 10: 9905612, 11: 9905711, 16: 990552, 1: 98037, 13: 98065, 14: 980611, 2: 96001, 3: 98036 };
  let rotSent = {};
  // A clean stop writes the file.
  function rotationsStop() {
    if (!Object.keys(rotSent).length) return;
    Object.assign(calendar, rotSent);
    rotSent = {};
    rotWorld.saved = "saved";
  }

  // rotations.match and rotationOf: the rotation itself, a copy of it (the ID without its last digit), a hard
  // mode by its own ID, a copy of one, or nothing the sites know.
  function rotMatch(zone) {
    const modeIn = function (id) {
      return Object.keys(rotListed).map(Number).find(function (r) {
        const d = rotListed[r].details;
        return !!d && !!d.modes && d.modes.some(function (m) { return m.id === id; });
      });
    };
    const of = Math.floor(zone / 10);
    if (rotListed[zone]) return { rotation: zone, mode: null };
    if (rotListed[of]) return { rotation: of, mode: null };
    if (modeIn(zone)) return { rotation: modeIn(zone), mode: zone };
    if (modeIn(of)) return { rotation: modeIn(of), mode: of };
    return { rotation: null, mode: null };
  }
  function rotationOf(zone) {
    const m = rotMatch(zone);
    return m.mode || m.rotation || zone;
  }
  function inTable(zone) { return rotZones.some(function (z) { return z.id === zone; }); }

  // rotations.idFor: the zone Use sends for `target` in the entry.
  function zoneFor(target, number) {
    const under = function (z) { return z.entries.indexOf(number) >= 0; };
    if (rotZones.some(function (z) { return z.id === target && under(z); })) return target;
    const same = rotZones.filter(function (z) { return rotationOf(z.id) === target; });
    const own = same.filter(under)[0];
    if (own) return own.id;
    return inTable(target) || !same.length ? target : same[0].id;
  }

  // What each entry holds: the file, under what was sent to the servers running now. 0: none, or not known.
  function rotHolds() {
    return rotEntries.map(function (e) {
      const zone = rotSent[e.number] || (rotWorld.saved === "saved" && calendar[e.number]) || 0;
      return { entry: e, zone: zone, in_table: inTable(zone) };
    });
  }

  // rotations.sameRotation: "here", another entry's name, or null. A left-over ID doesn't count.
  function whoHas(holds, number, target) {
    const same = holds.filter(function (h) { return h.in_table && rotationOf(h.zone) === target; });
    if (same.some(function (h) { return h.entry.number === number; })) return { here: true, other: null };
    return { here: false, other: same.length ? same[0].entry.short : null };
  }
  function sameWarning(other, here) {
    return other + " already uses this rotation. The game only shows a rotation once, so " + here + " may stay empty until that changes.";
  }

  // rotations.rows: the tab's rows from the table, by the IDs' digits, newest first.
  function rotRows(kind) {
    const rows = {};
    rotZones.forEach(function (z) {
      const m = rotMatch(z.id);
      const id = m.rotation || z.id;
      const entry = rotEntries.find(function (e) { return z.entries.indexOf(e.number) >= 0; });
      if ((m.rotation ? rotListed[id].kind : entry.kind) !== kind) return;
      const hard = m.rotation ? !!m.mode && rotListed[id].details.modes.some(function (d) { return d.id === m.mode && d.hard; }) : entry.hard;
      const r = rows[id] = rows[id] || { id: id, rotation: rotListed[id] || null, normal: null, hard: null, names: [] };
      const which = hard ? "hard" : "normal";
      if (r[which] !== null) return;
      if (!hard || r.normal === null) r.names = z.names;
      r[which] = rotationOf(z.id);
    });
    Object.keys(rotListed).forEach(function (id) {
      if (!rows[id] && rotListed[id].kind === kind) rows[id] = { id: Number(id), rotation: rotListed[id], normal: null, hard: null, names: [], absent: true };
    });
    return Object.keys(rows).sort().reverse().map(function (id) { return rows[id]; });
  }

  function rotStatus(r) {
    if (!r || !r.begin || !r.end) return null;
    const d = new Date();
    const now = dayOf(0) + " " + pad2(d.getHours()) + ":" + pad2(d.getMinutes()) + ":" + pad2(d.getSeconds());
    if (now < r.begin) return { kind: "soon", text: "Upcoming" };
    if (now > r.end) return { kind: "done", text: "Ended" };
    return r.live ? { kind: "live", text: "Active (live)" } : { kind: "testing", text: "Active (test)" };
  }

  // rotations.bossName: "OfficialName_Monster_KilnWarden" is "Kiln Warden".
  function layerBoss(layer) {
    const m = /^OfficialName_Monster_(.+)$/.exec(layer || "");
    return m ? m[1].replace(/([a-z0-9])(?=[A-Z])/g, "$1 ") : null;
  }

  // ---- What's inside a row (rotationcard.zig) ----

  // The search, as the engine looks for it: anywhere in a name, any case.
  function hits(q, name) { return q !== "" && name.toLowerCase().indexOf(q.toLowerCase()) >= 0; }
  function foeName(boss, title, layer) { return boss.name || title || layerBoss(layer) || "Unknown boss"; }
  function foePic(boss, name) { return boss.shape === null ? letterPic(name) : shapePic(name, boss.shape); }
  function attributesOut(names) { return names.map(function (name) { return { name: name, icon: attributePics[name] || null }; }); }
  function buffsOut(list) { return list.filter(function (b) { return b.title !== null || b.text.length; }); }
  function blockOf(title, boxed, list) { return buffsOut(list).length ? [{ title: title, boxed: boxed, buffs: buffsOut(list) }] : []; }

  function foeCard(q, e, name, more) {
    const levels = e.hp_levels;
    const hp = [];
    if (e.hp) hp.push({ label: "HP", value: grouped(e.hp), after: levels ? "at its last level" : null });
    if (levels && e.hp_total) hp.push({ label: "HP in total", value: grouped(e.hp_total), after: null });
    return Object.assign({
      side: null, pic: foePic(e, name), hit: hits(q, name),
      facts: !e.level ? "" : "Lv. " + e.level + (levels ? " · " + levels + " HP level" + (levels === 1 ? "" : "s") : ""),
      weak: attributesOut(e.weak), resists: attributesOut(e.resists), hp: hp, stats: null, buffs_title: "", buffs: [], others_title: "", others: [],
    }, more);
  }

  function trialParts(q, modes, layers) {
    const normal = modes.filter(function (m) { return !m.hard; });
    const part = function (m, names, picks) {
      return {
        title: m.hard ? "Hard mode" : null,
        ranks: m.ranks.some(Boolean) ? "Ranks: " + ["S", "A", "B"].map(function (r, i) { return r + " " + grouped(m.ranks[i]); }).join(" · ") : null,
        cards: m.stages.map(function (s, i) {
          const stats = [s.boss.def ? "DEF " + grouped(s.boss.def) : "", s.boss.stun ? "Stun " + grouped(s.boss.stun) : ""].filter(Boolean).join(" · ");
          return foeCard(q, s.boss, foeName(s.boss, s.title, names[i]), { stats: stats || null, buffs_title: "Zone buffs", buffs: buffsOut(s.buffs) });
        }),
        blocks: picks ? blockOf("Buffs you can pick", true, m.picks) : [],
      };
    };
    // A hard mode's picks show when they aren't the normal mode's.
    return normal.map(function (m) { return part(m, layers, true); }).concat(modes.filter(function (m) { return m.hard; }).map(function (m) {
      return part(m, normal.length ? [] : layers, !normal.length || JSON.stringify(m.picks) !== JSON.stringify(normal[0].picks));
    }));
  }

  // A side with no enemies is left out, and the others keep their numbers.
  function floorParts(q, floor) {
    const cards = [];
    floor.sides.forEach(function (s, i) {
      if (!s.enemies.length) return;
      cards.push(foeCard(q, s.enemies[0], foeName(s.enemies[0]), {
        side: "Side " + (i + 1), buffs_title: "Stage buff for this side", buffs: buffsOut(s.buffs), others_title: "Also on this side",
        others: s.enemies.slice(1).map(function (e) {
          const name = foeName(e);
          return { pic: foePic(e, name), hp: e.hp ? grouped(e.hp) : null, hit: hits(q, name) };
        }),
      }));
    });
    return [{ title: "Floor " + floor.number, ranks: null, cards: cards, blocks: blockOf("On every side", false, floor.shared) }];
  }

  // ---- The view and Use (rotationsscreen.zig) ----

  const rotTabs = [
    { value: "deadly_assault", label: "Deadly Assault", search: { label: "Search for a boss", hint: "Boss name" }, none: "No rotation here has that boss." },
    { value: "shiyu", label: "Shiyu Defense", search: { label: "Search for an enemy", hint: "Enemy name" }, none: "No rotation here has that enemy." },
  ];
  const rotShow = [["all", "All"], ["active", "Active"], ["soon", "Upcoming"], ["done", "Ended"]];
  const rotNotes = {
    saved: "What the server has saved, with what you've changed here since it started.",
    not_yet: "The server saves these when it stops cleanly, so they show after the first clean stop.",
    unreadable: "The server's saved rotations couldn't be read, so only what you change here shows.",
  };
  const leftOver = "This build doesn't have this ID. It's left over from an older build, so the game may show nothing for this entry. Use another rotation for it.";
  function useNote() { return "This is for everyone on the server. " + (isKaysan() ? "It shows in the game straight away." : "It isn't in the game until you log out and in again, and Kick does the logging out.") + " The server keeps it when it stops cleanly: with Stop servers, or when you close the game or this window. It's lost if the servers crash."; }

  function isId(v) { return Number.isInteger(v) && v >= 0 && v <= 4294967295; }
  function trimSpaces(text) { return text.replace(/^ +| +$/g, ""); }

  function rotationsArgs(args) {
    const want = { uid: "", tab: "deadly_assault", q: "", status: "all", open: [] };
    if (args !== null && (typeof args !== "object" || Array.isArray(args))) throw notUnderstood();
    Object.keys(args || {}).forEach(function (key) {
      if (!(key in want)) throw notUnderstood();
      want[key] = args[key];
    });
    const one = function (list, v) { return list.some(function (x) { return x === v; }); };
    if (typeof want.uid !== "string" || typeof want.q !== "string" || !one(rotTabs.map(function (t) { return t.value; }), want.tab) ||
      !one(rotShow.map(function (s) { return s[0]; }), want.status) || !Array.isArray(want.open) || !want.open.every(isId)) throw notUnderstood();
    if (world.installed === "none") throw refused("ZZZPSTools isn't set up yet.");
    return want;
  }

  function rotationsView(args) {
    const want = rotationsArgs(args);
    const tab = rotTabs.filter(function (t) { return t.value === want.tab; })[0];
    const holds = rotHolds();
    const mine = holds.filter(function (h) { return h.entry.kind === want.tab; });
    const entries = mine.map(function (h) { return h.entry; });
    const q = trimSpaces(want.q);
    const rows = rotRows(want.tab).map(function (r) { return rotRowOut(want, q, tab, entries, holds, r); }).filter(Boolean);
    if (q && rows.length) rows[0].latest = true;
    return {
      uid: uidLine(uidNumber(want.uid)), tab: want.tab, title: tab.label,
      tabs: rotTabs.map(function (t) { return { value: t.value, label: t.label, on: t === tab }; }),
      search: tab.search,
      statuses: rotShow.map(function (s) { return { value: s[0], label: s[1], icon: null, on: s[0] === want.status }; }),
      set: {
        rows: mine.map(function (h) {
          const old = h.zone !== 0 && !h.in_table;
          const id = old ? h.zone : rotationOf(h.zone);
          return {
            entrance: h.entry.entrance, name: h.entry.short, id: h.zone ? String(id) : "—", old: old,
            hover: old ? leftOver : h.zone && id !== h.zone ? "The server's own ID for it is " + h.zone + "." : null,
          };
        }),
        note: rotNotes[rotWorld.saved],
      },
      by_id: { entries: entries.map(function (e) { return { value: e.entrance, label: e.short }; }), note: "For one that isn't listed. The server says if it won't take it." },
      rows: rows,
      empty: rows.length ? null : q && want.status === "all" ? tab.none : "No rotation here matches.",
    };
  }

  // Null when Show or the search leaves it out.
  function rotRowOut(want, q, tab, entries, holds, r) {
    const status = rotStatus(r.rotation);
    const shown = { live: "active", testing: "active", soon: "soon", done: "done" };
    if (want.status !== "all" && (!status || shown[status.kind] !== want.status)) return null;
    const details = r.rotation ? r.rotation.details : null;
    const serverNames = details ? [] : r.names.map(layerBoss).filter(Boolean);
    const modes = details && details.modes ? details.modes : [];
    const normal = modes.filter(function (m) { return !m.hard; })[0] || null;
    const hard = modes.filter(function (m) { return m.hard; })[0] || null;
    // The server's names are the normal mode's, else the hard one's: of the zone they came from.
    const layers = (r.normal !== null) === !!normal ? r.names : [];
    const inside = !details ? [] : details.floor ? floorParts(q, details.floor) : trialParts(q, modes, layers);
    const found = inside.some(function (p) {
      return p.cards.some(function (c) { return c.hit || c.others.some(function (o) { return o.hit; }); });
    }) || serverNames.some(function (name) { return hits(q, name); });
    if (q && !found) return null;

    const boss = function (e, name) { return { pic: foePic(e, name), hit: hits(q, name), weak: attributesOut(e.weak) }; };
    let bosses = serverNames.map(function (name) { return boss({ shape: null, weak: [] }, name); });
    if (details && details.floor) {
      bosses = details.floor.sides.filter(function (s) { return s.enemies.length; }).map(function (s) { return boss(s.enemies[0], foeName(s.enemies[0])); });
    } else if (normal) bosses = normal.stages.map(function (s, i) { return boss(s.boss, foeName(s.boss, s.title, layers[i])); });
    let hardBoss = null;
    if (hard && hard.stages.length) {
      const s = hard.stages[0];
      const name = foeName(s.boss, s.title, normal ? null : layers[0]);
      hardBoss = { pic: Object.assign(foePic(s.boss, name), { name: "Hard mode: " + name }), hit: hits(q, name) };
    }
    const users = entries.filter(function (e) {
      return [r.normal, r.hard].some(function (target) { return target !== null && whoHas(holds, e.number, target).here; });
    });
    const use = function (target, forHard, label, button) {
      const list = target === null ? [] : entries.filter(function (e) { return e.hard === forHard; }).map(function (e) {
        const same = whoHas(holds, e.number, target);
        return { value: e.entrance, label: e.short, here: same.here, warning: same.other ? sameWarning(same.other, e.short) : null };
      });
      return list.length ? [{ target: target, label: label, button: button, already: "Already in use here", entries: list }] : [];
    };
    return {
      id: r.id, name: r.rotation ? r.rotation.name : tab.label, latest: false, status: status,
      dates: status ? r.rotation.begin.slice(0, 10) + " ~ " + r.rotation.end.slice(5, 10) : null,
      in_use: users.length ? "In use: " + users.map(function (e) { return e.short; }).join(", ") : null,
      absent: r.absent ? "Not in this game version" : null,
      bosses: bosses.slice(0, 3), hard: hardBoss,
      note: details ? null : serverNames.length ? "No details for this one yet, so these names come from the server." : "No details for this one yet.",
      open: want.open.indexOf(r.id) < 0 ? null : {
        uses: use(r.normal, false, "Use for", "Use this rotation").concat(use(r.hard, true, "Hard mode for", "Use hard mode")), note: r.absent ? "The server doesn't have this rotation, so you can look at it but not use it." : useNote(), parts: inside,
      },
    };
  }

  // Use, from a row (`id`: the use's target) or the ID box (`text`).
  function rotationsUse(args, typed) {
    if (!args || typeof args !== "object" || Array.isArray(args) || Object.keys(args).length !== 2 || typeof args.entrance !== "string") throw notUnderstood();
    let id = args.id;
    if (typed) {
      if (typeof args.text !== "string") throw notUnderstood();
      const text = trimSpaces(args.text);
      id = /^\d+$/.test(text) ? Number(text) : null;
      if (!isId(id)) throw refused("Type the rotation ID as a number.");
    } else if (!isId(id)) throw notUnderstood();
    return startChange("rotations", function (say) {
      const entry = rotEntries.filter(function (e) { return e.entrance === args.entrance; })[0];
      const offered = entry && rotRows(entry.kind).some(function (r) { return (entry.hard ? r.hard : r.normal) === id; });
      if (!entry || (!typed && !offered)) throw { name: "NotUnderstood" };
      const zone = typed && inTable(id) ? id : zoneFor(id, entry.number);
      const before = rotHolds();
      if (!serversAnswer(say)) return undefined;
      if (rotWorld.refuses || !inTable(zone)) return say("warning", "The server rejected this value, so nothing was changed.");
      const rotation = rotationOf(zone);
      rotSent[entry.number] = zone;
      say("success", entry.name + " now uses " + rotation + ". The game shows it " + (isKaysan() ? "straight away" : "after logging in again") + ", and the server keeps it when it stops cleanly.");
      const same = whoHas(before, entry.number, rotation);
      if (same.other) say("info", sameWarning(same.other, entry.short));
      return undefined;
    });
  }

  // ---- The Character screen, made up (src/gui/characterscreen.zig and characteractions.zig) ----
  // A dozen made-up agents, all letter tiles, and made-up saves: UID 666's lacks Wren, UID 668's
  // lacks Wren and Orrin, and UID 667 has none yet. The engine's rules (characterscreen.zig) are
  // the real ones; this applies them the simple way, as a fake engine may.

  const madeAgents = [
    { id: 1811, name: "Quill", attribute: "Ether", specialty: "Anomaly", rarity: "S", potential: 2 },
    { id: 1791, name: "Wren", attribute: "Wind", specialty: "Rupture", rarity: "S" },
    { id: 1771, name: "Orrin", attribute: "Ice", specialty: "Defense", rarity: "A" },
    { id: 1751, name: "Marlow", attribute: "Fire", specialty: "Attack", rarity: "S", skins: [[3175101, "Marlow"], [3175102, "Harbour Coat"]] },
    { id: 1731, name: "Linnet", attribute: "Electric", specialty: "Support", rarity: "A" },
    { id: 1711, name: "Hollis", attribute: "Physical", specialty: "Stun", rarity: "A" },
    { id: 1691, name: "Ivo", attribute: "Ether", specialty: "Armorer", rarity: "S" },
    { id: 1671, name: "Juniper", attribute: "Ice", specialty: "Attack", rarity: "S", potential: 2 },
    { id: 1651, name: "Kit", attribute: "Electric", specialty: "Stun", rarity: "A" },
    { id: 1631, name: "Delphine", attribute: "Fire", specialty: "Anomaly", rarity: "S", potential: 3 },
    { id: 1611, name: "Bramble", attribute: "Physical", specialty: "Defense", rarity: "A" },
    { id: 1591, name: "Ashby", attribute: "Wind", specialty: "Support", rarity: "S" },
  ];
  const madeSets = ["Velvet Arc", "Grey Harbour", "Tin Comet", "Paper Tide"];
  const madeWeapons = ["Copper Lantern", "Quiet Furnace", "Glass Orchard", "Lamplighter's Hook"];
  const madeSubs = ["Crit Rate", "Crit DMG", "ATK%", "PEN", "Anomaly Proficiency", "HP%", "DEF%", "Flat ATK"];
  const madeMains = [["Crit Rate", "Ether DMG", "ATK%"], ["Crit DMG", "Fire DMG", "PEN Ratio"], ["Anomaly Proficiency", "Ice DMG", "Anomaly Mastery"], ["HP%", "HP%", "Energy Regen%"]];
  // The Change rows (characterscreen.rows): key, label, kind, min, max, and whether it's a skill level.
  const charRows = [
    ["mindscape", "Mindscape", "seg", 0, 6, false], ["level", "Level", "step", 1, 60, false], ["rank", "Rank (promotion)", "seg", 1, 6, false],
    ["core_skill", "Core Skill", "step", 1, 7, true], ["basic_attack", "Basic Attack", "step", 1, 12, true], ["dodge", "Dodge", "step", 1, 12, true],
    ["assist", "Assist", "step", 1, 12, true], ["special_attack", "Special Attack", "step", 1, 12, true], ["chain_attack", "Chain Attack", "step", 1, 12, true],
    ["potential", "Potential", "seg", 0, 0, false], ["skin", "Skin", "select", null, null, false], ["favorite", "Favorite in game", "seg", 0, 1, false],
  ];
  const skillKeys = charRows.filter(function (r) { return r[5]; }).map(function (r) { return r[0]; });

  // One agent as the save holds them; `n` picks their made-up gear. Bramble has nothing on.
  function madeEntry(agent, n, potential) {
    const entry = {
      mindscape: n % 7, level: n % 3 === 0 ? 50 : 60, rank: n % 3 === 0 ? 5 : 6, potential: potential || 0, potentialOn: true,
      skin: agent.skins ? agent.skins[0][0] : 0, favorite: n % 4 === 0 ? 1 : 0,
      weapon: agent.name === "Bramble" ? null : { name: madeWeapons[n % madeWeapons.length], refine: 1 + (n % 5), level: 60 },
      discs: [],
    };
    skillKeys.forEach(function (key, i) { entry[key] = key === "core_skill" ? 7 - (n + i) % 2 : 12 - (n + i) % 3; });
    if (agent.name !== "Bramble") {
      const four = madeSets[n % madeSets.length];
      const two = madeSets[(n + 1) % madeSets.length];
      const mains = madeMains[n % madeMains.length];
      for (let slot = 1; slot <= 6; slot++) {
        const subs = [];
        for (let k = 0; k < 4; k++) subs.push([madeSubs[(slot + k + n) % madeSubs.length], k === 0 ? 1 + (slot + n) % 4 : 1]);
        const main = slot === 1 ? "Flat HP" : slot === 2 ? "Flat ATK" : slot === 3 ? "Flat DEF" : mains[slot - 4];
        entry.discs.push({ slot: slot, set: slot <= 4 ? four : two, main: main, subs: subs });
      }
    }
    return entry;
  }

  function madeSave(minutesAgo, without) {
    const chars = {};
    madeAgents.forEach(function (agent, n) {
      if (without.indexOf(agent.name) >= 0) return;
      chars[agent.id] = madeEntry(agent, n, { Quill: 2, Delphine: 1 }[agent.name]);
    });
    // Switched off in this older save: Quill's Potential 2, and Juniper's, who has none yet. Setting
    // it above 0 turns it on. Delphine's is on.
    chars[1811].potentialOn = false;
    chars[1671].potentialOn = false;
    return { at: Date.now() - minutesAgo * 60000, chars: chars };
  }

  const charSaves = { 666: madeSave(25, ["Wren"]), 668: madeSave(2 * 24 * 60 + 90, ["Wren", "Orrin"]) };
  // What Apply sent, by "uid/id/key": {value, at}. It starts the rows until the save is newer.
  const charSent = {};

  function charAgent(id) {
    return madeAgents.filter(function (a) { return a.id === id; })[0] || null;
  }

  function charName(id) {
    const agent = charAgent(id);
    return agent ? agent.name : "Character " + id;
  }

  // "28 Sep, 14:15", as Saves words a save's time.
  function savedWhen(at) {
    const d = new Date(at);
    return d.getDate() + " " + monthNames[d.getMonth()] + ", " + pad2(d.getHours()) + ":" + pad2(d.getMinutes());
  }

  // The save for `uid`: {kind: "none" | "writing" | "ready", save}.
  function charSaveOf(uid) {
    const player = nowPlayers().filter(function (p) { return p.uid === uid; })[0];
    const save = player && player.saved ? charSaves[uid] : null;
    if (!save || charWorld.save === "none") return { kind: "none", save: null };
    if (charWorld.save === "writing") return { kind: "writing", save: null };
    return { kind: "ready", save: save };
  }

  // A row's start (the save's value; 0 for Potential while it's switched off) and its value (what was
  // sent after the save, else the start).
  function rowStart(entry, key) { return key === "potential" && !entry.potentialOn ? 0 : entry[key]; }
  function rowValue(uid, id, save, key) {
    const s = charSent[uid + "/" + id + "/" + key];
    return s && s.at > save.at ? s.value : rowStart(save.chars[id], key);
  }

  // The Potential row's note: what turning it on does, while the save has it switched off.
  function potentialNote(uid, entry) {
    if (entry.potentialOn) return null;
    const does = "kicks UID " + uid + " if they're in the game, and backs up the save first.";
    if (!entry.potential) return "Turning it on " + does;
    return "The save has level " + entry.potential + ", but it's switched off. Pick a level to turn it on: that " + does;
  }

  function charRowsOf(uid, id, save) {
    const agent = charAgent(id) || {};
    const out = [];
    charRows.forEach(function (r) {
      const row = { key: r[0], label: r[1], kind: r[2], skill: r[5], min: r[3], max: r[4], options: null, note: null };
      if (r[0] === "potential") {
        if (!agent.potential) return;
        row.max = agent.potential;
        row.note = potentialNote(uid, save.chars[id]);
      } else if (r[0] === "skin") {
        if (!agent.skins) return;
        row.options = agent.skins.map(function (s) { return { value: s[0], label: s[1] }; });
      } else if (r[0] === "favorite") {
        row.options = [{ value: 1, label: "Yes" }, { value: 0, label: "No" }];
      }
      row.start = rowStart(save.chars[id], r[0]);
      row.value = rowValue(uid, id, save, r[0]);
      out.push(row);
    });
    return out;
  }

  // Has on now: the W-Engine, the sets with 2pc or 4pc, the main stats on discs 4 to 6, the
  // substats as rolls, and each disc.
  function charWorn(entry) {
    const w = entry.weapon;
    const counts = {};
    const rolls = {};
    entry.discs.forEach(function (d) {
      counts[d.set] = (counts[d.set] || 0) + 1;
      d.subs.forEach(function (s) { rolls[s[0]] = (rolls[s[0]] || 0) + s[1]; });
    });
    const sets = Object.keys(counts).filter(function (k) { return counts[k] >= 2; }).sort(function (a, b) { return counts[b] - counts[a]; });
    return {
      weapon: w ? { pic: letterPic(w.name), name: w.name, line: "R" + w.refine + " · Lv" + w.level } : null,
      sets: sets.map(function (k) { return { pic: letterPic(k), pc: counts[k] >= 4 ? "4pc" : "2pc", name: k }; }),
      mains: entry.discs.filter(function (d) { return d.slot >= 4; }).map(function (d) { return "[" + d.slot + "] " + d.main; }),
      substats: Object.keys(rolls).sort(function (a, b) { return rolls[b] - rolls[a]; }).map(function (k) { return k + " ×" + rolls[k]; }),
      discs: entry.discs.map(function (d) {
        return { title: "Disc " + d.slot, line: [d.main].concat(d.subs.map(function (s) { return s[0] + " ×" + s[1]; })).join(" · ") };
      }),
    };
  }

  function characterView(args) {
    const a = viewArgs(args);
    const uid = uidNumber(a.uid || "");
    const found = uid === null ? { kind: "typed", save: null } : charSaveOf(uid);
    const save = found.save;
    const inSave = function (id) { return !!save && !!save.chars[id]; };

    const q = (a.q || "").toLowerCase();
    const listed = madeAgents.map(function (x) { return x.id; });
    const tiles = madeAgents.filter(function (x) {
      return (!q || x.name.toLowerCase().indexOf(q) >= 0) && (!a.attribute || x.attribute === a.attribute) &&
        (!a.specialty || x.specialty === a.specialty) && (!a.rarity || x.rarity === a.rarity);
    }).sort(function (x, y) { return y.id - x.id; }).map(function (x) {
      const there = inSave(x.id);
      return { id: x.id, pic: letterPic(x.name), sub: save ? (there ? "M" + rowValue(uid, x.id, save, "mindscape") : "Locked") : null, locked: !!save && !there, hover: null };
    });
    const chips = {
      attribute: chipsOf(["Physical", "Fire", "Ice", "Electric", "Ether", "Wind"], a.attribute),
      specialty: chipsOf(specialties, a.specialty),
      rarity: chipsOf(["S", "A"], a.rarity),
    };

    const box = byIdOf(a.by_id, "character", listed, 1000, 1999);
    const id = box.id !== null ? box.id : Number.isInteger(a.selected) ? a.selected : tiles.length ? tiles[0].id : null;

    const locked = save ? listed.filter(function (x) { return !inSave(x); }) : [];
    let panel = null;
    if (id !== null) {
      const agent = charAgent(id);
      const nm = charName(id);
      panel = {
        id: id, pic: letterPic(nm), name: nm,
        facts: agent ? agent.attribute + " · " + agent.specialty + " · " + agent.rarity + "-rank" : openedById,
        saved: save ? "From UID " + uid + "'s save, last saved " + savedWhen(save.at) + ". Kick saves it, so this catches up." : null,
        note: null, locked: null, worn: null, rows: [],
      };
      if (found.kind === "typed") panel.note = noUid;
      else if (found.kind === "none") panel.note = "UID " + uid + " has no save on this server yet. Log in to the game, then Kick to save.";
      else if (found.kind === "writing") panel.note = "UID " + uid + "'s save is being written. It shows again in a moment.";
      else if (!inSave(id)) {
        panel.locked = {
          lines: [nm + " isn't in UID " + uid + "'s save yet, so the game shows them as locked.", "Unlocking kicks UID " + uid + " if they're in the game, and backs up the save first."],
          button: "Unlock " + nm,
        };
      } else {
        panel.worn = charWorn(save.chars[id]);
        panel.rows = charRowsOf(uid, id, save);
      }
    }
    return {
      uid: uidLine(uid), chips: chips, tiles: tiles, empty: tiles.length ? null : "No agent matches.", by_id: box.refused,
      unlock_all: locked.length ? { label: "Unlock all " + locked.length, hint: "Kicks UID " + uid + " if they're in the game and backs up the save first." } : null,
      panel: panel,
    };
  }

  function charCount(args) {
    if (!args || typeof args !== "object" || Array.isArray(args) || Object.keys(args).length !== 2) throw notUnderstood();
    const start = args.start;
    const form = args.form;
    const whole = function (o) {
      return o && typeof o === "object" && !Array.isArray(o) && Object.keys(o).every(function (k) { return Number.isInteger(o[k]) && o[k] >= 0; });
    };
    if (!whole(start) || !whole(form)) throw notUnderstood();
    const edited = Object.keys(form).filter(function (key) {
      if (!(key in start)) throw notUnderstood();
      return form[key] !== start[key];
    });
    const n = edited.length;
    return { count: n, edited: edited, apply: n === 0 ? "Nothing to apply" : "Apply " + n + (n === 1 ? " change" : " changes") };
  }

  // The kick saves what was sent: the save catches up, and is newer than the change.
  function charKicked(uid) {
    const save = charSaves[uid];
    if (!save) return;
    Object.keys(charSent).forEach(function (k) {
      const bits = k.split("/");
      if (Number(bits[0]) !== uid || charSent[k].at <= save.at) return;
      const entry = save.chars[Number(bits[1])];
      if (entry) entry[bits[2]] = charSent[k].value;
    });
    save.at = Date.now();
  }

  function charApply(args) {
    const uid = changeUid(args);
    if (!Number.isInteger(args.id) || !args.form || typeof args.form !== "object" || Array.isArray(args.form) || Object.keys(args).length !== 3) throw notUnderstood();
    const known = charRows.map(function (r) { return r[0]; });
    Object.keys(args.form).forEach(function (key) {
      if (known.indexOf(key) < 0 || !Number.isInteger(args.form[key]) || args.form[key] < 0) throw notUnderstood();
    });
    const id = args.id;
    const form = Object.assign({}, args.form);
    return startChange("character", function (say) {
      const found = charSaveOf(uid);
      if (found.kind === "none") return say("warning", "UID " + uid + " has no save on this server yet. Log in to the game, then Kick to save.");
      if (found.kind === "writing") return say("warning", "UID " + uid + "'s save is being written. It shows again in a moment.");
      const save = found.save;
      const name = charName(id);
      if (!save.chars[id]) return say("warning", name + " isn't in UID " + uid + "'s save yet, so the game shows them as locked.");
      const plan = [];
      charRowsOf(uid, id, save).forEach(function (row) {
        if (!(row.key in form)) return;
        const v = form[row.key];
        const offered = row.options ? row.options.some(function (o) { return o.value === v; }) : v >= row.min && v <= row.max;
        if (!offered) throw { name: "NotUnderstood" };
        if (v !== row.value) plan.push(row);
      });
      if (!plan.length) return say("info", "Nothing to apply.");
      if (!serversAnswer(say) || !loggedIn(say, uid)) return undefined;
      const now = Date.now();
      plan.forEach(function (row) { charSent[uid + "/" + id + "/" + row.key] = { value: form[row.key], at: now }; });
      say("success", name + ": " + plan.length + (plan.length === 1 ? " change" : " changes") + " applied for UID " + uid + ".");
      // The Potential fix: switched off in an older save, so it's switched on there, with a kick.
      const pot = plan.filter(function (row) { return row.key === "potential"; })[0];
      if (pot && form.potential > 0 && !save.chars[id].potentialOn) {
        say("info", "Turning on " + name + "'s Potential in the save. That kicks you from the game.");
        charKicked(uid);
        save.chars[id].potentialOn = true;
        say("success", name + "'s Potential is on. Log in again.");
      }
      return undefined;
    });
  }

  function names(list) {
    if (list.length === 1) return list[0];
    return list.slice(0, -1).join(", ") + " and " + list[list.length - 1];
  }

  function charUnlock(args) {
    const uid = changeUid(args);
    const keys = Object.keys(args);
    const all = args.all === true && keys.length === 2;
    const ids = Array.isArray(args.ids) && keys.length === 2 && args.ids.length && args.ids.every(function (x) { return Number.isInteger(x) && x >= 0; }) ? args.ids.slice() : null;
    if (!all && !ids) throw notUnderstood();
    return startChange("character", function (say) {
      const found = charSaveOf(uid);
      if (found.kind === "none") return say("failure", "UID " + uid + " has no save yet, so there's nothing to add to. Log in once with that account, then close the game.");
      if (found.kind === "writing") return say("warning", "UID " + uid + "'s save is still being written, so nothing was added. Try again in a moment.");
      const save = found.save;
      let adding = ids;
      if (all) {
        adding = madeAgents.map(function (x) { return x.id; }).filter(function (x) { return !save.chars[x]; });
        if (!adding.length) return say("info", "Everyone this build lists is in UID " + uid + "'s save already.");
      }
      for (let i = 0; i < adding.length; i++) {
        if (!charAgent(adding[i])) return say("failure", "Character " + adding[i] + " isn't in this build's list of characters, so it can't be added to a save.");
        if (save.chars[adding[i]]) return say("failure", charName(adding[i]) + " is already in UID " + uid + "'s save.");
      }
      if (!serversAnswer(say)) return undefined;
      // Kicked (when logged in), backed up, then added as a new player's: level 60, rank 6, skills at
      // their most, Mindscape 0.
      charKicked(uid);
      adding.forEach(function (x) {
        const entry = madeEntry(charAgent(x), 0, 0);
        charRows.forEach(function (r) { if (r[5] || r[0] === "level" || r[0] === "rank") entry[r[0]] = r[4]; });
        entry.mindscape = 0;
        entry.weapon = null;
        entry.discs = [];
        save.chars[x] = entry;
      });
      const d = new Date();
      const backup = "USD_" + uid + "-" + d.getFullYear() + "-" + pad2(d.getMonth() + 1) + "-" + pad2(d.getDate()) + "_" + pad2(d.getHours()) + "-" + pad2(d.getMinutes()) + "-" + pad2(d.getSeconds()) + ".bin";
      say("success", "Added " + names(adding.map(charName)) + " to UID " + uid + "'s save. " + (adding.length === 1 ? "It'll" : "They'll") +
        " show the next time UID " + uid + " logs in. The save before this is in backups\\" + backup + ".");
      return undefined;
    });
  }

  // ---- Closing the window ----

  let closing = "no"; // "no" | "asking" | "confirmed" | "stopped" (the stopped box shows)
  // Play's run was stopped for closing: its stopped box shows once it has ended.
  let stoppedBox = false;

  function closeRequested() {
    // With the stopped box showing, the next X closes the window.
    if (closing === "stopped" || !running()) {
      windowClosed();
      return;
    }
    if (closing === "no") {
      closing = "asking";
      const own = current.closing;
      event("closing", own
        ? { label: current.label, title: own.title, text: own.text, keep: own.keep, confirm: own.stop }
        : { label: current.label, title: current.label + " is still working.", text: "Stop it and close ZZZPSTools?", keep: "Keep it running", confirm: "Stop and close" });
    } else if (closing === "asking") {
      confirmClose();
    }
  }

  function confirmClose() {
    closing = "confirmed";
    if (running()) {
      const own = current.closing;
      stoppedBox = current.runTask;
      event("stopping", own
        ? { label: current.label, title: own.stoppingTitle, text: own.stoppingText }
        : { label: current.label, title: "Stopping " + current.label + "…", text: "The window closes when it has stopped. A download or build already under way finishes first." });
      stopTask();
    } else {
      windowClosed();
    }
  }

  function taskEnded() {
    if (closing === "asking") {
      closing = "no";
      event("closing", null);
    } else if (closing === "confirmed") {
      if (!stoppedBox) {
        windowClosed();
        return;
      }
      // Its Close (window.close), or the next X, closes the window.
      closing = "stopped";
      event("stopped", { title: "Servers stopped", text: stoppedText(current && current.run ? current.run.saved : null), close: "Close" });
    }
  }

  // ---- What the page can call ----

  function refused(text) {
    return { text: text };
  }

  function themeOf(value) {
    if (value !== "follow" && value !== "dark" && value !== "light") throw refused("ZZZPSTools didn't understand that message.");
    return value;
  }

  function boolOf(value) {
    if (typeof value !== "boolean") throw refused("ZZZPSTools didn't understand that message.");
    return value;
  }

  // Replies that take a moment, as a look on its own thread does.
  const slow = { "settings": 40, "setup.facts": 40 };

  // The first launch, as a made-up one: it ends when the player goes to Play.
  let firstLaunch = flags.indexOf("first") >= 0;

  const answers = {
    "hello": function () {
      return {
        version: version, theme: theme(), facts: facts(),
        task: current ? snapshot(current) : null,
        latest: activity.length ? activity[activity.length - 1] : null,
        // Open the preview with #first to see the first launch (the Preview control does it too).
        first: firstLaunch,
        screen: firstLaunch ? "welcome" : "play",
      };
    },
    "facts": function () { return facts(); },
    "settings": function () { return settingsFacts(); },
    "setup.facts": function () { return setupFacts(); },
    "welcome": function () { return { folder_problem: world.folder === "program_files" ? rootProblem : null }; },
    "welcome.done": function () {
      if (world.installed === "none") throw refused("ZZZPSTools isn't set up yet.");
      firstLaunch = false;
      event("first", false);
      return null;
    },
    "folder.open": function () {
      note("The ZZZPSTools folder opened in File Explorer.");
      return null;
    },
    "setup.first": function () { return startTaskNamed("setup.first"); },
    "settings.set": function (args) {
      if (!args || typeof args !== "object" || Array.isArray(args)) throw refused("ZZZPSTools didn't understand that message.");
      const next = Object.assign({}, cfg);
      if ("theme" in args) next.theme = themeOf(args.theme);
      if ("show_updates" in args) next.show_updates = boolOf(args.show_updates);
      if ("other_updates" in args) next.other_updates = boolOf(args.other_updates);
      if (next.other_updates && !cfg.other_updates && !next.show_updates) throw refused("Turn on Show new updates first.");
      const before = cfg.theme;
      Object.assign(cfg, next);
      if (cfg.theme !== before) event("theme", theme());
      pushFacts();
      return null;
    },
    "activity": function () { return activity.slice().reverse(); },
    "activity.copy": function () {
      note("The Activity was copied to the clipboard.");
      return null;
    },
    "log.open": function () {
      note("ZZZPSTools.log would open in the default program.");
      return null;
    },
    "licence.open": function () {
      note("The licence would open.");
      return null;
    },
    "answer": function (args) {
      answerQuestion(args);
      return null;
    },
    // Browse…: the picker would open; the preview picks a made-up path for the waiting question.
    "browse": function (args) {
      const waiting = current && current.waiting;
      const q = waiting && waiting.question;
      if (!q || !args || typeof args !== "object" || args.question !== q.id || q.kind !== "text" || !q.path) throw doesNotFit;
      const types = q.types || [];
      const path = q.path === "folder" ? "D:\\Games\\ZZZ Beta"
        : types.indexOf(".ziff") >= 0 ? "D:\\Downloads\\ZZZ-3.4.1-to-3.4.2.ziff"
        : types.indexOf(".dll") >= 0 ? "D:\\Downloads\\thaumiel.dll"
        : types.indexOf(".bin") >= 0 ? "D:\\Saves\\USD_700.bin"
        : "D:\\Downloads\\ZZZ-client.zip";
      event("browsed", { question: q.id, path: path });
      return null;
    },
    // Drop: only the real window gets the dropped paths.
    "drop": function () {
      throw { text: "Drop works in the real window." };
    },
    "task.stop": function () {
      stopTask();
      return null;
    },
    "task.again": function () {
      if (!current) throw refused("There's nothing to run again.");
      const spec = tasks[current.name];
      const problem = startTask(Object.assign({ label: "Settings", screen: "settings" }, spec));
      if (problem) throw problem;
      return null;
    },
    "task.copy": function () {
      note("The task's words were copied to the clipboard.");
      return null;
    },
    "task.file": function () {
      if (!current || !current.fileLabel) throw refused("There's no file to open.");
      note("The build log would open: " + buildLog);
      return null;
    },
    "close.confirm": function () {
      confirmClose();
      return null;
    },
    "close.cancel": function () {
      if (closing === "asking") closing = "no";
      return null;
    },
    "logger.on": function () { return startTaskNamed("logger.on"); },
    "logger.off": function () { return startTaskNamed("logger.off"); },
    "logger.file": function () { return startTaskNamed("logger.file"); },
    "liveaudio.delete": function () { return startTaskNamed("liveaudio.delete"); },
    "voices.import": function () { return startTaskNamed("voices.import"); },
    "voices.delete": function () { return startTaskNamed("voices.delete"); },
    "setup": function () { return startTaskNamed("setup"); },
    "verify": function () { return startTaskNamed("verify"); },
    "clean": function () { return startTaskNamed("clean"); },
    // The Update screen's commands, answered simply for now.
    "update.facts": function () { return updateFacts(); },
    "update.check": function () {
      if (running()) throw refused(current.label + " is running. Wait for it to finish first.");
      if (checkingNow) return null;
      checkingNow = true;
      setTimeout(function () {
        checkingNow = false;
        checkedAt = Date.now();
        event("update", null);
      }, 1500);
      return null;
    },
    "update.commits": function (args) {
      const count = args && Number.isInteger(args.count) && args.count > 0 ? args.count : 8;
      const trouble = siteTrouble();
      if (trouble) {
        return { rows: [], more: false, next: count + 8, problem: "Can't download the list of commits for " + sourceName() + ", branch " + branch + ". " + trouble.words };
      }
      return { rows: commitList.slice(0, count), more: count < commitList.length, next: count + 8, problem: null };
    },
    "update.typed": function (args) {
      const typed = args && typeof args.commit === "string" ? args.commit.trim() : null;
      if (typed === null) throw refused("ZZZPSTools didn't understand that message.");
      if (!/^[0-9a-fA-F]{7,40}$/.test(typed)) throw refused("A commit id is 7 to 40 of the characters 0-9 and a-f, for example 9fe4af0447.");
      return startUpdate({ commit: typed });
    },
    "update": function (args) {
      if (args !== null && (typeof args !== "object" || Array.isArray(args))) throw refused("ZZZPSTools didn't understand that message.");
      return startUpdate(args);
    },
    "rollback": function () { return startTaskNamed("rollback"); },
    "update.tool": function () { return startTaskNamed("update.tool"); },
    "saves.facts": function () { return savesFacts(); },
    "import-save": function () { return startTaskNamed("import-save"); },
    "backups.open": function () {
      note("The backups folder opened in File Explorer.");
      return null;
    },
    "battles.list": function (args) { return battlesList(args); },
    "battle.open": function (args) {
      addActivity("info", "Opened " + fakeFolder(args) + " in File Explorer.");
      return null;
    },
    // The window would run the drag until the folder is dropped; in a browser nothing is.
    "battle.drag": function (args) {
      addActivity("info", "Dragging " + fakeFolder(args) + "…");
      setTimeout(function () { event("dropped", { as: "nothing" }); }, 400);
      return null;
    },
    "reminder.close": function () {
      reminderClosed = true;
      pushFacts();
      return null;
    },
    "release.open": function () {
      note("The download page would open in the browser.");
      return null;
    },
    // Play: its facts, the UID box, the made-up run and its keys, Kick, the checkboxes, the folder,
    // the site, and the stopped box's Close.
    "play.facts": function (args) {
      if (args !== null && (typeof args !== "object" || Array.isArray(args) || Object.keys(args).length)) throw notUnderstood();
      return playFacts();
    },
    "play.uid": function (args) {
      const text = onlyString(args, "uid");
      if (world.installed === "none") throw refused("ZZZPSTools isn't set up yet.");
      const uid = /^\s*\d+\s*$/.test(text) ? Number(text.trim()) : null;
      if (uid === null) return { text: "isn't a UID" };
      const player = nowPlayers().filter(function (p) { return p.uid === uid; })[0];
      if (!player) return { text: "not on this server yet" };
      const name = player.title.split(" · ")[1];
      return { text: name === "(name unknown)" ? "on this server" : name };
    },
    // The Character screen: its facts, Apply's count, Apply and the unlock (on the made-up lane).
    "character.view": function (args) { return characterView(args); },
    "character.changes": function (args) { return charCount(args); },
    "character.apply": function (args) { return charApply(args); },
    "character.unlock": function (args) { return charUnlock(args); },
    // The W-Engine screen: its facts, and Add to player (on the made-up lane).
    "wengine.view": function (args) { return wengineView(args); },
    "wengine.add": function (args) { return wengineAdd(args); },
    // The Drive disc screen: its facts, its form, and Add to player (on the made-up lane).
    "drivedisc.view": function (args) { return discView(args); },
    "drivedisc.form": function (args) { return discForm(args); },
    "drivedisc.add": function (args) { return discAdd(args); },
    // The Loadout screen: what its boxes hold, its form, Create for one disc or all six, and Put on (both on
    // the made-up lane).
    "loadout.view": function (args) { return loadoutView(args); },
    "loadout.form": function (args) { return loadoutForm(args); },
    "loadout.create": function (args) { return loadoutCreate(args); },
    "loadout.puton": function (args) { return loadoutPutOn(args); },
    // The Shiyu Defense / Deadly Assault screen: its facts, and Use from a row or by ID (on the made-up lane).
    "rotations.view": function (args) { return rotationsView(args); },
    "rotations.use": function (args) { return rotationsUse(args, false); },
    "rotations.typed": function (args) { return rotationsUse(args, true); },
    "play": function (args) {
      if (args !== null && (typeof args !== "object" || Array.isArray(args) || Object.keys(args).length)) throw notUnderstood();
      return startTaskNamed("play");
    },
    // The Kick task, as play.kick starts it for servers from a terminal.
    "kick": function (args) {
      const text = onlyString(args, "uid");
      if (!text.trim()) throw notUnderstood();
      kickWanted = text;
      return startTaskNamed("kick");
    },
    // a, v and q for the run in its play loop; refused, never kept, otherwise.
    "play.key": function (args) {
      const key = onlyString(args, "key");
      if (["a", "v", "q"].indexOf(key) < 0) throw notUnderstood();
      let t = null;
      try {
        t = playingTask();
      } catch (refusal) {
        // Live audio once Play's run is past its play loop is a saved choice again, which
        // play.choose takes once the run has ended: refused in its words till then.
        if (refusal.text === notHere && key === "a" && running() && current.runTask) throw refused(nextStart);
        throw refusal;
      }
      t.keys.push(key);
      return null;
    },
    // This window's run kicks at its next look; servers from a terminal get the Kick task.
    "play.kick": function (args) {
      const text = onlyString(args, "uid");
      if (!text.trim()) throw notUnderstood();
      let t = null;
      try {
        t = playingTask();
      } catch (refusal) {
        if (refusal.text !== notHere) throw refusal;
      }
      if (t) {
        t.kickText = text;
        return null;
      }
      if (world.servers !== "terminal") throw refused(kickStopped);
      if (running()) throw refused(current.label + " is running. Wait for it to finish, or stop it first.");
      kickWanted = text;
      return startTaskNamed("kick");
    },
    "play.choose": function (args) {
      if (!args || typeof args !== "object" || Array.isArray(args) || Object.keys(args).length !== 1) throw notUnderstood();
      const key = Object.keys(args)[0];
      if (["console", "logs", "live"].indexOf(key) < 0 || typeof args[key] !== "boolean") throw notUnderstood();
      // While Play's run runs (before it holds run.lock too) or the servers run anywhere, a
      // checkbox would change only the next start.
      if (running() && current.runTask) throw refused(nextStart);
      if (world.servers !== "stopped") throw refused(nextStart);
      if (running()) throw refused("A task is still running. Wait for it to finish, or stop it first.");
      if (world.installed === "none") throw refused("ZZZPSTools isn't set up yet.");
      if (key === "live") {
        if (world.live === "none") throw notUnderstood();
        world.live = args.live ? "on" : "off";
      } else playChecks[key] = args[key];
      return null;
    },
    "play.logs": function () {
      if (world.installed === "upstream") throw refused(upstreamLogs);
      if (world.installed !== "battlestats" || !allBattles().length) throw refused("No battles yet. They appear here when a battle ends while the servers run.");
      addActivity("info", "File Explorer would open the newest battle's session folder, with the battle selected.");
      return null;
    },
    "play.site": function () {
      if (world.installed === "upstream") throw refused(upstreamLogs);
      note("ZZZ Combat Analytics would open in the browser.");
      return null;
    },
    "window.close": function () {
      if (running()) throw refused("A task is still running. Wait for it to finish, or stop it first.");
      windowClosed();
      return null;
    },
  };

  // Show server console and Save server logs, as state.zon's answers.
  const playChecks = { console: true, logs: false };
  const nextStart = "This applies the next time the servers start.";
  const upstreamLogs = "Upstream remielle doesn't write battle logs; Battle-stats does. To switch, use Setup.";

  function onlyString(args, name) {
    if (!args || typeof args !== "object" || Array.isArray(args) || Object.keys(args).length !== 1 || typeof args[name] !== "string") throw notUnderstood();
    return args[name];
  }

  // play.facts, as the engine gives it: what's off and the card come from where the servers run.
  function playFacts() {
    // What's off comes from where the servers run, as the engine's.
    const off = {
      checks_off: world.servers !== "stopped" ? nextStart : null,
      live_off: world.servers === "terminal" ? nextStart : null,
      kick_off: world.servers === "stopped" ? kickStopped : null,
    };
    // The servers card's words for when no run task speaks, as the engine's.
    const card = world.servers === "stopped" ? { state: "Stopped", note: null, steps: [], live: null, logger: null, button: "start", kick_off: null, live_off: null, language: null, replaced: null }
      : { state: "Running", note: world.servers === "terminal" ? "· started from a command-line window. Stop them in that window." : null, steps: [], live: null, logger: null, button: null, kick_off: null, live_off: null, language: null, replaced: null };
    if (world.installed === "none") {
      return { set_up: false, upstream: false, server: null, game: null, checks: null, checks_off: off.checks_off, live_off: off.live_off, uid: "", kick_off: off.kick_off, latest: null, start_off: "ZZZPSTools isn't set up yet.", card: card };
    }
    const upstream = world.installed === "upstream";
    let latest = null;
    const all = upstream ? [] : allBattles();
    if (all.length) {
      const top = {};
      all.forEach(function (b) { if (b.score) top[b.day] = Math.max(top[b.day] || 0, b.score); });
      // The battle that started last; New while the servers run and it's their session's.
      const newest = all.slice().sort(recentFirst)[0];
      const theirs = playSession !== null && newest.session === dayOf(0) + "_" + playSession;
      latest = { card: fakeCard(newest, !!newest.score && top[newest.day] === newest.score), "new": world.servers !== "stopped" && theirs };
    }
    return {
      set_up: true, upstream: upstream,
      server: (upstream ? "Upstream remielle" : "Battle-stats") + " for " + named,
      game: "D:\\Games\\ZZZ Beta \u00b7 " + named,
      checks: { console: playChecks.console, logs: playChecks.logs, live: world.live === "none" ? null : world.live === "on" },
      checks_off: off.checks_off, live_off: off.live_off,
      uid: playUid, kick_off: off.kick_off, latest: latest, start_off: busyReason(), card: card,
    };
  }

  // Update starts with what the page picked; a start that is refused leaves the last pick as it was.
  function startUpdate(args) {
    const before = updateArgs;
    updateArgs = args;
    try {
      return startTaskNamed("update");
    } catch (err) {
      updateArgs = before;
      throw err;
    }
  }

  function startTaskNamed(name) {
    const problem = startTask(Object.assign({ label: "Settings", screen: "settings" }, tasks[name]));
    if (problem) throw problem;
    return null;
  }

  window.chrome = window.chrome || {};
  window.chrome.webview = {
    postMessage: function (message) {
      let m = message;
      if (typeof m === "string") {
        try { m = JSON.parse(m); } catch (err) { m = null; }
      }
      if (!m || typeof m !== "object" || typeof m.call !== "string") {
        event("error", { text: "ZZZPSTools didn't understand that message." });
        return;
      }
      const answer = Object.prototype.hasOwnProperty.call(answers, m.call) ? answers[m.call] : null;
      if (!answer) {
        send({ reply: m.id, ok: false, text: "ZZZPSTools didn't understand that message." });
        return;
      }
      function reply() {
        try {
          send({ reply: m.id, ok: true, data: answer(m.args === undefined ? null : m.args) });
        } catch (problem) {
          send({ reply: m.id, ok: false, text: problem && problem.text ? problem.text : "Something unexpected went wrong. If it keeps happening, report it with this code: " + String(problem) });
        }
      }
      if (slow[m.call]) setTimeout(reply, slow[m.call]);
      else reply();
    },
    addEventListener: function (type, fn) {
      if (type === "message") listeners.push(fn);
    },
    removeEventListener: function (type, fn) {
      const at = listeners.indexOf(fn);
      if (type === "message" && at >= 0) listeners.splice(at, 1);
    },
  };

  // ---- The Preview control ----

  const style =
    ".pv{position:fixed;right:12px;bottom:46px;z-index:8;font:var(--size-small) var(--font);color:var(--text);display:flex;flex-direction:column;align-items:flex-end;gap:6px}" +
    ".pv *{box-sizing:border-box}" +
    ".pv-pill{height:22px;padding:0 10px;border-radius:var(--radius-pill);background:var(--card);border:1px solid var(--line);color:var(--grey-text);font:inherit;cursor:pointer;box-shadow:var(--shadow-lift)}" +
    ".pv-pill:hover{color:var(--text)}" +
    ".pv-panel{width:300px;max-width:calc(100vw - 24px);max-height:calc(100vh - 110px);overflow-y:auto;background:var(--card);border:1px solid var(--line);border-radius:var(--radius-card);box-shadow:var(--shadow-card);padding:12px 14px;display:flex;flex-direction:column;gap:10px}" +
    ".pv-panel[hidden]{display:none}" +
    ".pv-head{display:flex;align-items:center;gap:8px}" +
    ".pv-head b{font-size:var(--size-under)}" +
    ".pv-head span{color:var(--grey-text);font-size:var(--size-note)}" +
    ".pv-label{font-size:var(--size-note);color:var(--grey-text);margin-bottom:3px}" +
    ".pv-buttons{display:flex;flex-wrap:wrap;gap:4px}" +
    ".pv-buttons button{height:24px;padding:0 9px;border:1px solid var(--line);border-radius:var(--radius-seg);background:var(--field);color:var(--text);font:inherit;cursor:pointer}" +
    ".pv-buttons button:hover{background:var(--hover)}" +
    ".pv-buttons button[aria-pressed=true]{background:var(--fill);color:var(--on-fill);border-color:transparent;font-weight:var(--weight-semi);text-shadow:var(--on-fill-shadow)}" +
    ".pv-note{font-size:var(--size-note);color:var(--grey-text);min-height:15px}" +
    ".pv-toast{max-width:300px;padding:6px 10px;border-radius:var(--radius);background:var(--card);border:1px solid var(--line);box-shadow:var(--shadow-card);font-size:var(--size-small)}" +
    ".pv-closed{position:fixed;inset:0;z-index:7;background:var(--shade);display:flex;align-items:center;justify-content:center}" +
    ".pv-closed div{background:var(--card);color:var(--text);border:1px solid var(--line);border-radius:var(--radius-panel);padding:18px 22px;display:flex;flex-direction:column;gap:12px;align-items:center;box-shadow:var(--shadow-dialog)}" +
    ".pv-closed[hidden]{display:none}";

  let toast = null;
  let toastTimer = 0;
  let noteLine = null;
  let closedBox = null;

  function note(text) {
    if (noteLine) noteLine.textContent = text;
    if (!toast) return;
    toast.textContent = text;
    toast.hidden = false;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(function () { toast.hidden = true; }, 3000);
  }

  function windowClosed() {
    if (closedBox) closedBox.hidden = false;
  }

  function make(tag, props, kids) {
    const node = document.createElement(tag);
    Object.keys(props || {}).forEach(function (key) {
      if (key === "text") node.textContent = props[key];
      else node.setAttribute(key, props[key]);
    });
    (kids || []).forEach(function (kid) { node.appendChild(kid); });
    return node;
  }

  // A screen reads its facts when it opens; this opens it again so it reads them anew.
  function reshow() {
    const app = window.app;
    const screen = app && app.state ? app.state.screen : null;
    if (["play", "settings", "setup", "update", "saves", "battles", "character", "wengine", "drivedisc", "loadout", "rotations"].indexOf(screen) < 0) return;
    app.go(screen === "play" ? "settings" : "play");
    app.go(screen);
  }

  // The Preview control's servers. Started in the window plays Play's run straight to the game
  // running; Stopped stops this window's run as a window Stop does (or the terminal's servers);
  // from a command-line window they're only facts, in a session of their own.
  function serversTo(value) {
    const ours = running() && current.runTask;
    if (value === "here") {
      if (ours) return;
      if (world.servers === "terminal") world.servers = "stopped";
      const problem = startTask(Object.assign({}, tasks.play, { run: function (api) { return runPlay(api, true); } }));
      if (problem) note(problem.text);
      else if (window.app && window.app.state.screen !== "play") window.app.go("play");
      return;
    }
    if (ours) {
      if (value === "terminal") note("Stop the servers in the window first.");
      else stopTask();
      return;
    }
    if (value === world.servers) return;
    world.servers = value;
    if (value === "terminal") playSession = sessionNow();
    pushFacts();
    reshow();
  }

  // A battle ends while the servers run (here or from a terminal); Play shows it within 10 s.
  function battleNow() {
    if (world.installed !== "battlestats") {
      note("Upstream remielle saves no battles.");
      return;
    }
    if (world.servers === "stopped") {
      note("Start the servers first.");
      return;
    }
    battleEnds(addActivity);
    note("A battle ended. Play shows it within 10 s, as it reads its facts again.");
  }

  // The player adds a voice language in the game; another one each time.
  function addLanguage() {
    if (world.servers !== "here") {
      note("Turn Live audio on and start the servers in the window first.");
      return;
    }
    languageAdded = languages[0];
    languages.push(languages.shift());
  }

  // The player switches the voice language in the game, and the game puts its own voices of it
  // over live's; another language each time.
  function switchVoices() {
    if (world.servers !== "here") {
      note("Turn Live audio on and start the servers in the window first.");
      return;
    }
    voicesSwitched = switchedTo[0];
    switchedTo.push(switchedTo.shift());
  }

  // The states that need the window opened afresh (the first launch, its folder card) are in the
  // page's address; the page is loaded again with them.
  function reopen() {
    const kept = [];
    if (firstLaunch) kept.push("first");
    if (world.folder === "program_files") kept.push("programfiles");
    if (world.site === "blocked") kept.push("blocked");
    if (world.build === "fails") kept.push("buildfails");
    if (world.verify === "problems") kept.push("verifyproblems");
    window.location.hash = kept.join(",");
    window.location.reload();
  }

  function build() {
    const sheet = make("style", { text: style });
    document.head.appendChild(sheet);

    const marks = [];
    function choice(title, options, get, set) {
      const row = make("div");
      row.appendChild(make("div", { "class": "pv-label", text: title }));
      const box = make("div", { "class": "pv-buttons" });
      options.forEach(function (option) {
        const b = make("button", { type: "button", text: option[1] });
        b.addEventListener("click", function () {
          set(option[0]);
          marks.forEach(function (mark) { mark(); });
        });
        box.appendChild(b);
        marks.push(function () { b.setAttribute("aria-pressed", get() === option[0] ? "true" : "false"); });
      });
      row.appendChild(box);
      return row;
    }

    // Switches: each is on or off, and says so.
    function switches(title, list) {
      const row = make("div");
      row.appendChild(make("div", { "class": "pv-label", text: title }));
      const box = make("div", { "class": "pv-buttons" });
      list.forEach(function (item) {
        const b = make("button", { type: "button", text: item.label });
        b.addEventListener("click", function () {
          item.set(!item.get());
          marks.forEach(function (mark) { mark(); });
        });
        box.appendChild(b);
        marks.push(function () { b.setAttribute("aria-pressed", item.get() ? "true" : "false"); });
      });
      row.appendChild(box);
      return row;
    }

    function pushes(title, list) {
      const row = make("div");
      row.appendChild(make("div", { "class": "pv-label", text: title }));
      const box = make("div", { "class": "pv-buttons" });
      list.forEach(function (item) {
        const b = make("button", { type: "button", text: item[0] });
        b.addEventListener("click", item[1]);
        box.appendChild(b);
      });
      row.appendChild(box);
      return row;
    }

    function demo(kind) {
      return function () {
        const problem = startTask(Object.assign({ label: "Settings", screen: "settings" }, demos[kind]));
        if (problem) note(problem.text);
        else if (window.app && window.app.state.screen !== "settings") window.app.go("settings");
      };
    }

    const panel = make("div", { "class": "pv-panel", id: "preview-panel", hidden: "" }, [
      make("div", { "class": "pv-head" }, [make("b", { text: "Preview" }), make("span", { text: "made-up data, no real engine" })]),
      choice("Theme", [["follow", "Follow"], ["dark", "Dark"], ["light", "Light"]],
        function () { return cfg.theme; },
        function (value) {
          cfg.theme = value;
          event("theme", theme());
        }),
      choice("Installed", [["battlestats", "Battle-stats"], ["upstream", "Upstream"], ["kaysanrooms", "Kaysanrooms"], ["kaysanrooms-no-voices", "Kaysanrooms (no voices)"], ["none", "Not set up"]],
        function () { return world.installed; },
        function (value) { world.installed = value; pushFacts(); reshow(); }),
      choice("Play: servers", [["stopped", "Stopped"], ["here", "Started in the window"], ["terminal", "From a command-line window"]],
        function () { return world.servers; },
        serversTo),
      pushes("Play", [
        ["A battle ends", battleNow],
        ["The game closes", function () { world.game = false; pushFacts(); }],
        ["A voice language is added", addLanguage],
        ["Voices switched in the game", switchVoices],
      ]),
      switches("Play: the start", [
        { label: "Fails (a port in use)", get: function () { return world.playFails; }, set: function (on) { world.playFails = on; } },
      ]),
      choice("Players", [["several", "Several"], ["one", "Only one"], ["nobody", "Nobody yet"]],
        function () { return world.players; },
        function (value) { world.players = value; pushFacts(); reshow(); }),
      choice("Character: the UID's save", [["ready", "Read"], ["none", "No save yet"], ["writing", "Being written"]],
        function () { return charWorld.save; },
        function (value) { charWorld.save = value; reshow(); }),
      switches("The Change screens: what's sent", [
        { label: "Logged out (refused)", get: function () { return lane.loggedOut; }, set: function (on) { lane.loggedOut = on; } },
        { label: "Bag full (refused)", get: function () { return lane.bagFull; }, set: function (on) { lane.bagFull = on; } },
      ]),
      switches("Loadout", [
        { label: "An older server (Put on goes into the save)", get: function () { return lane.oldServer; }, set: function (on) { lane.oldServer = on; } },
        { label: "The build's stats can't be read", get: function () { return charWorld.noStats; }, set: function (on) { charWorld.noStats = on; reshow(); } },
      ]),
      choice("Saved rotations", [["saved", "Saved"], ["not_yet", "Not yet"], ["unreadable", "Can't be read"]],
        function () { return rotWorld.saved; },
        function (value) { rotWorld.saved = value; reshow(); }),
      switches("Shiyu Defense / Deadly Assault", [
        { label: "The server refuses", get: function () { return rotWorld.refuses; }, set: function (on) { rotWorld.refuses = on; } },
      ]),
      choice("Battles", [["several", "several days"], ["none", "none yet"], ["unreadable", "reports unreadable"]],
        function () { return world.battles; },
        function (value) { world.battles = value; reshow(); }),
      switches("States", [
        {
          label: "Nothing set up (first launch)", get: function () { return firstLaunch; },
          set: function (on) {
            if (on) world.installed = "none";
            firstLaunch = on;
            reopen();
          },
        },
        {
          label: "Folder in Program Files", get: function () { return world.folder === "program_files"; },
          set: function (on) {
            world.folder = on ? "program_files" : "ok";
            if (firstLaunch) reopen();
          },
        },
        { label: "A download is blocked", get: function () { return world.site === "blocked"; }, set: function (on) { world.site = on ? "blocked" : "ok"; updateChanged(); } },
        { label: "A build fails", get: function () { return world.build === "fails"; }, set: function (on) { world.build = on ? "fails" : "ok"; } },
        { label: "Verify finds problems", get: function () { return world.verify === "problems"; }, set: function (on) { world.verify = on ? "problems" : "ok"; } },
      ]),
      choice("Available (Update)", [
        ["game", "New game"], ["build", "New server"], ["both", "Both"], ["none", "Up to date"],
        ["partway", "Stopped part-way"], ["stepped", "Stopped between steps"], ["mismatch", "Game and server differ"],
      ],
        function () { return world.avail; },
        function (value) { world.avail = value; pickedCommit = null; updateChanged(); }),
      choice("Go back (Update)", [["can", "Can"], ["cant", "Can't"], ["none", "None"]],
        function () { return world.back; },
        function (value) { world.back = value; updateChanged(); }),
      switches("Update and About", [
        { label: "Another server has one", get: function () { return world.other; }, set: function (on) { world.other = on; updateChanged(); } },
        { label: "Offline", get: function () { return world.offline; }, set: function (on) { world.offline = on; updateChanged(); } },
        { label: "Checking (first check)", get: function () { return world.checking; }, set: function (on) { world.checking = on; updateChanged(); } },
        { label: "Newer ZZZPSTools", get: function () { return !!world.newer; }, set: function (on) { world.newer = on ? "0.2.0" : null; reshow(); } },
      ]),
      pushes("The update reminder", [
        ["Show it again", function () { reminderClosed = false; pushFacts(); }],
      ]),
      choice("Names and pictures", [["all", "all found"], ["some", "some not on the sites"], ["out", "a site out of reach"]],
        function () { return world.pictures; },
        function (value) { world.pictures = value; }),
      choice("Game", [[false, "Not running"], [true, "Running"]],
        function () { return world.game; },
        function (value) { world.game = value; pushFacts(); }),
      choice("Combat logger", [["on", "On"], ["off", "Off"], ["gone", "Missing"], ["unasked", "Not set up"], ["none", "None"]],
        function () { return world.logger; },
        function (value) { world.logger = value; reshow(); }),
      choice("Live audio", [["on", "On"], ["off", "Off"], ["none", "No copy"]],
        function () { return world.live; },
        function (value) { world.live = value; reshow(); }),
      pushes("A task", [
        ["With progress", demo("progress")],
        ["Fails", demo("fails")],
        ["Stop it", function () { stopTask(); }],
      ]),
      pushes("A task that asks", [
        ["Yes or no", demo("yes_no")],
        ["Choose", demo("choose")],
        ["Text", demo("text")],
        ["Toggles", demo("toggles")],
      ]),
      pushes("The Activity and cards", [
        ["Add a line", function () { addActivity("info", "A made-up line at " + clock() + "."); }],
        ["Add a warning", function () { addActivity("warning", "A made-up warning: something needs a look."); }],
        ["An unreadable settings.zon", function () {
          cfg.theme = "follow";
          cfg.show_updates = true;
          cfg.other_updates = false;
          event("theme", theme());
          addActivity("warning", "settings.zon couldn't be read, so Settings are back to their defaults.");
        }],
        ["An error card", function () { event("error", { text: "Something unexpected went wrong. If it keeps happening, report it with this code: MadeUp" }); }],
      ]),
      pushes("The window", [
        ["Close the window", closeRequested],
      ]),
      noteLine = make("div", { "class": "pv-note", "aria-live": "polite" }),
    ]);

    toast = make("div", { "class": "pv-toast", hidden: "", role: "status" });
    const pill = make("button", { type: "button", "class": "pv-pill", text: "Preview", "aria-expanded": "false", "aria-controls": "preview-panel" });
    pill.addEventListener("click", function () {
      const open = panel.hidden;
      panel.hidden = !open;
      pill.setAttribute("aria-expanded", open ? "true" : "false");
      if (open) toast.hidden = true;
    });
    const root = make("div", { "class": "pv" }, [toast, panel, pill]);
    document.body.appendChild(root);
    remark = function () { marks.forEach(function (mark) { mark(); }); };
    remark();

    const again = make("button", { type: "button", "class": "pv-pill", text: "Open the window again" });
    again.addEventListener("click", function () { window.location.reload(); });
    closedBox = make("div", { "class": "pv-closed", hidden: "" }, [make("div", {}, [make("b", { text: "The window closed." }), again])]);
    document.body.appendChild(closedBox);
  }

  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", build);
  else build();
})();
