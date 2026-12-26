// The Saves screen (spec 10): each player's save, Import a save, and the backups folder. The
// engine's `saves.facts` call says what to show and why Import is off; this only draws it and
// sends what the player does. Import is the engine's task, shown here while it runs.
(function () {
  "use strict";

  const parts = window.parts;
  const engine = window.engine;

  // What `saves.facts` last said, or null until it has answered.
  let facts = null;
  // The number of the newest call, so a late reply can't undo a newer one.
  let asked = 0;
  // What the footer last said about the servers, the task and the install, so the facts are
  // asked again only when they can have changed.
  let seen = null;

  function redraw() {
    if (window.app) window.app.redraw();
  }

  function refresh() {
    asked += 1;
    const mine = asked;
    return engine.call("saves.facts").then(function (data) {
      if (mine !== asked) return;
      facts = data && typeof data === "object" ? data : null;
      redraw();
    });
  }

  function warning(text, reason) {
    return '<div class="warn-note"><span class="ic">!</span><div>' + parts.esc(text) +
      (reason ? '<div class="note">' + parts.esc(reason) + "</div>" : "") + "</div></div>";
  }

  // The servers are in the way: say so, with a way to Play when they are this window's own.
  function servers() {
    if (!facts.busy || facts.servers === "stopped") return "";
    return '<div class="task-note">' + parts.esc(facts.busy) + "</div>" +
      (facts.servers === "here" ? '<div class="buttons">' + parts.button("Go to Play", "saves.play") + "</div>" : "");
  }

  function players() {
    let html = "";
    (facts.players || []).forEach(function (p) {
      html += '<div class="row"><div class="row-text">' + parts.esc(p.title) +
        (p.note ? '<div class="note">' + parts.esc(p.note) + "</div>" : "") + "</div></div>";
    });
    if (!html && facts.empty) {
      html = '<div class="row"><div class="row-text">' + parts.esc(facts.empty) + "</div>" +
        (facts.set_up === false ? '<div class="row-controls">' + parts.button("Go to Setup", "saves.setup", { primary: true }) + "</div>" : "") + "</div>";
    }
    if (facts.problem) html += warning(facts.problem.text, facts.problem.reason);
    return parts.section("Players", html);
  }

  function importing() {
    const imp = facts.import || {};
    const off = typeof imp.off === "string" && imp.off !== "";
    return parts.section("Import a save",
      parts.row("Use a save file as a player's save", imp.note || null,
        parts.button("Import a save", "saves.import", { off: off, title: off ? imp.off : null, primary: true })));
  }

  function backups() {
    return parts.section("Backups",
      parts.row("Backups folder", "Saves are backed up before every update, roll back and import.",
        parts.button("Open backups folder", "saves.backups")));
  }

  function draw() {
    const html = '<div class="page"><div class="page-head"><h3>Saves</h3></div>';
    const shown = parts.shownTask("saves");
    if (shown) {
      // A finished import can lead straight on to Play.
      const play = shown.state === "ended" && shown.outcome === "done" ? parts.button("Go to Play", "saves.play") : "";
      return html + parts.taskView(shown, { end: play }) + "</div>";
    }
    if (!facts) return html + '<div class="note">Loading…</div></div>';
    return html + servers() + players() + importing() + backups() + "</div>";
  }

  // What in the footer's facts can change what Saves shows: the servers, a task, the install.
  function factsKey(f) {
    return [f.servers_state, f.task === null || f.task === undefined ? "free" : "busy", f.set_up, f.upstream].join("|");
  }

  // A change to the servers, a task or the install can change the list and the button: ask again.
  function noticeFacts(f) {
    if (!f || !window.app || window.app.state.screen !== "saves") return;
    const key = factsKey(f);
    if (seen !== null && seen !== key) refresh().then(null, function () {});
    seen = key;
  }

  engine.on("facts", noticeFacts);

  // A Saves task has ended: the saves can have changed.
  engine.on("task", function (t) {
    if (t && t.screen === "saves" && t.state === "ended") refresh().then(null, function () {});
  });

  window.screens.add("saves", {
    draw: draw,
    show: function () {
      const f = window.app && window.app.state ? window.app.state.facts : null;
      seen = f ? factsKey(f) : null;
      return refresh();
    },
    actions: {
      "saves.import": function () { return engine.call("import-save"); },
      "saves.backups": function () { return engine.call("backups.open"); },
      "saves.play": function () { window.app.go("play"); },
      "saves.setup": function () { window.app.go("setup"); },
    },
  });
})();
