// The shared parts every screen draws with (spec 3.3). Each function returns HTML text.
//
// A part that can be clicked carries data-act="<action>" and maybe data-arg="<JSON>"; app.js has
// one click listener that runs the action with the arg. Text given to a part is escaped; an
// argument named `html` or `controls` is put in as it is.
//
// The question, the question box and the task view keep a little memory of their own: what's picked, ticked or
// typed, which question is showing and what was just clicked. So a redraw keeps what the player
// did and never replays an animation: a question slides in once when its id is new, and a
// choice or a ticked box pops once, on the draw right after the click.
//
// The battle card (battleCard, with pic for its pictures) is shared by Battles and Play.
//
// The Change screens share uidBar (the Player UID box, whose text Play's box shares too), chips,
// idBox, tileGrid, changeRow, worn, statLine (a disc's main stat or a substat) and spans (the game's
// own text, in its colours).
//
// Classes for a screen's layout (parts.css): <div class="page"> around its content,
// <div class="page-head"><h3>Title</h3>...</div> for its heading, then sections; .push pushes
// what follows to the right; .note, .muted and .link for grey notes and gradient links.
(function () {
  "use strict";

  const escapes = { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" };

  function esc(text) {
    if (text === null || text === undefined) return "";
    return String(text).replace(/[&<>"']/g, function (c) { return escapes[c]; });
  }

  // data-act and data-arg for a clickable part, or nothing when there's no action.
  function act(name, arg) {
    if (!name) return "";
    let html = ' data-act="' + esc(name) + '"';
    if (arg !== undefined) html += ' data-arg="' + esc(JSON.stringify(arg)) + '"';
    return html;
  }

  function hover(title) {
    return title ? ' title="' + esc(title) + '"' : "";
  }

  // What the parts remember between draws.
  const memory = {
    // The last click: {key, at}. A box it ticked, or a choice it picked, pops once.
    clicked: null,
    // The id of the question drawn last; a new one slides in.
    question: null,
    // The choice picked in the showing question: {question, index}.
    picked: null,
    // The ticks in the showing question: {question, states}.
    toggles: null,
    // What's typed in a box, by its data-input key.
    texts: {},
    // The question answered, while the engine takes the answer; its buttons are off meanwhile.
    sent: null,
    // The question whose Browse… call is pending; its Browse… is off meanwhile, so a second click
    // can't ask for a second picker.
    browsing: null,
    // The task whose Stop is being confirmed.
    stopAsked: null,
    // The task whose Stop was sent, until the engine says it is stopping.
    stopSent: null,
    // The id of the task the player put away with Back.
    putAway: null,
  };

  function clickKey(name, argText) {
    return name + " " + (argText === null || argText === undefined ? "" : argText);
  }

  // True once, on the first draw of a part the last click turned on.
  function popsNow(name, arg, on) {
    const last = memory.clicked;
    if (!on || !last || Date.now() - last.at > 2000) return false;
    if (last.key !== clickKey(name, arg === undefined ? undefined : JSON.stringify(arg))) return false;
    memory.clicked = null;
    return true;
  }

  // ---- Small parts ----

  // options: {primary, off, title, arg, focus}. An off button can't be clicked; `title` is its hover
  // text; `focus`: in a question drawn in the page, this button takes the focus when it appears.
  function button(label, action, options) {
    const o = options || {};
    const cls = "btn" + (o.primary ? " primary" : "") + (o.off ? " off" : "");
    return '<button type="button" class="' + cls + '"' + (o.off ? ' aria-disabled="true"' : act(action, o.arg)) +
      hover(o.title) + (o.focus ? " data-focus" : "") + ">" + esc(label) + "</button>";
  }

  // A checkbox. options: {off, title, arg}.
  function check(label, action, on, options) {
    const o = options || {};
    const pops = !o.off && popsNow(action, o.arg, on);
    const cls = "chk" + (on ? " on" : "") + (o.off ? " off" : "") + (pops ? " pop" : "");
    return '<button type="button" role="checkbox" aria-checked="' + (on ? "true" : "false") + '" class="' + cls + '"' +
      (o.off ? ' aria-disabled="true"' : act(action, o.arg)) + hover(o.title) +
      '><span class="box">' + (on ? "&#x2713;" : "") + "</span><span>" + esc(label) + "</span></button>";
  }

  // A segmented choice. `values` holds strings, or {value, label}; the action gets the value.
  // options: {off, title}.
  function seg(values, current, action, options) {
    const o = options || {};
    const items = (values || []).map(function (v) {
      const plain = v === null || typeof v !== "object";
      const value = plain ? v : v.value;
      const label = plain ? v : v.label;
      const on = value === current;
      const clickable = !o.off && !on;
      return '<button type="button" aria-pressed="' + (on ? "true" : "false") + '"' + (on ? ' class="on"' : "") +
        (clickable ? act(action, value) : (o.off ? ' aria-disabled="true"' : "")) + ">" + esc(label) + "</button>";
    });
    return '<div class="seg' + (o.off ? " off" : "") + '" role="group"' + hover(o.title) + ">" + items.join("") + "</div>";
  }

  function section(title, html) {
    return '<section class="section">' + (title ? "<h4>" + esc(title) + "</h4>" : "") + (html || "") + "</section>";
  }

  // A line of a section: its text, a grey note under it (or none), and its controls on the right.
  function row(text, note, controls) {
    return '<div class="row"><div class="row-text">' + esc(text) +
      (note ? '<div class="note">' + esc(note) + "</div>" : "") + "</div>" +
      (controls ? '<div class="row-controls">' + controls + "</div>" : "") + "</div>";
  }

  // Buttons from a list: HTML text as it is, or {label, act, arg, primary, off, title}.
  function buttonList(list) {
    return (list || []).map(function (b) {
      return typeof b === "string" ? b : button(b.label, b.act, b);
    }).join("");
  }

  function placeholder(label) {
    return '<div class="blank">' + esc(label + " isn't built yet. It comes in a later piece.") + "</div>";
  }

  // ---- Progress ----

  // p: {label, done, total, unit, percent?, text?}; its words (sizes, counts, speed) come from the
  // engine. With a percent it's a real bar; without one the total isn't known, so the bar cycles
  // left to right. `waiting` is the engine's "8 s so far" for a task with no progress yet.
  function progress(p, waiting) {
    if (!p) return "";
    const known = typeof p.percent === "number";
    const said = p.text || waiting || "";
    let html = '<div class="progress" data-key="progress">';
    if (p.label) html += '<div class="step">' + esc(p.label) + "</div>";
    if (known) {
      const width = Math.max(0, Math.min(100, p.percent));
      html += '<div class="bar" role="progressbar" aria-valuemin="0" aria-valuemax="100" aria-valuenow="' + width +
        '"><i style="width:' + width + '%"></i></div>';
    } else {
      html += '<div class="bar moving" role="progressbar"><i></i></div>';
    }
    if (said) html += '<div class="progress-text">' + esc(said) + "</div>";
    // The step inside it (a .ziff apply's checking, say), in smaller words under the bar.
    if (p.step) {
      const stepWords = [p.step.label, p.step.text].filter(Boolean).join(" · ");
      if (stepWords) html += '<div class="progress-step">' + esc(stepWords) + "</div>";
    }
    return html + "</div>";
  }

  // ---- Questions ----

  // A question from the engine (spec 3.5): yes_no, choose, text or toggles, each with Cancel.
  // The answer goes to the engine as `answer`: {question, kind: "answer", value} or
  // {question, kind: "cancel"}.
  function questionParts(q, options) {
    const o = options || {};
    const fresh = memory.question !== q.id;
    if (fresh) {
      memory.question = q.id;
      memory.picked = null;
      memory.toggles = null;
      memory.sent = null;
      memory.browsing = null;
      Object.keys(memory.texts).forEach(function (key) {
        if (key.indexOf("question-") === 0) delete memory.texts[key];
      });
    }
    const waiting = memory.sent === q.id;
    let body = "";
    let main = "";
    if (q.kind === "yes_no") {
      // The default first, and primary.
      const yes = button("Yes", "question.answer", { primary: q.default === true, off: waiting, arg: { question: q.id, value: true } });
      const no = button("No", "question.answer", { primary: q.default !== true, off: waiting, arg: { question: q.id, value: false } });
      main = q.default === true ? yes + no : no + yes;
    } else if (q.kind === "choose") {
      const picked = memory.picked && memory.picked.question === q.id ? memory.picked.index : q.default;
      const notes = q.choice_notes || [];
      body = '<div class="choices" role="radiogroup">' + (q.choices || []).map(function (choice, i) {
        const arg = { question: q.id, index: i };
        const on = i === picked;
        const cls = "choice" + (on ? " on" : "") + (waiting ? " off" : "") + (popsNow("question.pick", arg, on) ? " pop" : "");
        return '<button type="button" role="radio" aria-checked="' + (on ? "true" : "false") + '" class="' + cls + '"' +
          (waiting ? ' aria-disabled="true"' : act("question.pick", arg)) + ">" + esc(choice) +
          (notes[i] ? '<span class="note">' + esc(notes[i]) + "</span>" : "") + "</button>";
      }).join("") + "</div>";
      const usable = typeof picked === "number" && picked >= 0 && picked < (q.choices || []).length;
      main = button("Continue", "question.answer", { primary: true, off: waiting || !usable, arg: { question: q.id, value: picked } });
    } else if (q.kind === "text") {
      const key = "question-" + q.id;
      const value = key in memory.texts ? memory.texts[key] : (q.default === null || q.default === undefined ? "" : q.default);
      const field = '<input class="field" type="text" spellcheck="false" autocomplete="off" data-input="' + esc(key) + '"' +
        ' data-submit="question.text"' + ' data-arg="' + esc(JSON.stringify({ question: q.id })) + '"' +
        ' aria-label="' + esc(q.label) + '" value="' + esc(value) + '"' + (waiting ? " disabled" : "") + ">";
      // A file or folder question has Browse… beside its box; the engine opens Windows' picker.
      // data-drop marks the area a drop shows it can take (app.js); the line under it says so.
      body = q.path
        ? '<div class="field-row" data-drop="' + esc(q.id) + '">' + field + button("Browse…", "question.browse", { off: waiting || memory.browsing === q.id, arg: { question: q.id } }) + "</div>" +
          '<div class="note">' + (q.path === "folder" ? "Or drop the folder onto the window." : "Or drop the file onto the window.") + "</div>"
        : field;
      main = button("OK", "question.text", { primary: true, off: waiting, arg: { question: q.id } });
    } else if (q.kind === "toggles") {
      const items = q.items || [];
      if (!memory.toggles || memory.toggles.question !== q.id) {
        memory.toggles = { question: q.id, states: items.map(function (item) { return !!item.checked; }) };
      }
      const states = memory.toggles.states;
      body = '<div class="toggles">' + items.map(function (item, i) {
        return check(item.label, "question.toggle", states[i], { off: waiting, arg: { question: q.id, index: i } });
      }).join("") + "</div>";
      main = button("Continue", "question.answer", { primary: true, off: waiting, arg: { question: q.id, value: states.slice() } });
    }
    // The engine's line under the question, in grey.
    if (q.note) body = '<div class="note">' + esc(q.note) + "</div>" + body;
    // A kind this page doesn't know yet still shows its words, and can be cancelled.
    return {
      fresh: fresh,
      words: q.kind === "toggles" ? q.title : q.label,
      body: body,
      buttons: main + (o.cancel === false ? "" : button("Cancel", "question.cancel", { off: waiting, arg: { question: q.id } })),
    };
  }

  // The lines said since the question's last answer (the engine's `before`), in grey and
  // scrolling, newest at the bottom; nothing when there are none.
  function beforeLines(q) {
    const lines = Array.isArray(q.before) ? q.before : [];
    if (!lines.length) return "";
    return '<div class="qbox-lines" data-key="before" data-stick="bottom">' + lines.map(function (line) {
      return "<div>" + esc(line.text) + "</div>";
    }).join("") + "</div>";
  }

  // The question in a box of its own on the page (the first launch uses this).
  // options: {cancel: false} leaves out its own Cancel (the first launch has one under everything),
  // {large: true} draws it bigger.
  function question(q, options) {
    if (!q) return "";
    const o = options || {};
    const p = questionParts(q, o);
    return '<div class="ask' + (o.large ? " large" : "") + (p.fresh ? " enter" : "") + '" role="group" data-key="question-' + esc(q.id) + '">' +
      beforeLines(q) + '<div class="ask-text">' + esc(p.words) + "</div>" + p.body +
      '<div class="buttons">' + p.buttons + "</div></div>";
  }

  // A task's question in a box over the whole window: the shade (dimmed and blurred, and a click
  // on it does nothing), then the task's title, the lines since its last answer in grey, and the
  // question with its answers and Cancel. The box slides in once per new question.
  function questionBox(task) {
    const q = task && task.state === "asking" ? task.question : null;
    if (!q) return "";
    const p = questionParts(q);
    return '<div class="shade ask-shade" data-key="ask-shade"><div class="qbox' + (p.fresh ? " enter" : "") +
      '" role="dialog" aria-modal="true" aria-label="' + esc(task.title) + '" data-key="question-' + esc(q.id) + '">' +
      '<div class="qbox-title">' + esc(task.title) + "</div>" +
      beforeLines(q) +
      '<div class="ask-text">' + esc(p.words) + "</div>" + p.body +
      '<div class="buttons">' + p.buttons + "</div></div></div>";
  }

  // ---- The task view ----

  const icons = { info: "·", success: "✓", warning: "!", failure: "✕" };
  const marks = { success: "success", warning: "warn", failure: "fail" };

  // A task (the engine's snapshot): its title, its lines, the current step and progress, its
  // Stop (asked first), how it ended and what can be done next. Every word of Stop and of the
  // ending comes from the snapshot (task.stop and task.end). Its question is not drawn here:
  // questionBox shows it over the window. options.end is HTML put with the ending's buttons, a
  // screen's own.
  function taskView(task, options) {
    if (!task) return "";
    const o = options || {};
    const s = stopState(task);

    // Each block has a key, so a line added above the question leaves the question as it is.
    let html = '<div class="task-head" data-key="head"><span class="task-title">' + esc(task.title) + "</span>";
    if (s.going && !s.confirming) html += '<span class="push"></span>' + stopButton(task);
    html += "</div>";

    html += taskLines(task);

    if (task.state === "running" || task.state === "stopping") {
      html += progress(task.progress || { label: "", done: 0, total: 0 }, task.progress ? "" : task.waiting);
    }
    html += stoppingNote(task) + stopConfirm(task);
    // A question is not drawn here: app.js shows it in a box over the window (questionBox).

    html += taskEnd(task, o.end);
    return '<div class="section task" data-key="task-' + esc(task.id) + '">' + html + "</div>";
  }

  // Stop's state for a task: whether it can still be stopped, and whether its Stop is being
  // confirmed. A task that has ended forgets both.
  function stopState(task) {
    const stop = task.stop || null;
    const going = (task.state === "running" || task.state === "asking") && !!stop;
    if (!going && memory.stopAsked === task.id) memory.stopAsked = null;
    if (task.state === "ended" && memory.stopSent === task.id) memory.stopSent = null;
    return { stop: stop, going: going, confirming: going && memory.stopAsked === task.id };
  }

  // The task's Stop button, in the engine's words (task.stop.button).
  function stopButton(task) {
    return button(task.stop.button, "task.stop.ask", { arg: task.id, off: memory.stopSent === task.id });
  }

  // "Stopping…", while the task stops.
  function stoppingNote(task) {
    if (task.state !== "stopping" || !task.stop) return "";
    return '<div class="task-note" data-key="stopping">' + esc(task.stop.stopping) + "</div>";
  }

  // Stop asked first: the engine's question and note, its confirming button, and Keep going.
  function stopConfirm(task) {
    const s = stopState(task);
    if (!s.confirming) return "";
    const stop = s.stop;
    return '<div class="ask" data-key="stop"><div class="ask-text">' + esc(stop.question) + "</div>" +
      (stop.note ? '<div class="note">' + esc(stop.note) + "</div>" : "") +
      '<div class="buttons">' + button(stop.confirm, "task.stop", { primary: true, arg: task.id }) +
      button("Keep going", "task.stop.keep", { arg: task.id }) + "</div></div>";
  }

  // The task's lines, newest at the bottom.
  function taskLines(task) {
    const lines = task.lines || [];
    if (!lines.length) return "";
    return '<div class="task-lines" data-key="lines" data-stick="bottom">' + lines.map(function (line) {
      return '<div class="' + (marks[line.level] || "info") + '"><span class="ic">' + (icons[line.level] || icons.info) +
        '</span><span class="text">' + esc(line.text) + "</span></div>";
    }).join("") + "</div>";
  }

  // How an ended task ended, in the engine's words, and what can be done next. `extra` is HTML
  // put with the buttons, a screen's own. Nothing while the task hasn't ended.
  function taskEnd(task, extra) {
    if (task.state !== "ended" || !task.end) return "";
    const e = task.end;
    let buttons = "";
    if (e.again) buttons += button(e.again, "task.again", { primary: true });
    if (e.file) buttons += button(e.file, "task.file");
    if (task.outcome === "failed") buttons += button("Open the log", "log.open") + button("Copy", "task.copy");
    buttons += button(e.back, "task.back", { primary: !e.again, arg: task.id }) + (extra || "");
    return '<div class="task-end" data-key="end"><div class="outcome ' + esc(task.outcome) + '">' + esc(e.heading) + "</div>" +
      (e.unchanged ? '<div class="task-note">' + esc(e.unchanged) + "</div>" : "") +
      (e.carry_on ? '<div class="task-note">' + esc(e.carry_on) + "</div>" : "") +
      '<div class="buttons">' + buttons + "</div></div>";
  }

  // The first launch's Cancel, under everything: the engine's Stop button, its question asked
  // first, and "Stopping…" while it stops. Nothing once the task has ended.
  function cancelUnder(task) {
    const s = stopState(task);
    if (!s.going && task.state !== "stopping") return "";
    let html = stoppingNote(task) + stopConfirm(task);
    if (s.going && !s.confirming) html += '<div class="buttons">' + stopButton(task) + "</div>";
    return html;
  }

  // The task a screen should draw: the latest task when it belongs to `screenId` and the player
  // hasn't put it away with Back; otherwise null.
  function shownTask(screenId) {
    const task = window.app && window.app.state ? window.app.state.task : null;
    return task && task.screen === screenId && task.id !== memory.putAway ? task : null;
  }

  // ---- Cards and boxes ----

  // An error card with a close button (✕ runs "error.close" with `id`), and maybe buttons.
  function errorCard(card) {
    const c = card || {};
    const buttons = buttonList(c.buttons);
    return '<div class="error-card" role="alert"' + (c.id !== undefined ? ' data-key="error-' + esc(c.id) + '"' : "") +
      '><div class="error-top"><span class="error-icon">!</span>' +
      '<div class="error-text">' + esc(c.text) + "</div>" +
      '<button type="button" class="close-x" title="Close"' + act("error.close", c.id) + ">&#x2715;</button></div>" +
      (buttons ? '<div class="buttons">' + buttons + "</div>" : "") + "</div>";
  }

  // A box over the whole window: a title, its words and its buttons.
  function dialog(box) {
    const b = box || {};
    const buttons = buttonList(b.buttons);
    return '<div class="shade"><div class="dialog" role="dialog" aria-modal="true"' + (b.title ? ' aria-label="' + esc(b.title) + '"' : "") + ">" +
      (b.title ? "<h4>" + esc(b.title) + "</h4>" : "") +
      (b.text ? '<div class="dialog-text">' + esc(b.text) + "</div>" : "") +
      (buttons ? '<div class="buttons">' + buttons + "</div>" : "") + "</div></div>";
  }

  // ---- The battle card (Battles, and Play's latest battle) ----

  // A picture of p ({name, picture, letter}, from the engine) at `size` px: its <img> when it has a
  // picture address, else a letter tile. `fit` shows the whole picture (a W-Engine, a disc set, a
  // Bangboo) where an agent's fills its square. The name shows on hover.
  function pic(p, size, fit) {
    const q = p || {};
    const s = Math.round(Number(size)) || 0;
    if (q.picture) {
      return '<img class="pic' + (fit ? " fit" : "") + '" width="' + s + '" height="' + s + '" src="' + esc(q.picture) +
        '" alt=""' + hover(q.name) + ' draggable="false">';
    }
    return '<span class="pic" style="width:' + s + "px;height:" + s + "px;font-size:" + Math.round(s / 3) + 'px"' +
      hover(q.name) + ">" + esc(q.letter) + "</span>";
  }

  function tag(label, extra) {
    return '<span class="tag' + (extra ? " " + extra : "") + '">' + esc(label) + "</span>";
  }

  // The arrow that opens and closes a card: a button, so the keyboard can reach it.
  function cardArrow(card, open) {
    return '<button type="button" class="arr" aria-expanded="' + (open ? "true" : "false") + '" aria-label="' + esc(card.title) + '"' +
      act("battle.press", card.key) + ">&#x25B8;</button>";
  }

  // A closed card: one row. Its title, start time and Best; the score (or "unfinished"), time and
  // short damage; each member's picture, the number before their name, their name and the small
  // W-Engine and disc set pictures; the Bangboo.
  function cardRow(c) {
    const facts = [];
    if (c.score !== null && c.score !== undefined) facts.push('<b class="grad">' + esc(c.score) + "</b>");
    else if (c.unfinished) facts.push("unfinished");
    if (c.time) facts.push(esc(c.time));
    if (c.damage_short) facts.push(esc(c.damage_short));
    let html = cardArrow(c, false) + '<span class="lead"><span class="btitle">' + esc(c.title) + "<small>" + esc(c.at) + "</small>" +
      (c.best ? " " + tag("Best") : "") + '</span><span class="bfacts">' + facts.join(" &middot; ") + "</span></span>";
    const members = Array.isArray(c.members) ? c.members : [];
    // Three places for the team, so every card's Bangboo lines up in the last column.
    for (let i = 0; i < Math.max(3, members.length); i++) {
      const m = members[i];
      if (!m) {
        html += "<span></span>";
        continue;
      }
      const gear = m.gear || {};
      let pics = gear.weapon ? pic(gear.weapon.pic, 22, true) : "";
      (gear.sets || []).forEach(function (s) { pics += pic(s.pic, 22, true); });
      html += '<span class="who3">' + pic(m.pic, 44) + '<span class="mid"><span class="l1">' +
        (m.invest ? '<span class="grad">' + esc(m.invest) + "</span> " : "") + esc(m.pic && m.pic.name) + "</span>" +
        (pics ? '<span class="gearrow">' + pics + "</span>" : "") + "</span></span>";
    }
    html += c.bangboo
      ? '<span class="who3">' + pic(c.bangboo.pic, 44, true) + '<span class="mid"><span class="l1">' + esc(c.bangboo.pic && c.bangboo.pic.name) + "</span></span></span>"
      : "<span></span>";
    return '<div class="brow">' + html + "</div>";
  }

  function lines(list) {
    return '<div class="lines">' + list.map(function (line) { return "<div>" + esc(line) + "</div>"; }).join("") + "</div>";
  }

  // One member's column of an open card: picture, name and shares; the W-Engine; the disc sets with
  // their bonus; the main stats and the substats. What the engine leaves out isn't drawn.
  function cardMember(m) {
    const gear = m.gear || {};
    const shares = [m.line1, m.line2].filter(Boolean).map(function (line) { return "<div>" + esc(line) + "</div>"; }).join("");
    let html = '<div class="who">' + pic(m.pic, 64) + '<div><div class="name">' + esc(m.pic && m.pic.name) + "</div>" +
      (shares ? '<div class="sub">' + shares + "</div>" : "") + "</div></div>";
    const w = gear.weapon;
    if (w) {
      html += '<div class="gear">' + pic(w.pic, 34, true) + '<div class="txt">' + esc(w.pic && w.pic.name) +
        (w.line ? '<div class="sub">' + esc(w.line) + "</div>" : "") + "</div></div>";
    }
    const sets = gear.sets || [];
    if (sets.length) {
      html += '<div class="sect">Drive disc sets</div>' + sets.map(function (s) {
        return '<div class="gear set">' + pic(s.pic, 30, true) + '<div class="txt"><span class="pc grad">' + esc(s.pc) + "</span> " +
          esc(s.pic && s.pic.name) + (s.bonus ? '<div class="sub">' + esc(s.bonus) + "</div>" : "") + "</div></div>";
      }).join("");
    }
    if (gear.mains && gear.mains.length) html += '<div class="sect">Main stats</div>' + lines(gear.mains);
    if (gear.subs && gear.subs.length) html += '<div class="sect">Substats</div>' + lines(gear.subs);
    return '<div class="member">' + html + "</div>";
  }

  // An open card: the whole battle. Its head (title, start time, Best, New, the team and the
  // numbers), what couldn't be read, the three members, then the Bangboo and Open folder. A whole
  // card (Play's) has no arrow, and See every battle → where Open folder stands.
  function cardOpen(c, o) {
    const number = function (label, value, grad) {
      const known = value !== null && value !== undefined;
      const cls = known ? (grad ? "grad" : "") : "muted";
      return "<div><span>" + esc(label) + "</span><b" + (cls ? ' class="' + cls + '"' : "") + ">" + (known ? esc(value) : "&mdash;") + "</b></div>";
    };
    // Only the head closes it: a click in the body leaves it open. Pressing and moving there drags
    // the battle (the whole battle is the drag handle, and none of its text can be selected). A
    // whole card is clicked anywhere, so its head has no action of its own.
    let html = '<div class="bhead"' + (o.whole ? "" : act("battle.press", c.key)) + ">" + (o.whole ? "" : cardArrow(c, true)) +
      '<div class="bhead-text"><h4>' + esc(c.title) + "<small>" + esc(c.at) + "</small>" +
      (c.best ? " " + tag("Best") : "") + (o.isNew ? " " + tag("New", "new") : "") + "</h4>" +
      (c.team_line ? '<div class="team">' + esc(c.team_line) + "</div>" : "") + "</div>" +
      '<div class="nums">' + number("Score", c.score, true) + number("Total damage", c.damage) + number("Time", c.time) + "</div></div>";
    const notes = Array.isArray(c.notes) ? c.notes : [];
    if (notes.length) html += '<div class="bnotes">' + notes.map(function (n) { return "<div>" + esc(n) + "</div>"; }).join("") + "</div>";
    const members = Array.isArray(c.members) ? c.members : [];
    if (members.length) html += '<div class="rule"></div><div class="team3">' + members.map(cardMember).join("") + "</div>";
    const boo = c.bangboo;
    // A whole card's See every battle → opens Battles as the menu does. Its empty hover text keeps
    // the card's ("Open this battle…") off it.
    const more = o.whole
      ? '<button type="button" class="link" title=""' + act("menu.go", "battles") + ">See every battle &#x2192;</button>"
      : button("Open folder", "battle.open", { arg: { session: c.session, folder: c.folder } });
    html += '<div class="boo">' + (boo ? pic(boo.pic, 34, true) + "<b>" + esc(boo.pic && boo.pic.name) + '</b><span class="muted">' + esc(boo.line) + "</span>" : "") +
      '<span class="push"></span>' + more + "</div>";
    return '<div class="bfull">' + html + "</div>";
  }

  // One battle (the engine's card): closed, one row; open, the whole battle. options: {open, isNew,
  // whole} (isNew: Play's newest battle says New; whole: Play's, open and clicked anywhere). A Best
  // card has the Best background, and the card floats on hover. A click anywhere on a closed or
  // whole card, or on an open card's head (its arrow, title and numbers), runs the showing screen's
  // own `battle.press` action with the card's key (Battles opens or closes it, Play opens it on
  // Battles); its buttons keep their own click. Pressing anywhere on it and moving drags the
  // battle's folder out of the window (below).
  function battleCard(card, options) {
    const c = card || {};
    const o = options || {};
    const open = !!o.open;
    const whole = open && !!o.whole;
    // A whole card can be reached with the keyboard: Enter or Space on it is a click (below).
    return '<div class="bcard' + (c.best ? " best" : "") + (open ? " open" : "") + (whole ? " whole" : "") + '" data-key="' + esc(c.key) + '"' +
      ' data-battle="' + esc(JSON.stringify({ session: c.session, folder: c.folder })) + '"' + (open && !whole ? "" : act("battle.press", c.key)) +
      (whole ? ' tabindex="0" title="Open this battle on the Battles screen"' : "") + ">" +
      (open ? cardOpen(c, o) : cardRow(c)) + "</div>";
  }

  // Enter or Space on a whole card (Play's latest battle) clicks it, as a button's would.
  document.addEventListener("keydown", function (e) {
    if (e.key !== "Enter" && e.key !== " ") return;
    const card = e.target;
    if (!card || card.nodeType !== 1 || !card.classList.contains("whole") || !card.classList.contains("bcard")) return;
    e.preventDefault();
    card.click();
  });

  // Dragging a battle's folder out of the window (spec 7). A press on a card (not on its buttons)
  // is remembered; moving 5 px with the button down sends `battle.drag` once, and the window runs
  // the drag. A press let go without moving is a click. `dropped` (whatever it was dropped as),
  // pointercancel or a refusal forgets the press; the click that a browser may send after a drag
  // is let go.
  const press = { card: null, battle: null, x: 0, y: 0, sent: false, swallow: false, hooked: false };

  function forgetPress() {
    press.card = null;
    press.battle = null;
    press.sent = false;
  }

  document.addEventListener("pointerdown", function (e) {
    press.swallow = false;
    const target = e.target && e.target.closest ? e.target : null;
    const card = target ? target.closest(".bcard[data-battle]") : null;
    if (e.button !== 0 || !card || target.closest("button, a, input, select, textarea")) {
      forgetPress();
      return;
    }
    if (!press.hooked && window.engine) {
      press.hooked = true;
      window.engine.on("dropped", forgetPress);
    }
    press.card = card;
    press.battle = card.getAttribute("data-battle");
    press.x = e.clientX;
    press.y = e.clientY;
    press.sent = false;
  });

  window.addEventListener("pointermove", function (e) {
    if (!press.card || press.sent) return;
    if ((e.buttons & 1) === 0) {
      forgetPress();
      return;
    }
    const dx = e.clientX - press.x;
    const dy = e.clientY - press.y;
    if (dx * dx + dy * dy < 25) return;
    let battle = null;
    try { battle = JSON.parse(press.battle); } catch (err) { battle = null; }
    if (!battle || !window.engine) {
      forgetPress();
      return;
    }
    press.sent = true;
    press.swallow = true;
    // A refusal shows as an error card by itself, and no `dropped` comes after it.
    window.engine.call("battle.drag", battle).then(null, forgetPress);
  });

  window.addEventListener("pointerup", function () {
    // Without a drag, the click that follows does what a click does.
    if (press.card && !press.sent) forgetPress();
  });

  window.addEventListener("pointercancel", forgetPress);

  // After a drag, a browser can still send the press's click; it's let go, so the card stays as it
  // was. A click from the keyboard (no press, detail 0) always counts.
  window.addEventListener("click", function (e) {
    if (!press.swallow || e.detail === 0) return;
    press.swallow = false;
    const target = e.target && e.target.closest ? e.target : null;
    if (!target || !target.closest(".bcard")) return;
    e.stopPropagation();
    e.preventDefault();
  }, true);

  // A card or a picture is never dragged as the page's own (the folder is dragged instead).
  document.addEventListener("dragstart", function (e) {
    const node = e.target && e.target.nodeType === 1 ? e.target : (e.target ? e.target.parentElement : null);
    if (node && node.closest && node.closest(".bcard, .pic")) e.preventDefault();
  });

  // ---- What every Change screen shares (Character first) ----

  // The Player UID box's text, one for Play and every Change screen: null until the player types in
  // one of them, so each screen shows the last UID it knows of until then.
  let uidTyped = null;

  const kickHover = "Kicks the player. Changes are saved when a player is kicked, so this also works as a save.";

  // The top right of a Change screen: `extra` (HTML: Unlock all 2), Player UID, the box with `text`
  // (data-change-uid: the screen listens for typing), whose UID it is (`uid`: {name, note} from the
  // engine, or null while it's being asked) and Kick (`kick`: the screen's action; off with no UID).
  // The place for `extra` is always drawn, hidden while it's empty: a button that came and went there
  // would move the UID box, which then loses its focus.
  function uidBar(o) {
    const text = o.text || "";
    const who = o.uid ? (o.uid.name || o.uid.note || "") : "";
    return '<div class="uidbar" data-key="uidbar"><span class="uid-extra" data-key="extra"' + (o.extra ? ">" + o.extra : " hidden>") + "</span>" +
      '<label for="change-uid">Player UID</label>' +
      '<input id="change-uid" class="field" type="text" spellcheck="false" autocomplete="off" inputmode="numeric" data-key="uid-box"' +
      ' data-change-uid data-submit="' + esc(o.kick) + '" value="' + esc(text) + '">' +
      '<span data-key="whose">' + esc(who) + "</span>" +
      button("Kick", o.kick, { off: text.trim() === "", title: kickHover }) + "</div>";
  }

  // Chips from the engine ({value, label, icon, on}): a chip is lit when the engine says it's on, or
  // when its value is `on`. A click runs `pick` with the chip's value.
  function chips(list, on, pick) {
    return (list || []).map(function (c) {
      const lit = c.on === true || (on !== null && on !== undefined && c.value === on);
      return '<button type="button" class="ch-chip' + (lit ? " on" : "") + '" aria-pressed="' + (lit ? "true" : "false") + '"' + act(pick, c.value) + ">" +
        (c.icon ? '<img src="' + esc(c.icon) + '" alt="" draggable="false">' : "") + esc(c.label) + "</button>";
    }).join("");
  }

  // An ID box: the box (Enter opens) and Open, both running `open`; the action reads the box with
  // parts.idText(element). `text` is what it starts with, for a screen that keeps what was typed.
  function idBox(placeholder, open, text) {
    return '<span class="ch-idbox" data-key="idbox"><input class="field" type="text" spellcheck="false" autocomplete="off" placeholder="' + esc(placeholder) +
      '" aria-label="' + esc(placeholder) + '" data-submit="' + esc(open) + '"' + (text ? ' value="' + esc(text) + '"' : "") + ">" + button("Open", open) + "</span>";
  }

  function idText(element) {
    const box = element && element.closest ? element.closest(".ch-idbox") : null;
    const field = box ? box.querySelector("input") : null;
    return field ? field.value : "";
  }

  // The grid of tiles from the engine ({id, pic, sub, locked, hover}): the picture, the name, the
  // line under it (M6, Locked); `selected` has the gradient edge, a locked one a greyed picture. The
  // whole tile, its picture too, shows `hover` on hover, or its name when it has none. `fit` shows
  // whole pictures (W-Engines, disc sets). A click runs `pick` with the id. With no tiles, the
  // engine's `empty` words.
  function tileGrid(tiles, selected, pick, empty, fit) {
    const list = Array.isArray(tiles) ? tiles : [];
    const inside = list.length ? list.map(function (t) {
      const name = t.pic ? t.pic.name : "";
      const says = t.hover || name;
      const on = t.id === selected;
      return '<button type="button" class="ch-tile' + (on ? " sel" : "") + (t.locked ? " locked" : "") + '" data-key="tile-' + esc(t.id) + '"' +
        (on ? ' aria-current="true"' : "") + act(pick, t.id) + hover(says) + ">" + pic(Object.assign({}, t.pic, { name: says }), 64, fit) +
        '<span class="ch-nm">' + esc(name) + "</span>" + (t.sub ? '<span class="ch-sub">' + esc(t.sub) + "</span>" : "") + "</button>";
    }).join("") : '<div class="ch-note" data-key="empty">' + esc(empty) + "</div>";
    return '<div class="ch-grid" data-key="grid">' + inside + "</div>";
  }

  // A step: − and + around `value`, each off at its end. `to(n)` is the click that sets n, as `act`
  // writes it. `why`, when there is one, holds + off, and is what it says on hover.
  function step(label, value, min, max, to, why) {
    const off = ' class="off" aria-disabled="true"';
    return '<span class="ch-step" role="group" aria-label="' + esc(label) + '">' +
      '<button type="button" aria-label="Less"' + (value > min ? to(value - 1) : off) + ">&minus;</button>" +
      "<b>" + esc(value) + "</b>" +
      '<button type="button" aria-label="More"' + (value < max && !why ? to(value + 1) : off + hover(why)) + ">+</button></span>";
  }

  // One Change row from the engine ({key, label, kind, min, max, options, note}) at `value`: a segmented
  // choice, a step with − and + (off at the row's ends) or a drop-down list. Every change runs `set`
  // with {key, value}; a drop-down list's value is read from the list (data-pick). `edited`: the
  // engine says the row was changed, so its label takes the gradient. A row's note goes under it.
  function changeRow(row, value, set, edited) {
    let control = "";
    if (row.kind === "seg") {
      const values = Array.isArray(row.options) ? row.options : [];
      if (!values.length) for (let n = row.min; n <= row.max; n++) values.push({ value: n, label: String(n) });
      control = '<div class="seg ch-seg" role="group" aria-label="' + esc(row.label) + '">' + values.map(function (o) {
        const on = o.value === value;
        return '<button type="button" aria-pressed="' + (on ? "true" : "false") + '"' + (on ? ' class="on"' : act(set, { key: row.key, value: o.value })) + ">" +
          esc(o.label) + "</button>";
      }).join("") + "</div>";
    } else if (row.kind === "step") {
      control = step(row.label, value, row.min, row.max, function (n) { return act(set, { key: row.key, value: n }); });
    } else if (row.kind === "select") {
      // Keyed by its value, so a value set from here (Undo) shows even after the player picked one.
      control = '<select class="select" data-key="select-' + esc(row.key) + "-" + esc(value) + '" aria-label="' + esc(row.label) + '" data-pick="' + esc(set) + '"' +
        ' data-arg="' + esc(JSON.stringify({ key: row.key })) + '">' + (row.options || []).map(function (o) {
        return '<option value="' + esc(o.value) + '"' + (o.value === value ? " selected" : "") + ">" + esc(o.label) + "</option>";
      }).join("") + "</select>";
    }
    return '<div class="ch-row" data-key="row-' + esc(row.key) + '"><span class="ch-label' + (edited ? " ch-edited" : "") + '">' + esc(row.label) + "</span>" + control + "</div>" +
      (row.note ? '<div class="ch-note" data-key="row-note-' + esc(row.key) + '">' + esc(row.note) + "</div>" : "");
  }

  // One stat of a disc: its drop-down, its rolls as a step, and the Stat ID and Value boxes under them
  // when the player types the stat (its pick is "custom"). `o`: {key, label, options, stat, rolls, set, why}:
  // `key` says which line it is, `label` names it for a screen reader, `options` ({value, label}) and
  // `rolls` ({min, max}, or null for a main stat) come from the engine, `stat` is the form's {pick, id,
  // value, rolls}, and `why` (optional) why it can't have one more roll. Every change runs `set` with {key} and the one that changed: {key, pick}, {key, id},
  // {key, value} or {key, rolls}.
  function statLine(o) {
    const s = o.stat;
    const field = function (name) { return ' data-pick="' + esc(o.set) + '" data-field="' + name + '" data-arg="' + esc(JSON.stringify({ key: o.key })) + '"'; };
    const box = function (name, says) {
      return '<input class="field" type="text" spellcheck="false" autocomplete="off" inputmode="numeric" placeholder="' + says +
        '" aria-label="' + esc(o.label + ", " + says) + '"' + field(name) + ' value="' + esc(s[name]) + '">';
    };
    return '<div class="ds-line" data-key="line-' + esc(o.key) + '"><select class="select" aria-label="' + esc(o.label) + '"' + field("pick") + ">" +
      (o.options || []).map(function (option) {
        return '<option value="' + esc(option.value) + '"' + (option.value === s.pick ? " selected" : "") + ">" + esc(option.label) + "</option>";
      }).join("") + "</select>" +
      (o.rolls ? step(o.label + ", rolls", s.rolls, o.rolls.min, o.rolls.max, function (n) { return act(o.set, { key: o.key, rolls: n }); }, o.why) : "") +
      (s.pick === "custom" ? '<span class="ds-custom" data-key="custom">' + box("id", "Stat ID") + box("value", "Value") + "</span>" : "") + "</div>";
  }

  // The game's own text in the engine's pieces ({text, color, strong, hover}): the game's white and its
  // terms stand out (strong), its other colours are kept, and a term says what it is on hover.
  function spans(list) {
    return (list || []).map(function (s) {
      // Only a colour goes into the style.
      const color = /^#[0-9a-f]{6}$/i.test(s.color) ? s.color : null;
      const cls = [color ? "gt" : s.strong ? "gw" : "", s.hover ? "gterm" : ""].filter(Boolean).join(" ");
      const text = esc(s.text).replace(/\n/g, "<br>");
      return cls ? '<span class="' + cls + '"' + (color ? ' style="--c:' + color + '"' : "") + hover(s.hover) + ">" + text + "</span>" : text;
    }).join("");
  }

  // What a character has on now (the engine's `worn`): the W-Engine and its line, the disc sets
  // with 2pc or 4pc, the main stats and substats side by side, and each disc behind See each disc.
  // options: {open: each disc shows, toggle: the action that opens and closes them}.
  function worn(w, options) {
    const o = options || {};
    const weapon = w.weapon;
    let html = weapon
      ? '<div class="gear">' + pic(weapon.pic, 34, true) + '<div class="txt">' + esc(weapon.name) +
        (weapon.line ? '<div class="sub">' + esc(weapon.line) + "</div>" : "") + "</div></div>"
      : '<div class="ch-note">No W-Engine</div>';
    const discs = Array.isArray(w.discs) ? w.discs : [];
    if (!discs.length) return html + '<div class="ch-note">No discs</div>';
    html += (w.sets || []).map(function (s) {
      return '<div class="gear">' + pic(s.pic, 30, true) + '<div class="txt"><span class="pc grad">' + esc(s.pc) + "</span> " + esc(s.name) + "</div></div>";
    }).join("");
    const column = function (title, list) {
      return '<div><div class="sect">' + esc(title) + '</div><div class="lines">' + (list || []).map(function (line) {
        return "<div>" + esc(line) + "</div>";
      }).join("") + "</div></div>";
    };
    html += '<div class="ch-two">' + column("Main stats", w.mains) + column("Substats", w.substats) + "</div>";
    html += '<button type="button" class="ch-link"' + act(o.toggle) + ' aria-expanded="' + (o.open ? "true" : "false") + '">' +
      (o.open ? "Hide each disc" : "See each disc") + "</button>";
    if (o.open) {
      html += '<div class="ch-discs">' + discs.map(function (d) {
        return "<div><b>" + esc(d.title) + "</b> " + esc(d.line) + "</div>";
      }).join("") + "</div>";
    }
    return html;
  }

  // ---- The parts' own actions (app.js runs them) ----

  function redraw() {
    if (window.app) window.app.redraw();
  }

  // Text for inside a quoted CSS attribute selector.
  function cssString(text) {
    return window.CSS && window.CSS.escape ? window.CSS.escape(text) : String(text).replace(/["\\]/g, "\\$&");
  }

  function answer(id, kind, value) {
    if (memory.sent === id) return undefined;
    memory.sent = id;
    redraw();
    const args = { question: id, kind: kind };
    if (kind === "answer") args.value = value;
    return window.engine.call("answer", args).then(null, function (err) {
      // Refused: the question can be answered again.
      if (memory.sent === id) memory.sent = null;
      redraw();
      throw err;
    });
  }

  const actions = {
    "question.answer": function (arg) { return answer(arg.question, "answer", arg.value); },
    "question.cancel": function (arg) { return answer(arg.question, "cancel"); },
    // Browse…: the engine shows Windows' picker; its pick comes back as the `browsed` event.
    "question.browse": function (arg) {
      if (memory.browsing === arg.question) return undefined;
      memory.browsing = arg.question;
      redraw();
      const settled = function () {
        if (memory.browsing === arg.question) memory.browsing = null;
        redraw();
      };
      return window.engine.call("browse", { question: arg.question }).then(settled, function (err) {
        settled();
        throw err;
      });
    },
    "question.text": function (arg) {
      const key = "question-" + arg.question;
      const box = document.querySelector('[data-input="' + cssString(key) + '"]');
      return answer(arg.question, "answer", box ? box.value : (memory.texts[key] || ""));
    },
    "question.pick": function (arg) {
      memory.picked = { question: arg.question, index: arg.index };
      redraw();
    },
    "question.toggle": function (arg) {
      const t = memory.toggles;
      if (t && t.question === arg.question && arg.index >= 0 && arg.index < t.states.length) t.states[arg.index] = !t.states[arg.index];
      redraw();
    },
    "task.stop.ask": function (id) {
      if (memory.stopSent === id) return;
      memory.stopAsked = id;
      redraw();
    },
    "task.stop.keep": function () {
      memory.stopAsked = null;
      redraw();
    },
    // Open folder on a battle card: File Explorer opens the battle's folder.
    "battle.open": function (arg) { return window.engine.call("battle.open", arg); },
    "task.again": function () { return window.engine.call("task.again"); },
    "task.copy": function () { return window.engine.call("task.copy"); },
    "task.file": function () { return window.engine.call("task.file"); },
    "task.back": function (id) {
      memory.putAway = id;
      redraw();
    },
    "task.stop": function (id) {
      if (memory.stopSent === id) return undefined;
      memory.stopAsked = null;
      memory.stopSent = id;
      redraw();
      return window.engine.call("task.stop", { task: id }).then(null, function (err) {
        // Refused: Stop can be asked again.
        if (memory.stopSent === id) memory.stopSent = null;
        redraw();
        throw err;
      });
    },
  };

  window.parts = {
    esc: esc,
    button: button,
    check: check,
    seg: seg,
    section: section,
    row: row,
    question: question,
    questionBox: questionBox,
    progress: progress,
    taskView: taskView,
    taskLines: taskLines,
    taskEnd: taskEnd,
    cancelUnder: cancelUnder,
    shownTask: shownTask,
    errorCard: errorCard,
    dialog: dialog,
    pic: pic,
    battleCard: battleCard,
    uidBar: uidBar,
    chips: chips,
    idBox: idBox,
    idText: idText,
    tileGrid: tileGrid,
    changeRow: changeRow,
    // A step for something else: `to(n)` gives the button's action, as act(name, arg) writes it.
    step: step,
    act: act,
    statLine: statLine,
    spans: spans,
    worn: worn,
    // The Player UID box's shared text: null until typed in on Play or a Change screen.
    uidText: function () { return uidTyped; },
    setUid: function (text) { uidTyped = typeof text === "string" ? text : null; },
    placeholder: placeholder,
    actions: actions,
    // app.js tells the parts about each click (for the pops) and each key typed in a box.
    clicked: function (name, argText) { memory.clicked = { key: clickKey(name, argText), at: Date.now() }; },
    typed: function (key, value) { memory.texts[key] = value; },
    // Whether question `id`'s answer is on its way to the engine (a screen that draws the
    // question itself keeps its buttons off meanwhile, as the box does).
    answering: function (id) { return memory.sent === id; },
  };
})();
