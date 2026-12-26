// The Settings screen (spec 10): the theme, the update reminders, the combat logger, the live
// audio copy and the About text. The engine's `settings` call says what to show; this only draws
// it and sends what the player does. The four buttons that change files are the engine's tasks.
(function () {
  "use strict";

  const parts = window.parts;
  const engine = window.engine;

  // What `settings` last said, or null until it has answered.
  let facts = null;
  // The number of the newest `settings` call, so a late reply can't undo a newer one.
  let asked = 0;
  // What the footer last said about the servers and the task, so the facts are asked again
  // only when the buttons' state can have changed.
  let seen = null;

  const themes = [
    { value: "follow", label: "Follow Windows" },
    { value: "dark", label: "Dark" },
    { value: "light", label: "Light" },
  ];

  const loggerWords = {
    on: "On",
    off: "Off",
    gone: "Missing from the game folder",
    unasked: "Not set up yet",
  };

  function redraw() {
    if (window.app) window.app.redraw();
  }

  function refresh() {
    asked += 1;
    const mine = asked;
    return engine.call("settings").then(function (data) {
      if (mine !== asked) return;
      facts = data && typeof data === "object" ? data : null;
      redraw();
    });
  }

  // A checkbox with its grey note under it, lined up with the label.
  function option(label, note, action, on, off) {
    return "<div>" + parts.check(label, action, on, { off: off, arg: !on }) +
      '<div class="note" style="margin:3px 0 0 22px">' + parts.esc(note) + "</div></div>";
  }

  function appearance() {
    return parts.section("Appearance", parts.row("Theme", null, parts.seg(themes, facts.theme, "settings.theme")));
  }

  function updates() {
    const usable = facts.others_usable !== false;
    const others = "Also tell you when a server you're not using has an update. " +
      (usable ? "Off unless you turn it on." : "Needs Show new updates.");
    return parts.section("Updates",
      option("Show new updates",
        "The reminder when ZZZPSTools opens and the dot on Update. With this off it doesn't check on its own; the Update screen still checks when you open it.",
        "settings.show_updates", !!facts.show_updates, false) +
      option("Updates for other servers", others, "settings.other_updates", !!facts.other_updates, !usable));
  }

  function logger() {
    const l = facts.logger;
    if (!l) return "";
    // Part of the patch (Kaysanrooms): the note, and nothing to press.
    if (l.state === "bundled") return parts.section("Combat logger", parts.row("Combat logger", l.note, ""));
    const busy = facts.busy || null;
    const off = busy !== null;
    const note = l.named ? "Made for " + l.named + "." : "";
    const buttons = parts.button("Use a newer file…", "settings.task", { off: off, title: busy, arg: "logger.file" }) +
      (l.state === "on"
        ? parts.button("Switch to the normal .dll", "settings.task", { off: off, title: busy, arg: "logger.off" })
        : parts.button("Turn it on", "settings.task", { off: off, title: busy, arg: "logger.on" }));
    return parts.section("Combat logger", parts.row(loggerWords[l.state] || String(l.state), note, buttons));
  }

  // Kaysanrooms' voices that only the held copies have now, on any server.
  function heldVoices() {
    if (!facts.held) return "";
    const busy = facts.busy || null;
    return parts.row("Held voices", facts.held + " of Kaysanrooms' voices, kept in the game folder so the game doesn't download them again.",
      parts.button("Delete", "settings.task", { off: !!busy, title: busy, arg: "voices.delete" }));
  }

  function liveAudio() {
    const live = facts.live_audio;
    const held = heldVoices();
    const heldAlone = held ? parts.section("Voices", held) : "";
    if (!live) return heldAlone;
    const busy = facts.busy || null;
    // The reason it's on comes first: it's the one the player can fix from here.
    const why = live.on ? "Turn live audio off to delete it." : busy;
    const del = live.copy
      ? parts.button("Delete the copy", "settings.task", { off: !!why, title: why, arg: "liveaudio.delete" })
      : "";
    if (live.imports) {
      const put = parts.button("Put in the live game's voices", "settings.task", { off: !!busy, title: busy, arg: "voices.import" });
      const voices = parts.row("The live game's voices", live.note, put);
      const copy = live.copy ? parts.row("The live audio copy", "A " + live.copy + " copy in the game folder.", del) : "";
      return parts.section("Voices", voices + copy + held);
    }
    const note = "A " + live.copy + " copy in the game folder." + (live.on ? " Turn live audio off on Play to delete it." : "");
    return parts.section("Live audio", parts.row("The live game's audio", note, del)) + heldAlone;
  }

  function about() {
    const thanks = [
      "xeondev: Remielle, the original server, and Thaumiel, its patch.",
      "analytics.moe: the Battle-stats server and patch.",
      "Kayson: Kaysanrooms, the Remielle-based server and patch for the newest CN Beta clients, with its prebuilt combat logger.",
      "DynamiByte: Zift, which updates the game.",
      "Kodie and Chewwy: live audio follows the method of their LiveAudio script.",
      "kowa: the Battles screen.",
      "zzz.nanoka.cc and zzz.gachabase.net: names, rotations and pictures.",
      "endgame.moe: the newest rotations' buff texts.",
    ];
    const notice = "ZZZPSTools is not affiliated with or endorsed by HoYoverse. Zenless Zone Zero and its characters, names and artwork are trademarks and copyright of COGNOSPHERE PTE. LTD.";
    // A newer ZZZPSTools, when a check has heard of one, with Update ZZZPSTools, or its download
    // page when ZZZPSTools can't install that release itself.
    const newer = facts.newer && typeof facts.newer === "object" ? facts.newer : null;
    return parts.section("About",
      parts.row("ZZZPSTools " + (facts.version || ""), newer ? newer.text : null,
        newer ? parts.button(newer.button, "settings.release", { off: newer.call === "update.tool" && !!facts.busy, title: newer.call === "update.tool" ? facts.busy || null : null, arg: newer.call }) : "") +
      parts.row("Licences",
        "AGPL-3.0. It builds in Zift (AGPL-3.0), Zig's git client (MIT) and WebView2's SDK (BSD-3-Clause).",
        parts.button("Open the licence", "settings.licence")) +
      '<div class="row"><div class="row-text">Thanks<div class="note">' +
      thanks.map(function (line) { return "<div>" + parts.esc(line) + "</div>"; }).join("") +
      '<div class="legal">' + parts.esc(notice) + "</div></div></div></div>");
  }

  function draw() {
    let html = '<div class="page"><div class="page-head"><h3>Settings</h3></div>';
    const task = parts.shownTask("settings");
    if (task) html += parts.taskView(task);
    if (!facts) return html + '<div class="note">Loading…</div></div>';
    return html + appearance() + updates() + logger() + liveAudio() + about() + "</div>";
  }

  // What in the footer's facts can change what Settings shows: the servers, a task, the install.
  function factsKey(f) {
    return [f.servers_state, f.task === null || f.task === undefined ? "free" : "busy", f.set_up, f.upstream].join("|");
  }

  // A change to the servers, a task or the install can change the buttons: ask again.
  function noticeFacts(f) {
    if (!f || !window.app || window.app.state.screen !== "settings") return;
    const key = factsKey(f);
    if (seen !== null && seen !== key) refresh().then(null, function () {});
    seen = key;
  }

  engine.on("facts", noticeFacts);

  // The theme changed (here or in Windows): the picked choice may have too.
  engine.on("theme", function () {
    if (window.app && window.app.state.screen === "settings") refresh().then(null, function () {});
  });

  // An update check has ended: it may have heard of a newer ZZZPSTools.
  engine.on("update", function () {
    if (window.app && window.app.state.screen === "settings") refresh().then(null, function () {});
  });

  // A Settings task has ended: its buttons can mean something else now.
  engine.on("task", function (task) {
    if (task && task.screen === "settings" && task.state === "ended") refresh().then(null, function () {});
  });

  function set(args) {
    return engine.call("settings.set", args).then(refresh);
  }

  window.screens.add("settings", {
    draw: draw,
    show: function () {
      const f = window.app && window.app.state ? window.app.state.facts : null;
      seen = f ? factsKey(f) : null;
      return refresh();
    },
    actions: {
      "settings.theme": function (value) { return set({ theme: value }); },
      "settings.show_updates": function (on) { return set({ show_updates: on }); },
      "settings.other_updates": function (on) { return set({ other_updates: on }); },
      "settings.task": function (name) { return engine.call(name); },
      "settings.licence": function () { return engine.call("licence.open"); },
      // Update ZZZPSTools runs on the Update screen, so the window goes there to show it.
      "settings.release": function (call) {
        if (call !== "update.tool") return engine.call("release.open");
        return engine.call("update.tool").then(function () { window.app.go("update"); });
      },
    },
  });
})();
