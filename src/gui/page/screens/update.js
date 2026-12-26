// The Update screen (spec 9): what's installed, what's available, an older commit, other servers
// and Go back. The engine's `update.facts` call says what to show, in its own words, and why the
// buttons are off; `update.commits` reads the older commits. This only draws that and sends what
// the player does. Update and Roll back are the engine's tasks.
(function () {
  "use strict";

  const parts = window.parts;
  const engine = window.engine;
  const esc = parts.esc;

  // What `update.facts` last said, or null until it has answered.
  let facts = null;
  // The last `update.facts` was refused (its card is showing) and there's nothing to show yet.
  let refused = false;
  // The number of the newest call, so a late reply can't undo a newer one.
  let asked = 0;
  // What the footer last said about the servers and the task, so the facts are asked again
  // only when the buttons' state can have changed.
  let seen = null;
  // The checked words move on: the facts are asked again every minute while the screen shows.
  const minute = 60000;
  let timer = 0;

  // An older commit's list: open or not, what `update.commits` last said, and its own call count.
  const older = { open: false, loading: false, rows: [], more: false, next: null, problem: null, asked: 0 };
  // The commits whose details are showing, by id.
  let opened = {};

  function redraw() {
    if (window.app) window.app.redraw();
  }

  function shown() {
    return !!window.app && window.app.state.screen === "update";
  }

  function refresh() {
    asked += 1;
    const mine = asked;
    return engine.call("update.facts").then(function (data) {
      if (mine !== asked) return;
      facts = data && typeof data === "object" ? data : null;
      refused = false;
      redraw();
    }, function (err) {
      if (mine === asked) {
        refused = true;
        redraw();
      }
      throw err;
    });
  }

  function quietly(promise) {
    promise.then(null, function () {});
  }

  // ---- An older commit's list ----

  function closeOlder() {
    older.open = false;
    older.loading = false;
    older.rows = [];
    older.more = false;
    older.next = null;
    older.problem = null;
    older.asked += 1;
  }

  // `count` null: the engine's first page.
  function loadCommits(count) {
    older.asked += 1;
    const mine = older.asked;
    older.loading = true;
    redraw();
    return engine.call("update.commits", count === null ? null : { count: count }).then(function (data) {
      if (mine !== older.asked) return;
      const d = data && typeof data === "object" ? data : {};
      older.loading = false;
      older.rows = Array.isArray(d.rows) ? d.rows : [];
      older.more = d.more === true;
      older.next = typeof d.next === "number" ? d.next : null;
      older.problem = d.problem || null;
      redraw();
    }, function (err) {
      if (mine === older.asked) {
        older.loading = false;
        redraw();
      }
      throw err;
    });
  }

  // ---- Drawing ----

  function busy() {
    return facts && facts.busy ? facts.busy : null;
  }

  // A section with a key, so a line appearing above it (the servers starting) leaves it, and
  // what's typed in it, as it is.
  function section(key, title, html) {
    if (!html) return "";
    return '<section class="section" data-key="' + key + '">' + (title ? "<h4>" + esc(title) + "</h4>" : "") + html + "</section>";
  }

  // A warning in the engine's words, and its reason in grey under it.
  function warning(text, reason) {
    return '<div class="warn-note"><span class="ic">!</span><div>' + esc(text) +
      (reason ? '<div class="note">' + esc(reason) + "</div>" : "") + "</div></div>";
  }

  // The checked words, or that a check runs, and Check now. While there's nothing to show yet
  // the line under the heading says a check runs, so the heading doesn't say it too.
  function head() {
    const below = facts.set_up !== false && !facts.screen && !facts.waiting;
    const words = facts.checking && !below ? "Checking for updates…" : facts.checked;
    const check = parts.button("Check now", "update.check", { off: !!facts.check_off || !!facts.checking, title: facts.check_off || null });
    return (words ? '<span class="note push">' + esc(words) + "</span>" : '<span class="push"></span>') + check;
  }

  function servers() {
    if (!facts.busy || facts.servers === "stopped") return "";
    return '<div class="task-note" data-key="busy">' + esc(facts.busy) + "</div>" +
      (facts.servers === "here" ? '<div class="buttons" data-key="busy-play">' + parts.button("Go to Play", "update.play") + "</div>" : "");
  }

  function notSetUp() {
    return section("installed", "Installed", parts.row("ZZZPSTools isn't set up yet.", null, parts.button("Go to Setup", "update.setup", { primary: true })));
  }

  // No screen yet: what the check waits for, or a check that runs.
  function noScreenYet() {
    if (facts.waiting) return section("waiting", null, '<div class="task-note">' + esc(facts.waiting) + "</div>");
    return section("waiting", null, parts.progress({ label: "Checking for updates…" }));
  }

  // A commit: its title; date · version · short id, and Show details when it has more to say.
  function commitRow(c, controls) {
    const open = !!opened[c.id] && !!c.details;
    let note = [c.date, c.version, c.short].filter(Boolean).map(esc).join(" · ");
    if (c.details) {
      note += (note ? " · " : "") + '<button type="button" class="link" aria-expanded="' + (open ? "true" : "false") + '"' +
        ' data-act="update.details" data-arg="' + esc(JSON.stringify(c.id)) + '">' + (open ? "Hide details" : "Show details") + "</button>";
    }
    return '<div class="row commit" data-key="commit-' + esc(c.id) + '"><div class="row-text">' + esc(c.title) +
      '<div class="note copy">' + note + "</div>" + (open ? '<div class="details">' + esc(c.details) + "</div>" : "") + "</div>" +
      (controls ? '<div class="row-controls">' + controls + "</div>" : "") + "</div>";
  }

  // ZZZPSTools itself: a newer release, and Update ZZZPSTools (off while a task or the servers
  // run), or the download page when ZZZPSTools can't install that release itself.
  function tool(screen) {
    const t = screen && screen.tool;
    if (!t || typeof t !== "object") return "";
    const updates = t.call === "update.tool";
    const why = updates ? busy() : null;
    return section("tool", "ZZZPSTools", parts.row(t.title, null,
      parts.button(t.button, "update.tool", { primary: updates, off: why !== null, title: why, arg: t.call })));
  }

  function installed(screen) {
    const i = screen.installed;
    let html = "";
    if (i) {
      html += '<div class="row"><div class="row-text">' + esc(i.title) + '<div class="note copy">' + esc(i.commits) + "</div>" +
        (i.note ? '<div class="note">' + esc(i.note) + "</div>" : "") + "</div></div>";
    }
    if (screen.failed) html += warning(screen.failed, null);
    if (screen.problem) html += warning(screen.problem.text, screen.problem.reason);
    return section("installed", "Installed", html);
  }

  // One row of Available: its button starts the update it offers, or goes to Setup for a game
  // and server on different versions. A row's commit sits under it, indented.
  function availableRow(row) {
    const why = busy();
    let controls = "";
    if (row.button && row.kind === "mismatch") controls = parts.button(row.button, "update.setup", { primary: true });
    else if (row.button) controls = parts.button(row.button, "update.pick", { primary: true, off: why !== null, title: why, arg: row.pick || null });
    let html = parts.row(row.title, row.note, controls);
    if (row.commit) html += '<div class="newest">' + commitRow(row.commit, "") + "</div>";
    return html;
  }

  function olderHead(off, open) {
    const button = open
      ? parts.button("Minimize", "update.minimize")
      : parts.button("Choose…", "update.choose", { off: off !== null, title: off });
    return '<div class="row older-head' + (open ? " open" : "") + '"><div class="row-text">An older commit' +
      '<div class="note">Pick an earlier version of the server.</div></div><div class="row-controls">' + button + "</div></div>";
  }

  // The older commits, Show more commits, and a box for a commit ID. Only Install and Use are off
  // while something runs.
  function olderList() {
    const why = busy();
    let html = '<div class="older-list" data-key="older-list">';
    html += older.rows.map(function (c) {
      return commitRow(c, parts.button("Install", "update.install", { off: why !== null, title: why, arg: c.id }));
    }).join("");
    if (older.loading) html += '<div class="bar moving" role="progressbar" data-key="loading"><i></i></div>';
    else if (older.more && older.next !== null) html += '<div class="more" data-key="more"><button type="button" class="link" data-act="update.more">Show more commits</button></div>';
    if (older.problem) html += '<div data-key="problem">' + warning(older.problem, null) + "</div>";
    html += '<div class="field-row typed" data-key="typed"><input class="field" type="text" spellcheck="false" autocomplete="off"' +
      ' placeholder="Or type a commit ID (7 or more characters)" aria-label="Or type a commit ID (7 or more characters)"' +
      (why === null ? ' data-submit="update.use"' : "") + ">" + parts.button("Use", "update.use", { off: why !== null, title: why }) + "</div>";
    return html + "</div>";
  }

  function available(screen) {
    const rows = Array.isArray(screen.available) ? screen.available : [];
    if (!rows.length) return "";
    const off = screen.older && screen.older.off ? screen.older.off : null;
    const open = older.open && off === null;
    return section("available", "Available", rows.map(availableRow).join("") + olderHead(off, open) + (open ? olderList() : ""));
  }

  function others() {
    const list = Array.isArray(facts.others) ? facts.others : [];
    return section("others", "Other servers", list.map(function (o) {
      return parts.row(o.title, o.note, parts.button(o.button, "update.setup"));
    }).join(""));
  }

  function goBack(screen) {
    const b = screen.back;
    if (!b) return "";
    if (b.can) {
      const why = busy();
      return section("back", "Go back", parts.row(b.title, b.note, parts.button(b.button, "update.rollback", { off: why !== null, title: why })));
    }
    return section("back", "Go back", b.reason ? '<div class="note">' + esc(b.reason) + "</div>" : "");
  }

  function draw() {
    let html = '<div class="page update-page"><div class="page-head"><h3>Update</h3>';
    const task = parts.shownTask("update");
    if (task) {
      // A finished update or roll back can lead straight on to Play; Update ZZZPSTools reopens the window.
      const play = task.state === "ended" && task.outcome === "done" && task.name !== "update.tool" ? parts.button("Go to Play", "update.play") : "";
      return html + "</div>" + parts.taskView(task, { end: play }) + "</div>";
    }
    if (!facts) {
      if (refused) return html + '<span class="push"></span>' + parts.button("Check now", "update.check") + "</div></div>";
      return html + '</div><div class="note">Loading…</div></div>';
    }
    html += head() + "</div>" + servers();
    if (facts.set_up === false) return html + tool(facts.screen) + notSetUp() + "</div>";
    const screen = facts.screen;
    if (!screen || typeof screen !== "object") return html + noScreenYet() + "</div>";
    return html + tool(screen) + installed(screen) + available(screen) + others() + goBack(screen) + "</div>";
  }

  // ---- When to ask again ----

  // What in the footer's facts can change what Update shows: the servers, a task, the install.
  function factsKey(f) {
    return [f.servers_state, f.task === null || f.task === undefined ? "free" : "busy", f.set_up, f.upstream].join("|");
  }

  // A change to the servers, a task or the install can change the buttons: ask again.
  function noticeFacts(f) {
    if (!f || !shown()) return;
    const key = factsKey(f);
    if (seen !== null && seen !== key) quietly(refresh());
    seen = key;
  }

  engine.on("facts", noticeFacts);

  // A check has ended.
  engine.on("update", function () {
    if (shown()) quietly(refresh());
  });

  // The id of the last Update task whose end was seen, so its snapshot coming again changes nothing.
  let endSeen = null;

  // An Update task has ended: what's installed and available can have changed, so the list of
  // older commits closes, to be read afresh. One that ended with nothing changed (Pick another
  // commit, say) leaves the list open as it was, rows and all, so Done goes back to it.
  engine.on("task", function (t) {
    if (!t || t.screen !== "update" || t.state !== "ended") return;
    if (t.id !== endSeen) {
      endSeen = t.id;
      const unchanged = t.outcome === "cancelled" && !!t.end && !!t.end.unchanged;
      if (older.open && !unchanged) closeOlder();
    }
    if (shown()) quietly(refresh());
  });

  function startTimer() {
    clearInterval(timer);
    timer = setInterval(function () {
      if (!shown()) {
        clearInterval(timer);
        timer = 0;
        return;
      }
      quietly(refresh());
    }, minute);
  }

  window.screens.add("update", {
    draw: draw,
    show: function () {
      const f = window.app && window.app.state ? window.app.state.facts : null;
      seen = f ? factsKey(f) : null;
      closeOlder();
      opened = {};
      startTimer();
      return refresh();
    },
    actions: {
      "update.check": function () { return engine.call("update.check").then(refresh); },
      "update.pick": function (pick) { return engine.call("update", pick ? { pick: pick } : null); },
      "update.install": function (id) { return engine.call("update", { commit: id }); },
      "update.use": function (_, element) {
        const row = element && element.closest ? element.closest(".typed") : null;
        const box = row ? row.querySelector("input.field") : null;
        return engine.call("update.typed", { commit: box ? box.value : "" });
      },
      "update.rollback": function () { return engine.call("rollback"); },
      "update.tool": function (call) { return engine.call(call === "update.tool" ? "update.tool" : "release.open"); },
      "update.choose": function () {
        older.open = true;
        older.rows = [];
        older.problem = null;
        return loadCommits(null);
      },
      "update.minimize": function () {
        closeOlder();
        redraw();
      },
      "update.more": function () {
        if (older.loading || older.next === null) return undefined;
        return loadCommits(older.next);
      },
      "update.details": function (id) {
        opened[id] = !opened[id];
        redraw();
      },
      "update.setup": function () { window.app.go("setup"); },
      "update.play": function () { window.app.go("play"); },
    },
  });
})();
