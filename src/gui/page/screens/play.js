// The Play screen (spec 7): the banner with what to do after voices changed in the game, the Server
// and Game line, the Servers card (its state, the steps while starting, the stop question, the UID
// box with Kick, the checkboxes, the live audio and logger line), a failed or cancelled run's
// ending, and the latest battle. The engine's `play.facts` says what to show and why a button is
// off; while the `play` task speaks, its snapshot's `run.words` words the banner and the servers
// card (and why Kick and Live audio are off), and otherwise the facts' do. This only draws it, with
// the button labels, and sends what the player does. The latest battle is parts.battleCard, shared
// with Battles.
(function () {
  "use strict";

  const parts = window.parts;
  const engine = window.engine;
  const esc = parts.esc;

  // What `play.facts` last said, or null until it has answered.
  let facts = null;
  // The number of the newest call, so a late reply can't undo a newer one.
  let asked = 0;
  // How many calls are still waiting for the engine.
  let reading = 0;
  // What the footer last said about the servers.
  let seen = null;
  // The ids of the last task seen starting and ending, so a snapshot coming again changes nothing.
  let startSeen = null;
  let endSeen = null;
  // While the servers run and Play shows, the facts are read again every 10 s, so a new battle
  // appears by itself.
  const every = 10000;
  let timer = 0;

  // The UID box: what's typed in it is shared with the Change screens' box (parts.uidText, null
  // until the player types, so the facts' last UID shows), and what `play.uid` said for which text.
  // It's asked a quarter of a second after the last key.
  let whose = null;
  let whoseFor = null;
  let uidAsked = 0;
  const pause = 250;
  let typing = 0;

  // What was just sent, so a second click doesn't send it again: Start servers and game (until the
  // play task speaks or ends), Stop (the task's id) and Stop servers (the task's id, until its
  // phase changes).
  let startSent = false;
  let stopSent = null;
  let quitSent = null;
  // The id of the stop question drawn last; a new one slides in once.
  let askDrawn = null;

  const kickHover = "Kicks the player. Changes are saved when a player is kicked, so this also works as a save.";

  function shown() {
    return !!window.app && window.app.state.screen === "play";
  }

  function latestTask() {
    return window.app && window.app.state ? window.app.state.task : null;
  }

  function serversState() {
    const f = window.app && window.app.state ? window.app.state.facts : null;
    return f && typeof f.servers_state === "string" ? f.servers_state : null;
  }

  function redraw() {
    if (window.app) window.app.redraw();
  }

  function quietly(promise) {
    if (promise) promise.then(null, function () {});
  }

  // The play task while it runs, else null.
  function playRunning() {
    const t = latestTask();
    return t && t.name === "play" && t.state !== "ended" ? t : null;
  }

  // The play task whose `run.words` word the servers card: while it runs once `run` has said its
  // state, and once it has ended with the servers stopped (until servers started from a terminal
  // since say otherwise). Null: the facts' card speaks.
  function speaking() {
    const t = latestTask();
    if (!t || t.name !== "play" || !t.run || !t.run.words) return null;
    if (t.state === "ended" && (t.run.phase !== "stopped" || serversState() === "terminal")) return null;
    return t;
  }

  // The play task's stop question ("The game is still running. Stop the servers anyway?"), while
  // it waits: Play draws it on the servers card. Null otherwise.
  function stopQuestion(t) {
    if (!t || t.name !== "play" || t.state !== "asking" || !t.question || !t.run) return null;
    return t.run.phase === "confirm_stop" ? t.question : null;
  }

  // ---- Asking the engine ----

  function refresh() {
    asked += 1;
    const mine = asked;
    reading += 1;
    const done = function () { reading -= 1; };
    const call = engine.call("play.facts");
    call.then(done, done);
    return call.then(function (reply) {
      if (mine !== asked) return;
      facts = reply && typeof reply === "object" ? reply : null;
      // Whose UID it is can change as players log in.
      if (!typing) askWhose();
      if (shown()) redraw();
    });
  }

  // The box's text: what's typed, else the facts' last UID kicked.
  function boxText() {
    const typed = parts.uidText();
    if (typed !== null) return typed;
    return facts && typeof facts.uid === "string" ? facts.uid : "";
  }

  function empty(text) {
    return text.trim() === "";
  }

  // `play.uid` for the box's text; an empty box says nothing. Refused (nothing set up), it says
  // nothing either.
  function askWhose() {
    uidAsked += 1;
    const mine = uidAsked;
    const text = boxText();
    if (empty(text)) {
      whose = null;
      whoseFor = text;
      return;
    }
    engine.call("play.uid", { uid: text }, { quiet: true }).then(function (reply) {
      if (mine !== uidAsked) return;
      whose = reply && typeof reply.text === "string" ? reply.text : null;
      whoseFor = text;
      if (shown()) redraw();
    }, function () {
      if (mine !== uidAsked) return;
      whose = null;
      whoseFor = text;
      if (shown()) redraw();
    });
  }

  // ---- Drawing ----

  // The Server and Game line: what the facts give.
  function line() {
    let html = "";
    if (facts.server) html += '<span class="muted">Server</span><span>' + esc(facts.server) + "</span>";
    if (facts.game) html += '<span class="muted play-game">Game</span><span>' + esc(facts.game) + "</span>";
    return html ? '<div class="play-panel play-line" data-key="line">' + html + "</div>" : "";
  }

  // The dot before the state: running, the green dot; stopped, the grey ring; starting and
  // stopping, none.
  function dot(t) {
    if (t) {
      const phase = t.run.phase;
      if (phase === "running" || phase === "confirm_stop") return " on";
      return phase === "stopped" ? " stop" : "";
    }
    const s = serversState();
    if (s === null) return "";
    return s === "stopped" ? " stop" : " on";
  }

  // The card's one button, by the words' `button`: Start servers and game, Stop (while starting),
  // Stop servers (while running), or Leave it for next time (while `run` waits for the game to
  // close to put the beta's audio back: a Stop leaves it for the next command).
  function cardButton(button, t) {
    if (button === "leave" && t) {
      return '<span class="push"></span>' + parts.button("Leave it for next time", "play.stop", { arg: t.id, off: stopSent === t.id });
    }
    if (button === "start") {
      const why = facts.start_off || null;
      return '<span class="push"></span>' + parts.button("Start servers and game", "play.start", { primary: true, off: !!why || startSent, title: why });
    }
    if (button === "stop" && t) {
      return '<span class="push"></span>' + parts.button("Stop", "play.stop", { arg: t.id, off: stopSent === t.id });
    }
    if (button === "stop_servers" && t) {
      return '<span class="push"></span>' + parts.button("Stop servers", "play.quit", { primary: true, arg: t.id, off: quitSent === t.id });
    }
    return "";
  }

  // The steps so far while starting: ✓ for done, • for the current one, its line under it.
  function steps(list) {
    if (!Array.isArray(list) || !list.length) return "";
    return '<div class="psteps" data-key="steps">' + list.map(function (s) {
      return '<div class="' + (s.done ? "ok" : "now") + '"><span class="ic">' + (s.done ? "&#x2713;" : "&bull;") + "</span><span>" + esc(s.text) +
        (s.under ? '<span class="under">' + esc(s.under) + "</span>" : "") + "</span></div>";
    }).join("") + "</div>";
  }

  // The stop question on the card: its words, Stop servers (yes) and Keep playing (no), answered
  // as any question is. Stop servers has the mock-up's main look; the focus goes to the engine's
  // default answer (No: Keep playing), so a stray Enter never stops the servers.
  function question(q) {
    const fresh = askDrawn !== q.id;
    askDrawn = q.id;
    const waiting = parts.answering(q.id);
    return '<div class="ask card-ask' + (fresh ? " enter" : "") + '" role="group" data-key="question-' + esc(q.id) + '">' +
      '<div class="ask-text">' + esc(q.label) + '</div><div class="buttons">' +
      parts.button("Stop servers", "question.answer", { primary: true, focus: q.default === true, off: waiting, arg: { question: q.id, value: true } }) +
      parts.button("Keep playing", "question.answer", { focus: q.default !== true, off: waiting, arg: { question: q.id, value: false } }) + "</div></div>";
  }

  // The state line, the steps, the line after a stop, and the stop question.
  function top() {
    const t = speaking();
    const w = (t ? t.run.words : facts.card) || {};
    // The stopped card's line goes under it, as in the mock-up; any other note is beside the state.
    const under = w.button === "start";
    let html = '<div class="pline" data-key="state"><span class="pstate' + dot(t) + '">' + esc(w.state) + "</span>" +
      (w.note && !under ? '<span class="small muted">' + esc(w.note) + "</span>" : "") + cardButton(w.button, t) + "</div>";
    html += steps(w.steps);
    if (w.note && under) html += '<div class="pnote" data-key="note">' + esc(w.note) + "</div>";
    const q = stopQuestion(latestTask());
    if (q) html += question(q);
    return { html: html, words: w };
  }

  // Why Kick and Live audio are off, or null: the run's words while it speaks (they know when it's
  // starting or stopping), else the facts'.
  function kickOff() {
    const t = speaking();
    return (t ? t.run.words.kick_off : facts.kick_off) || null;
  }

  function liveOff() {
    const t = speaking();
    return (t ? t.run.words.live_off : facts.live_off) || facts.live_never || null;
  }

  // Player UID, the box, whose UID it is, Kick; Battle logs folder and ZZZ Combat Analytics ↗ (not
  // on Upstream remielle).
  function uidLine() {
    const text = boxText();
    const words = whoseFor === text && whose ? whose : "";
    const why = kickOff();
    const off = !!why || empty(text);
    let html = '<label class="plabel" for="play-uid">Player UID</label>' +
      '<input id="play-uid" class="field" type="text" spellcheck="false" autocomplete="off" inputmode="numeric" data-key="uid-box"' +
      ' data-play-uid data-submit="play.kick" value="' + esc(text) + '">' +
      '<span class="small muted" data-key="whose">' + esc(words) + "</span>" +
      parts.button("Kick", "play.kick", { off: off, title: why || kickHover });
    if (!facts.upstream) {
      html += '<span class="push"></span>' + parts.button("Battle logs folder", "play.logs") +
        '<button type="button" class="link" data-act="play.site">ZZZ Combat Analytics &#x2197;</button>';
    }
    return '<div class="pline puid" data-key="uid">' + html + "</div>";
  }

  // Live audio's tick: the run's own while the play task runs (it switches at once with `a`), else
  // the facts'.
  function liveOn() {
    const t = playRunning();
    if (t && t.run && typeof t.run.live_on === "boolean") return t.run.live_on;
    return !!(facts.checks && facts.checks.live);
  }

  // Show server console, Save server logs, and Live audio when it's set up; greyed with the
  // facts' words (Live audio's with the run's while it speaks).
  function checks() {
    const c = facts.checks;
    if (!c) return "";
    let html = parts.check("Show server console", "play.check", !!c.console, { off: !!facts.checks_off, title: facts.checks_off, arg: "console" }) +
      parts.check("Save server logs", "play.check", !!c.logs, { off: !!facts.checks_off, title: facts.checks_off, arg: "logs" });
    if (c.live !== null && c.live !== undefined) {
      const why = liveOff();
      html += parts.check("Live audio", "play.check", liveOn(), { off: !!why, title: why, arg: "live" });
    }
    return '<div class="pchecks" data-key="checks">' + html + "</div>";
  }

  // The banner, at the top of the page while the servers run with live audio in: what's left to do
  // after voices changed in the game (a voice language added, or the game's own voices put over
  // live's). Its title, the numbered steps, and the tip under them. The run sets one at a time.
  function banner(w) {
    const b = w.replaced || w.language;
    if (!b) return "";
    return '<section class="play-banner" role="alert" data-key="banner">' +
      '<div class="warn-note"><span class="ic">!</span><span>' + esc(b.title) + "</span></div>" +
      '<div class="psteps">' + b.steps.map(function (step, i) {
        return '<div><span class="ic">' + (i + 1) + ".</span><span>" + esc(step) + "</span></div>";
      }).join("") + "</div>" +
      (b.tip ? '<div class="banner-tip">' + esc(b.tip) + "</div>" : "") + "</section>";
  }

  // The logger's line and live audio's, with Put it in now.
  function extra(w) {
    if (!w.logger && !w.live) return "";
    return '<div class="pline pextra" data-key="extra">' +
      (w.logger ? '<span class="muted">' + esc(w.logger) + "</span>" : "") +
      (w.live ? '<span class="muted">' + esc(w.live) + "</span>" + parts.button("Put it in now", "play.now") : "") + "</div>";
  }

  // A play run that failed or was cancelled: its reasons (the engine's pick of its lines) and its
  // ending in the engine's words, drawn with the parts every screen draws an ended task with, until
  // the next task or its Done.
  function ending() {
    const t = parts.shownTask("play");
    if (!t || t.name !== "play" || t.state !== "ended" || (t.outcome !== "failed" && t.outcome !== "cancelled")) return "";
    const reasons = Array.isArray(t.reasons) ? t.reasons : [];
    return '<section class="play-panel play-end" data-key="ending-' + esc(t.id) + '" aria-label="' + esc(t.title) + '">' +
      parts.taskLines({ lines: reasons }) + parts.taskEnd(t) + "</section>";
  }

  function latest() {
    const l = facts.latest;
    if (!l || !l.card) return "";
    return parts.battleCard(l.card, { open: true, isNew: !!l.new, whole: true });
  }

  function draw() {
    if (!facts) return '<div class="page play-page"><div class="note" data-key="loading">Loading…</div></div>';
    const head = top();
    return '<div class="page play-page">' + banner(head.words) + line() +
      '<section class="play-panel" data-key="servers" aria-label="Servers"><h4 data-key="title">Servers</h4>' +
      head.html + '<div class="psep" data-key="sep"></div>' + uidLine() + checks() + extra(head.words) + "</section>" +
      ending() + latest() + "</div>";
  }

  // ---- What the player does ----

  // Typing in the UID box: Kick follows the box at once; whose UID it is, once the typing pauses.
  document.addEventListener("input", function (e) {
    const field = e.target;
    if (!field || !field.hasAttribute || !field.hasAttribute("data-play-uid") || !shown()) return;
    parts.setUid(field.value);
    redraw();
    clearTimeout(typing);
    typing = setTimeout(function () {
      typing = 0;
      askWhose();
    }, pause);
  });

  // A checkbox saved at once (the engine refuses it while the servers run), then the facts again.
  function choose(arg) {
    return engine.call("play.choose", arg).then(function () { return refresh(); });
  }

  const actions = {
    "play.start": function () {
      if (startSent || !facts || facts.start_off) return undefined;
      startSent = true;
      redraw();
      return engine.call("play").then(null, function (err) {
        startSent = false;
        redraw();
        throw err;
      });
    },
    // Stop while starting (the task stops at once), and Leave it for next time (the wait for the
    // game to close ends, the audio left for the next command): the task's Stop.
    "play.stop": function (id) {
      if (stopSent === id) return undefined;
      stopSent = id;
      redraw();
      return engine.call("task.stop", { task: id }).then(null, function (err) {
        if (stopSent === id) stopSent = null;
        redraw();
        throw err;
      });
    },
    // Stop servers while running: the terminal's q, which asks only when the game is open.
    "play.quit": function (id) {
      if (quitSent === id) return undefined;
      quitSent = id;
      redraw();
      return engine.call("play.key", { key: "q" }).then(null, function (err) {
        if (quitSent === id) quitSent = null;
        redraw();
        throw err;
      });
    },
    // Put it in now: the terminal's v.
    "play.now": function () { return engine.call("play.key", { key: "v" }); },
    "play.check": function (name) {
      if (!facts || !facts.checks) return undefined;
      if (name === "live") {
        // While the servers run from this window, Live audio switches at once, as `a` does.
        if (playRunning()) return engine.call("play.key", { key: "a" });
        return choose({ live: !liveOn() });
      }
      if (name !== "console" && name !== "logs") return undefined;
      const arg = {};
      arg[name] = !facts.checks[name];
      return choose(arg);
    },
    // Kick, or Enter in the box: off as the button is.
    "play.kick": function () {
      const text = boxText();
      if (!facts || kickOff() || empty(text)) return undefined;
      return engine.call("play.kick", { uid: text });
    },
    "play.logs": function () { return engine.call("play.logs"); },
    "play.site": function () { return engine.call("play.site"); },
    // The latest battle, clicked anywhere: it opens on Battles.
    "battle.press": function (key) {
      if (typeof key === "string" && window.app) window.app.go("battles", { battle: key });
    },
  };

  // ---- When to read the facts again ----

  // The servers start or stop.
  engine.on("facts", function (f) {
    if (!f || !shown()) return;
    const now = typeof f.servers_state === "string" ? f.servers_state : null;
    if (now !== seen) {
      seen = now;
      quietly(refresh());
    }
  });

  engine.on("task", function (t) {
    if (!t) return;
    // Start's guard ends once the play task speaks or ends; Stop servers' once its phase moves on.
    if (startSent && t.name === "play" && (t.run || t.state === "ended")) startSent = false;
    if (quitSent !== null && (t.id !== quitSent || !t.run || t.run.phase !== "running")) quitSent = null;
    // A task starts (Start servers and game goes off) or ends (what's installed, and the latest
    // battle, can have changed).
    if (t.state === "ended") {
      if (t.id === endSeen) return;
      endSeen = t.id;
    } else {
      if (t.id === startSeen) return;
      startSeen = t.id;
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
      // A slow read isn't piled on by the next tick.
      if (reading > 0) return;
      const s = serversState();
      if (s === "here" || s === "terminal") quietly(refresh());
    }, every);
  }

  window.screens.add("play", {
    draw: draw,
    show: function () {
      seen = serversState();
      startTimer();
      quietly(refresh());
    },
    // The play task's stop question is drawn on the servers card, not in the box over the window.
    ownsQuestion: function (q, task) { return stopQuestion(task) !== null; },
    actions: actions,
  });
})();
