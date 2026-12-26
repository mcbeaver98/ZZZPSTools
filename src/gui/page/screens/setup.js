// The Setup screen (spec 10): what's installed, Change setup, Verify and Clean. The engine's
// `setup.facts` call says what to show and why the buttons are off; this only draws it and sends
// what the player does. The three buttons are the engine's tasks.
(function () {
  "use strict";

  const parts = window.parts;
  const engine = window.engine;

  // What `setup.facts` last said, or null until it has answered.
  let facts = null;
  // The number of the newest call, so a late reply can't undo a newer one.
  let asked = 0;
  // What the footer last said about the servers and the task, so the facts are asked again
  // only when the buttons' state can have changed.
  let seen = null;

  function redraw() {
    if (window.app) window.app.redraw();
  }

  function refresh() {
    asked += 1;
    const mine = asked;
    return engine.call("setup.facts").then(function (data) {
      if (mine !== asked) return;
      facts = data && typeof data === "object" ? data : null;
      redraw();
    });
  }

  // A button that is off while `busy` gives a reason; the reason is its hover text.
  function task(label, name, primary) {
    const busy = facts.busy || null;
    return parts.button(label, "setup.task", { arg: name, off: busy !== null, title: busy, primary: !!primary });
  }

  function servers() {
    if (!facts.busy || facts.servers === "stopped") return "";
    return '<div class="task-note">' + parts.esc(facts.busy) + "</div>" +
      (facts.servers === "here" ? '<div class="buttons">' + parts.button("Go to Play", "setup.play") + "</div>" : "");
  }

  function installed() {
    const i = facts.installed;
    if (!i) {
      return parts.section("Installed",
        parts.row("ZZZPSTools isn't set up yet.", null, task("Set up now", "setup", true)));
    }
    return parts.section("Installed",
      '<div class="row"><div class="row-text">' + parts.esc(i.title) +
        '<div class="note copy">' + parts.esc(i.commits) + "</div>" +
        '<div class="note copy">Game folder: ' + parts.esc(i.folder) + "</div></div></div>" +
      parts.row(facts.server_choice ? "Switch the server or version, or pick another game folder." : "Switch the version, or pick another game folder.", null, task("Change setup", "setup")));
  }

  function gameFiles() {
    if (!facts.installed) return "";
    return parts.section("Game files",
      parts.row("Verify files",
        "Check every game file is there and undamaged. This reads the whole game folder, so it can take a while.",
        task("Verify", "verify")) +
      parts.row("Clean leftover files",
        "Remove files in the game's StreamingAssets folder that the game's own file list doesn't name. Nothing outside that folder is touched, so the patch and saves are safe.",
        task("Clean", "clean")));
  }

  function draw() {
    let html = '<div class="page"><div class="page-head"><h3>Setup</h3></div>';
    const shown = parts.shownTask("setup");
    if (shown) {
      // A finished Setup can lead straight on to Play.
      const play = shown.state === "ended" && shown.name === "setup" && shown.outcome === "done" ? parts.button("Go to Play", "setup.play") : "";
      return html + parts.taskView(shown, { end: play }) + "</div>";
    }
    if (!facts) return html + '<div class="note">Loading…</div></div>';
    return html + servers() + installed() + gameFiles() + "</div>";
  }

  // What in the footer's facts can change what Setup shows: the servers, a task, the install.
  function factsKey(f) {
    return [f.servers_state, f.task === null || f.task === undefined ? "free" : "busy", f.set_up, f.upstream].join("|");
  }

  // A change to the servers, a task or the install can change the buttons: ask again.
  function noticeFacts(f) {
    if (!f || !window.app || window.app.state.screen !== "setup") return;
    const key = factsKey(f);
    if (seen !== null && seen !== key) refresh().then(null, function () {});
    seen = key;
  }

  engine.on("facts", noticeFacts);

  // A Setup task has ended: what's installed can have changed.
  engine.on("task", function (t) {
    if (t && t.screen === "setup" && t.state === "ended") refresh().then(null, function () {});
  });

  window.screens.add("setup", {
    draw: draw,
    show: function () {
      const f = window.app && window.app.state ? window.app.state.facts : null;
      seen = f ? factsKey(f) : null;
      return refresh();
    },
    actions: {
      "setup.task": function (name) { return engine.call(name); },
      "setup.play": function () { window.app.go("play"); },
    },
  });
})();
