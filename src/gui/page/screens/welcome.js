// The first launch (spec 6): a welcome page, then setup's own questions one at a time, large, with
// five steps across the top. Every rule is the engine's: the `welcome` call says whether the
// folder can be used, `setup.first` is the setup task, the snapshot says which step it has
// reached and how it ended. This only draws that and sends what the player does.
(function () {
  "use strict";

  const parts = window.parts;
  const engine = window.engine;

  const steps = [
    { id: "server", label: "Server" },
    { id: "version", label: "Version" },
    { id: "game", label: "Game" },
    { id: "extras", label: "Extras" },
    { id: "install", label: "Install" },
  ];

  // What `welcome` last said ({folder_problem}), or null until it has answered.
  let welcome = null;
  // What `setup.facts` last said, for the ending's "what's installed".
  let installed = null;
  // Get started was clicked and the engine hasn't started the task yet.
  let starting = false;

  function redraw() {
    if (window.app) window.app.redraw();
  }

  function ask() {
    return engine.call("welcome").then(function (data) {
      welcome = data && typeof data === "object" ? data : { folder_problem: null };
      redraw();
    });
  }

  function problem() {
    return welcome && welcome.folder_problem ? welcome.folder_problem : null;
  }

  // ---- The welcome page ----

  const needs = [
    "The game: a folder you already have, or a full-client archive",
    "Update files (.ziff), if your game is on an older version",
    "An internet connection for the downloads",
    "A few minutes",
  ];

  // The folder can't be used: a card over the page, with what to do.
  function problemCard(p) {
    return '<div class="error-card first-problem" role="alert" data-key="problem"><div class="error-top"><span class="error-icon">!</span>' +
      '<div class="error-text"><b>' + parts.esc(p.heading) + "</b>\n" + parts.esc(p.text) + "\n" + parts.esc(p.note) + "</div></div>" +
      '<div class="buttons">' + parts.button("Open this folder", "folder.open", { primary: true }) + "</div></div>";
  }

  function welcomePage() {
    const p = problem();
    return (p ? problemCard(p) : "") +
      '<div class="hero" data-key="hero"><div class="hero-icon" aria-hidden="true"></div>' +
      '<h1 class="hero-title">Welcome to ZZZPSTools</h1></div>' +
      parts.section("You'll need", '<ul class="needs">' + needs.map(function (line) {
        return "<li>" + parts.esc(line) + "</li>";
      }).join("") + "</ul>") +
      '<div class="buttons first-buttons">' +
      parts.button("Get started", "welcome.start", { primary: true, off: p !== null || welcome === null || starting }) + "</div>";
  }

  // ---- The steps across the top ----

  // The index of the step the task is at: no step said yet counts as Server, and a task that
  // finished has done them all.
  function currentStep(task) {
    if (task.state === "ended" && task.outcome === "done") return steps.length;
    const at = steps.findIndex(function (step) { return step.id === task.step; });
    return at < 0 ? 0 : at;
  }

  // `over`: the task ended without finishing, so no step is the current one; the step it reached
  // stays marked as where it stopped.
  function stepsRow(current, over) {
    return '<ol class="steps" aria-label="Setup steps">' + steps.map(function (step, i) {
      const done = i < current;
      const here = i === current && !over;
      const reached = i === current && over;
      return '<li class="' + (done ? "done" : here ? "current" : reached ? "reached" : "") + '"' + (here ? ' aria-current="step"' : "") + ">" +
        '<span class="dot-n">' + (done ? "&#x2713;" : String(i + 1)) + "</span>" +
        '<span class="step-name">' + parts.esc(step.label) + "</span></li>";
    }).join("") + "</ol>";
  }

  // ---- During setup ----

  // Before Install only the question shows (with the lines before it), or, while none waits,
  // the newest line with a bar that moves. From Install, the task's lines and progress.
  function working(task, current) {
    const asking = task.state === "asking" && task.question;
    const question = asking ? parts.question(task.question, { cancel: false, large: true }) : "";
    if (current < steps.length - 1) {
      if (asking) return question;
      const lines = task.lines || [];
      const newest = lines.length ? lines[lines.length - 1].text : "";
      return '<div class="first-wait" data-key="wait">' + (newest ? '<div class="ask-text">' + parts.esc(newest) + "</div>" : "") +
        parts.progress(task.progress || { label: "" }, task.progress ? "" : task.waiting) + "</div>";
    }
    return '<div class="section task" data-key="install">' + parts.taskLines(task) +
      (task.state === "asking" ? "" : parts.progress(task.progress || { label: "", done: 0, total: 0 }, task.progress ? "" : task.waiting)) +
      "</div>" + question;
  }

  // ---- The ending ----

  function allSet(task) {
    let html = '<div class="task-end" data-key="end"><div class="outcome done">' + parts.esc(task.end ? task.end.heading : "") + "</div>";
    if (installed && installed.installed) {
      const i = installed.installed;
      html += '<div class="first-installed"><div>' + parts.esc(i.title) + '</div><div class="note">' + parts.esc(i.commits) +
        '</div><div class="note">Game folder: ' + parts.esc(i.folder) + "</div></div>";
    }
    return html + '<div class="buttons">' + parts.button("Go to Play", "welcome.play", { primary: true }) + "</div></div>";
  }

  function ended(task) {
    if (task.outcome === "done") return allSet(task);
    // What happened comes first (the reason is in the lines), then how it ended.
    const lines = parts.taskLines(task);
    return (lines ? '<div class="section task" data-key="lines-box">' + lines + "</div>" : "") + parts.taskEnd(task);
  }

  // ---- The screen ----

  function draw() {
    const task = parts.shownTask("welcome");
    if (!task) return '<div class="first-page">' + welcomePage() + "</div>";
    const current = currentStep(task);
    let body;
    if (task.state === "ended") body = ended(task);
    else body = working(task, current) + parts.cancelUnder(task);
    return '<div class="first-page">' + stepsRow(current, task.state === "ended" && task.outcome !== "done") + body + "</div>";
  }

  // The setup ended well: what's installed, for the ending.
  engine.on("task", function (t) {
    if (!t || t.screen !== "welcome" || t.state !== "ended" || t.outcome !== "done") return;
    engine.call("setup.facts").then(function (data) {
      installed = data && typeof data === "object" ? data : null;
      redraw();
    }, function () {});
  });

  window.screens.add("welcome", {
    draw: draw,
    show: function () {
      welcome = null;
      return ask();
    },
    actions: {
      "welcome.start": function () {
        if (starting) return undefined;
        starting = true;
        redraw();
        return engine.call("setup.first").then(function () {
          starting = false;
        }, function (err) {
          starting = false;
          redraw();
          throw err;
        });
      },
      "folder.open": function () { return engine.call("folder.open"); },
      // The engine ends the first launch (the `first` event) and the page goes on to Play.
      "welcome.play": function () { return engine.call("welcome.done"); },
    },
  });
})();
