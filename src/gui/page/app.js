// The window's page: the bridge to the engine, the menu and its footer, the screens, the
// Activity strip, error cards and the close box. Every rule lives in the engine; the page draws
// what it's told and sends what the player does.
//
// For a screen (screens/<id>.js, named by the menu's `script`):
//   screens.add("<id>", { draw(el), show(given), ownsQuestion(question, task), box: { draw(), close() }, actions: { name(arg, element) {...} } })
// draw(el) returns the screen's HTML (the page then changes only what differs, so scroll
// positions, focus and typing stay put), or draws into `el` itself and returns nothing. show() is
// optional: it runs each time the screen is opened, with what the opener gave (app.go(id, given):
// Play gives Battles the battle to open). ownsQuestion() is optional: true when the screen draws
// that task's question itself (Play's stop question, on its servers card), so the box over the
// window isn't drawn while the screen shows; on any other screen the box shows as usual. An action
// may return a promise; a refusal from the engine shows as an error card by itself.
//
// box is optional: a box of the screen's own over the window, shown only while the screen is (Loadout's
// characters, W-Engines and sets). box.draw() gives its HTML, with any classes but .qbox and .dialog, or "" while it
// isn't open. app.js draws it in the shade, under a task's question and the close box, and keeps Tab in
// it. The focus goes into it when it opens (to what's aria-current, else its first button that isn't its
// Cancel), and back to what opened it when it closes. box.close() forgets it, open or not: for Escape, a
// click outside it, its Cancel (a button with the action "box.close"), and whenever the screen is left.
(function () {
  "use strict";

  const parts = window.parts;

  // ---- The bridge to the engine ----

  const webview = window.chrome && window.chrome.webview;
  const waiting = new Map();
  const listeners = {};
  let lastId = 0;

  // A call: {call, id, args} goes out; {reply: id, ok, data | text} comes back.
  // options.quiet: a refusal shows no error card (the caller shows it its own way).
  function call(name, args, options) {
    const quiet = !!(options && options.quiet);
    return new Promise(function (resolve, reject) {
      function refuse(text) {
        if (!quiet) showError(text);
        reject({ text: text, shown: !quiet });
      }
      if (!webview) {
        refuse("This page only works inside ZZZPSTools.");
        return;
      }
      lastId += 1;
      const id = lastId;
      waiting.set(id, { resolve: resolve, refuse: refuse });
      const message = { call: name, id: id };
      if (args !== undefined && args !== null) message.args = args;
      try {
        // An object, not a string: the engine reads it as JSON. Dropped files and folders go
        // along as extra objects, which is how the engine gets their paths.
        if (options && options.objects && webview.postMessageWithAdditionalObjects) webview.postMessageWithAdditionalObjects(message, options.objects);
        else webview.postMessage(message);
      } catch (err) {
        waiting.delete(id);
        refuse(unexpected(err));
      }
    });
  }

  function on(event, fn) {
    (listeners[event] = listeners[event] || []).push(fn);
  }

  function receive(data) {
    let m = data;
    if (typeof m === "string") {
      try { m = JSON.parse(m); } catch (err) { return; }
    }
    if (!m || typeof m !== "object") return;
    if (typeof m.reply === "number" && waiting.has(m.reply)) {
      const w = waiting.get(m.reply);
      waiting.delete(m.reply);
      if (m.ok) w.resolve(m.data === undefined ? null : m.data);
      else w.refuse(typeof m.text === "string" ? m.text : "ZZZPSTools didn't understand that message.");
      return;
    }
    if (typeof m.event === "string") {
      (listeners[m.event] || []).forEach(function (fn) {
        try { fn(m.data); } catch (err) { console.error(err); }
      });
    }
  }

  if (webview) webview.addEventListener("message", function (e) { receive(e.data); });

  // A refusal has been shown as a card already; it needn't be reported again.
  window.addEventListener("unhandledrejection", function (e) {
    if (e.reason && e.reason.shown) e.preventDefault();
  });

  // ---- What the page knows ----

  const state = {
    ready: false,
    version: null,
    theme: null,      // {setting, dark}
    facts: null,      // the menu and the footer's words
    task: null,       // the latest task's snapshot, ended or not
    latest: null,     // the newest Activity line
    screen: null,     // the id of the screen showing
    activity: { open: false, loading: false, lines: [], copiedAt: 0 },
    errors: [],       // the error cards, newest first: {id, text, buttons}
    box: null,        // the close box: {kind: "closing" | "stopping" | "stopped", words: the engine's data, sending}
    first: false,     // the first launch: no menu, no Activity strip, questions in the page
    asked: null,      // the key of the question in the page that has had the focus
  };
  let lastError = 0;

  const registry = {};
  const loaded = {};

  const el = {
    menu: document.getElementById("menu"),
    screen: document.getElementById("screen"),
    cards: document.getElementById("cards"),
    activity: document.getElementById("activity"),
    layer: document.getElementById("layer"),
  };

  function entries() {
    return state.facts && Array.isArray(state.facts.menu) ? state.facts.menu : [];
  }

  function entryFor(id) {
    return entries().find(function (entry) { return entry.id === id; }) || null;
  }

  // ---- Drawing: only what differs changes ----

  // Classes that start an animation. Once on an element they stay, so a redraw never plays them
  // again; asked for again (a new question, a choice picked again), they play again.
  const once = ["enter", "pop"];

  function render(root, html) {
    if (!root || root.__html === html) return;
    const stuck = stickiness(root);
    const template = document.createElement("template");
    template.innerHTML = html;
    patchChildren(root, template.content);
    root.__html = html;
    stick(root, stuck);
  }

  function keyOf(node) {
    return node.nodeType === 1 ? node.getAttribute("data-key") : null;
  }

  // An element with data-key="<name>" is matched by its key, so it stays the same element when
  // something is added before it (a line above a question keeps the question's text box and
  // focus). The rest are matched in order.
  function patchChildren(live, next) {
    const old = Array.prototype.slice.call(live.childNodes);
    const fresh = Array.prototype.slice.call(next.childNodes);
    const keyed = new Map();
    old.forEach(function (node) {
      const key = keyOf(node);
      if (key !== null && !keyed.has(key)) keyed.set(key, node);
    });
    const used = new Set();
    let cursor = 0;
    fresh.forEach(function (node, i) {
      const key = keyOf(node);
      let match = null;
      if (key !== null) {
        const candidate = keyed.get(key);
        if (candidate && candidate.nodeName === node.nodeName && !used.has(candidate)) match = candidate;
      } else {
        while (cursor < old.length && (used.has(old[cursor]) || keyOf(old[cursor]) !== null)) cursor++;
        if (cursor < old.length) {
          if (sameKind(old[cursor], node)) match = old[cursor];
          cursor++;
        }
      }
      const at = live.childNodes[i] || null;
      if (match) {
        used.add(match);
        if (at !== match) live.insertBefore(match, at);
        patchNode(match, node);
      } else {
        live.insertBefore(node, at);
      }
    });
    // What's left after the drawn nodes wasn't used.
    while (live.childNodes.length > fresh.length) live.removeChild(live.childNodes[fresh.length]);
  }

  function sameKind(a, b) {
    return a.nodeType === b.nodeType && a.nodeName === b.nodeName;
  }

  function patchNode(live, next) {
    if (live.nodeType !== 1) {
      if (live.nodeValue !== next.nodeValue) live.nodeValue = next.nodeValue;
      return;
    }
    // A field of a form (data-field) always shows what was drawn: once it was picked or typed in, its
    // attributes alone no longer change what it shows.
    const shows = next.hasAttribute("data-field") ? next.value : null;
    Array.prototype.slice.call(live.attributes).forEach(function (a) {
      if (a.name !== "class" && !next.hasAttribute(a.name)) live.removeAttribute(a.name);
    });
    Array.prototype.slice.call(next.attributes).forEach(function (a) {
      if (a.name !== "class" && live.getAttribute(a.name) !== a.value) live.setAttribute(a.name, a.value);
    });
    patchClass(live, next);
    patchChildren(live, next);
    if (shows !== null && live.value !== shows) live.value = shows;
  }

  function patchClass(live, next) {
    const wanted = (next.getAttribute("class") || "").split(/\s+/).filter(Boolean);
    const again = [];
    once.forEach(function (name) {
      if (!live.classList.contains(name)) return;
      if (wanted.indexOf(name) >= 0) again.push(name);
      else wanted.push(name);
    });
    if (again.length) {
      again.forEach(function (name) { live.classList.remove(name); });
      void live.offsetWidth; // so the browser sees the class come back
    }
    const text = wanted.join(" ");
    if ((live.getAttribute("class") || "") === text) return;
    if (text) live.setAttribute("class", text);
    else live.removeAttribute("class");
  }

  // data-stick="bottom": a list that follows its newest line at the bottom while it's scrolled
  // to the end. data-stick="top": a list whose newest line joins at the top keeps the lines the
  // player is reading in place.
  function stickiness(root) {
    return Array.prototype.map.call(root.querySelectorAll("[data-stick]"), function (box) {
      return {
        box: box,
        top: box.scrollTop,
        height: box.scrollHeight,
        atEnd: box.scrollHeight - box.scrollTop - box.clientHeight < 4,
      };
    });
  }

  function stick(root, before) {
    Array.prototype.forEach.call(root.querySelectorAll("[data-stick]"), function (box) {
      const was = before.find(function (b) { return b.box === box; });
      const mode = box.getAttribute("data-stick");
      if (mode === "bottom" && (!was || was.atEnd)) box.scrollTop = box.scrollHeight;
      else if (mode === "top" && was && was.top > 0) box.scrollTop = was.top + (box.scrollHeight - was.height);
    });
  }

  // For a screen that draws itself: its scroll position, and that of each [data-scroll] area.
  function keepScroll(root) {
    const top = root.scrollTop;
    const areas = {};
    Array.prototype.forEach.call(root.querySelectorAll("[data-scroll]"), function (area) {
      areas[area.getAttribute("data-scroll")] = { top: area.scrollTop, left: area.scrollLeft };
    });
    return function () {
      root.scrollTop = top;
      Array.prototype.forEach.call(root.querySelectorAll("[data-scroll]"), function (area) {
        const was = areas[area.getAttribute("data-scroll")];
        if (!was) return;
        area.scrollTop = was.top;
        area.scrollLeft = was.left;
      });
    };
  }

  // ---- The menu and its footer ----

  const groupNames = { change: "Change", manage: "Manage" };

  function goAttributes(id) {
    return ' data-act="menu.go" data-arg="' + parts.esc(JSON.stringify(id)) + '"';
  }

  // An entry with `dot` (Update, when there's news) has a small gradient dot after its label.
  function menuEntry(entry) {
    const here = entry.id === state.screen;
    const cls = "item" + (here ? " sel" : "") + (entry.off ? " off" : "");
    return '<button type="button" class="' + cls + '"' + (here ? ' aria-current="page"' : "") +
      (entry.off ? ' aria-disabled="true"' : goAttributes(entry.id)) +
      (entry.hint ? ' title="' + parts.esc(entry.hint) + '"' : "") + ">" + parts.esc(entry.label) +
      (entry.dot ? '<span class="navdot"></span>' : "") + "</button>";
  }

  function footer(facts) {
    let html = "";
    if (facts.task) {
      // The task line opens the task's screen while it runs.
      const task = state.task;
      const target = task && task.state !== "ended" ? entryFor(task.screen) : null;
      html += target && !target.off
        ? '<button type="button" class="task-line"' + goAttributes(target.id) + "><span>" + parts.esc(facts.task) + "</span></button>"
        : '<div class="task-line"><span>' + parts.esc(facts.task) + "</span></div>";
    }
    if (facts.servers) {
      const running = !!facts.servers_state && facts.servers_state !== "stopped";
      html += '<span class="' + (running ? "dot" : "idle") + '">' + parts.esc(facts.servers) + "</span>";
    }
    if (facts.game) {
      html += '<span class="' + (facts.game_running === true ? "dot" : "idle") + '">' + parts.esc(facts.game) + "</span>";
    }
    entries().forEach(function (entry) {
      if (entry.group !== "foot") return;
      const here = entry.id === state.screen;
      html += '<button type="button" class="set' + (here ? " on" : "") + (entry.off ? " off" : "") + '"' +
        (here ? ' aria-current="page"' : "") + (entry.off ? ' aria-disabled="true"' : goAttributes(entry.id)) +
        (entry.hint ? ' title="' + parts.esc(entry.hint) + '"' : "") + ">⚙ " + parts.esc(entry.label) + "</button>";
    });
    return html;
  }

  function drawMenu() {
    const facts = state.facts;
    if (!facts || state.first) {
      render(el.menu, "");
      return;
    }
    let html = "";
    let group = null;
    entries().forEach(function (entry) {
      if (entry.group === "foot") return;
      if (entry.group !== group) {
        group = entry.group;
        if (group !== "top") {
          const name = groupNames[group] || String(group).charAt(0).toUpperCase() + String(group).slice(1);
          html += '<div class="group">' + parts.esc(name) + "</div>";
        }
      }
      html += menuEntry(entry);
    });
    render(el.menu, html + '<div class="foot">' + footer(facts) + "</div>");
  }

  // ---- Screens ----

  function unexpected(err) {
    const code = err && err.message ? (err.name ? err.name + ": " : "") + err.message : String(err);
    return "Something unexpected went wrong. If it keeps happening, report it with this code: " + code;
  }

  function drawScreen() {
    const id = state.screen;
    if (!id) return;
    const screen = registry[id];
    if (!screen || typeof screen.draw !== "function") {
      const entry = entryFor(id);
      render(el.screen, parts.placeholder(entry ? entry.label : id));
      return;
    }
    const restore = keepScroll(el.screen);
    let html;
    try {
      html = screen.draw(el.screen);
    } catch (err) {
      console.error(err);
      showError(unexpected(err));
      return;
    }
    if (typeof html === "string") {
      render(el.screen, html);
    } else {
      el.screen.__html = null;
      restore();
    }
    focusNewQuestion();
  }

  // A question drawn in the page (the first launch's, Play's stop question) takes the focus when it
  // first appears: the button it names (data-focus), else its text box, else its main button.
  function focusNewQuestion() {
    const ask = el.screen.querySelector('.ask[data-key^="question-"]');
    const key = ask ? ask.getAttribute("data-key") : null;
    if (key === state.asked) return;
    state.asked = key;
    if (!ask) return;
    const first = ask.querySelector("[data-focus]:not(.off)") || ask.querySelector("input.field:not([disabled])") ||
      ask.querySelector(".btn.primary:not(.off)") || ask.querySelector(".btn:not(.off)");
    if (first) first.focus();
  }

  function show(id, given) {
    const screen = registry[id];
    if (!screen || typeof screen.show !== "function") return;
    try { screen.show(given); } catch (err) { console.error(err); showError(unexpected(err)); }
  }

  // Opens a screen, with what the opener gives its show() (Play gives Battles the battle to open).
  // An entry that's off, or not in the menu, can't be opened.
  function go(id, given) {
    const entry = entryFor(id);
    if (!entry || entry.off) return;
    if (state.screen !== id) {
      closeScreenBox();
      state.screen = id;
      state.errors = [];
      el.screen.innerHTML = "";
      el.screen.__html = null;
      el.screen.scrollTop = 0;
      show(id, given);
    }
    drawMenu();
    drawScreen();
    drawCards();
    drawLayer();
    // The reminder isn't shown on its own screen.
    drawActivity();
  }

  function redraw() {
    drawMenu();
    drawScreen();
    drawLayer();
  }

  function loadScripts() {
    entries().forEach(function (entry) {
      if (!entry.script || loaded[entry.script]) return;
      loaded[entry.script] = true;
      const script = document.createElement("script");
      script.src = entry.script;
      script.onerror = function () { console.error("Couldn't load " + entry.script); };
      document.body.appendChild(script);
    });
  }

  const screens = {
    add: function (id, screen) {
      registry[id] = screen || {};
      if (state.ready && id === state.screen) {
        show(id);
        drawScreen();
      }
    },
  };

  // ---- The Activity strip, and the full list ----

  function mark(line) {
    if (!line) return "";
    return line.level === "warning" ? " warn" : line.level === "failure" ? " fail" : "";
  }

  function activityPanel() {
    const a = state.activity;
    const copied = Date.now() - a.copiedAt < 1500;
    let lines = "";
    if (!a.loading) {
      lines = a.lines.length
        ? a.lines.map(function (line) {
          return '<div class="line' + mark(line) + '"><span class="time">' + parts.esc(line.time) +
            '</span><span class="text">' + parts.esc(line.text) + "</span></div>";
        }).join("")
        : '<div class="note">Nothing yet.</div>';
    }
    return '<div class="act-panel" role="region" aria-label="Activity"><div class="act-head"><b>Activity</b><span class="push"></span>' +
      parts.button("Open the log", "log.open") + parts.button(copied ? "Copied" : "Copy", "activity.copy") +
      '<button type="button" class="close-x" title="Close" data-act="activity.close">&#x2715;</button></div>' +
      '<div class="act-lines" data-stick="top">' + lines + "</div></div>";
  }

  // The facts' reminder (an update is available): the gradient dot, its words, its button to the
  // screen it's about and a close button. A reminder pointing at a screen isn't shown on that
  // screen.
  function reminder() {
    const r = state.facts ? state.facts.reminder : null;
    if (!r || typeof r !== "object" || r.screen === state.screen) return "";
    return '<span class="reminder"><span class="navdot"></span><span>' + parts.esc(r.text) + "</span>" +
      '<button type="button" class="link"' + goAttributes(r.screen) + ">" + parts.esc(r.button) + "</button>" +
      '<button type="button" class="close-x" title="Hide until the next launch" data-act="reminder.close">&#x2715;</button></span>';
  }

  function drawActivity() {
    if (state.first) {
      render(el.activity, "");
      return;
    }
    const a = state.activity;
    const latest = state.latest;
    let html = a.open ? activityPanel() : "";
    html += '<div class="strip"><b>Activity</b><span class="latest' + mark(latest) + '"' +
      (latest ? ' title="' + parts.esc(latest.time + " " + latest.text) + '"' : "") + ">" +
      (latest ? parts.esc(latest.text) : "") + "</span>" + reminder() +
      '<button type="button" class="toggle" data-act="activity.toggle" aria-expanded="' + (a.open ? "true" : "false") + '">' +
      (a.open ? "▾ Hide" : "▴ Show all") + "</button></div>";
    render(el.activity, html);
  }

  // The `activity` event's data: an array of lines, oldest first, or one line. Each is added
  // without drawing, then the strip is drawn once.
  function addLine(data) {
    const batch = Array.isArray(data) ? data : [data];
    const a = state.activity;
    let added = false;
    batch.forEach(function (line) {
      if (!line || typeof line !== "object") return;
      added = true;
      state.latest = line;
      // While the list is on its way, the line is in it already.
      if (a.open && !a.loading) a.lines.unshift(line);
    });
    if (!added) return;
    if (a.lines.length > 3000) a.lines.length = 3000;
    drawActivity();
  }

  function openActivity() {
    const a = state.activity;
    a.open = true;
    a.loading = true;
    a.lines = [];
    drawActivity();
    return call("activity").then(function (lines) {
      if (!a.open) return;
      a.lines = Array.isArray(lines) ? lines.slice(0, 3000) : [];
      a.loading = false;
      drawActivity();
    }, function (err) {
      a.loading = false;
      drawActivity();
      throw err;
    });
  }

  function closeActivity() {
    state.activity.open = false;
    state.activity.lines = [];
    drawActivity();
  }

  // ---- Error cards and the close box ----

  function showError(text, buttons) {
    const words = text ? String(text) : "Something unexpected went wrong.";
    state.errors = state.errors.filter(function (e) { return e.text !== words; });
    lastError += 1;
    state.errors.unshift({ id: lastError, text: words, buttons: buttons || [] });
    if (state.errors.length > 3) state.errors.length = 3;
    drawCards();
  }

  function drawCards() {
    render(el.cards, state.errors.map(function (e) {
      return parts.errorCard({ id: e.id, text: e.text, buttons: e.buttons });
    }).join(""));
  }

  // Whether the screen showing draws the task's waiting question itself (its ownsQuestion).
  function ownedHere(task) {
    if (!task || task.state !== "asking" || !task.question) return false;
    const screen = registry[state.screen];
    if (!screen || typeof screen.ownsQuestion !== "function") return false;
    try {
      return !!screen.ownsQuestion(task.question, task);
    } catch (err) {
      console.error(err);
      return false;
    }
  }

  // The box the screen showing has over the window, as HTML, or "".
  function screenBox() {
    const screen = registry[state.screen];
    if (!screen || !screen.box) return "";
    try {
      return screen.box.draw() || "";
    } catch (err) {
      console.error(err);
      showError(unexpected(err));
      return "";
    }
  }

  function closeScreenBox() {
    const screen = registry[state.screen];
    if (screen && screen.box) screen.box.close();
  }

  // The screen's box as it was drawn last: its shade, whether it was open, and whether a question or the
  // close box was over it (`covered`). `opener` had the focus when it opened, and `held` had it in the box
  // when something came over that.
  const over = { shade: null, open: false, covered: false, opener: null, held: null };

  // The focus for the screen's box, once the layer is drawn: into it when it opens, back to where it was
  // in it when what was over it has gone, and back to what opened it when it closes.
  function focusScreenBox(open, covered) {
    const opens = open && !over.open;
    const closes = !open && over.open;
    const uncovered = over.covered && !covered;
    over.open = open;
    over.covered = covered;
    if (opens || closes) clicks.rest = true;
    if (covered) return;
    let target = null;
    if (closes) target = over.opener;
    else if (open && uncovered && over.held && over.shade.contains(over.held)) target = over.held;
    else if (opens || (open && uncovered)) target = over.shade.querySelector('[aria-current="true"]') || firstStop(over.shade);
    // The page under it stays where it was.
    if (target && target.isConnected) target.focus({ preventScroll: closes });
  }

  // What's over the window: the screen's own box, then a task's question (on whichever screen is
  // showing, unless that screen draws it itself), and above it the close box. Focus moves into a box
  // when it first appears: its text box, else its main button.
  function drawLayer() {
    const box = state.box;
    const task = state.task;
    // The first launch draws its questions in the page, so there is no box over the window.
    const inPage = state.first || ownedHere(task);
    const asking = !inPage && !!(task && task.state === "asking" && task.question);
    // The screen's shade is always drawn, hidden while it's empty: a box after one that came and went
    // would move, and lose its focus and what's typed in it.
    const own = screenBox();
    let html = '<div class="shade" data-key="screen-box"' + (own ? ">" + own : " hidden>") + "</div>" + (inPage ? "" : parts.questionBox(task));
    if (box && box.kind === "closing") {
      html += parts.dialog({
        title: box.words.title,
        text: box.words.text,
        buttons: [
          { label: box.words.keep, act: "close.cancel", off: box.sending },
          { label: box.words.confirm, act: "close.confirm", primary: true, off: box.sending },
        ],
      });
    } else if (box && box.kind === "stopping") {
      html += parts.dialog({ title: box.words.title, text: box.words.text });
    } else if (box && box.kind === "stopped") {
      // The servers stopped for closing: whether everyone was saved, and Close.
      html += parts.dialog({
        title: box.words.title,
        text: box.words.text,
        buttons: [{ label: box.words.close, act: "window.close", primary: true, off: box.sending }],
      });
    }
    const shown = (asking ? "question " + task.question.id : "") + "|" + (box ? box.kind : "");
    const before = el.layer.__shown || "|";
    const covered = asking || !!box;
    const at = document.activeElement;
    if (own && !over.open) over.opener = el.screen.contains(at) ? at : null;
    if (covered && !over.covered) over.held = over.shade && over.shade.contains(at) ? at : null;
    render(el.layer, html);
    el.layer.__shown = shown;
    over.shade = el.layer.querySelector('[data-key="screen-box"]');
    focusScreenBox(!!own, covered);
    if (shown === before) return;
    // The newest box that just appeared gets the focus; when the close box goes and a question
    // still shows, the focus goes back to the question's box.
    const qbox = el.layer.querySelector(".qbox");
    let fresh = null;
    if (box && before.split("|")[1] !== box.kind) fresh = el.layer.querySelector(".dialog");
    else if (!box && before.split("|")[1] && asking) fresh = qbox;
    else if (asking && before.split("|")[0] !== shown.split("|")[0]) fresh = qbox;
    if (!fresh) return;
    const first = fresh.querySelector("input.field:not([disabled])") || fresh.querySelector(".btn.primary:not(.off)") || fresh.querySelector(".btn:not(.off)");
    if (first) first.focus();
  }

  // ---- What the player does ----

  const actions = {
    "menu.go": function (id) { go(id); },
    // The screen's box closes: its Cancel, Escape, or a click outside it.
    "box.close": function () {
      closeScreenBox();
      redraw();
    },
    "activity.toggle": function () { return state.activity.open ? closeActivity() : openActivity(); },
    "activity.close": function () { closeActivity(); },
    "log.open": function () { return call("log.open"); },
    // Hidden until the next launch; the engine sends the facts without it.
    "reminder.close": function () { return call("reminder.close"); },
    "activity.copy": function () {
      return call("activity.copy").then(function () {
        state.activity.copiedAt = Date.now();
        drawActivity();
        setTimeout(drawActivity, 1600);
      });
    },
    "error.close": function (id) {
      state.errors = state.errors.filter(function (e) { return e.id !== id; });
      drawCards();
    },
    "close.cancel": function () {
      state.box = null;
      drawLayer();
      return call("close.cancel");
    },
    "close.confirm": function () {
      const box = state.box;
      if (box) box.sending = true;
      drawLayer();
      return call("close.confirm").then(null, function (err) {
        if (state.box === box && box) {
          box.sending = false;
          drawLayer();
        }
        throw err;
      });
    },
    // The stopped box's Close: the window closes (refused while a task runs).
    "window.close": function () {
      const box = state.box;
      if (box) box.sending = true;
      drawLayer();
      return call("window.close").then(null, function (err) {
        if (state.box === box && box) {
          box.sending = false;
          drawLayer();
        }
        throw err;
      });
    },
  };

  function failed(err) {
    if (err && err.shown) return;
    if (err && typeof err.text === "string") {
      showError(err.text);
      return;
    }
    console.error(err);
    showError(unexpected(err));
  }

  function run(name, arg, element) {
    const screen = registry[state.screen];
    const own = screen && screen.actions;
    const handler = actions[name] || parts.actions[name] || (own && typeof own[name] === "function" ? own[name].bind(own) : null);
    if (!handler) {
      console.error("There's no action named " + name);
      return;
    }
    let result;
    try {
      result = handler(arg, element);
    } catch (err) {
      failed(err);
      return;
    }
    if (result && typeof result.then === "function") result.then(null, failed);
  }

  function argOf(element) {
    const text = element.getAttribute("data-arg");
    if (text === null) return { ok: true, arg: undefined, text: null };
    try {
      return { ok: true, arg: JSON.parse(text), text: text };
    } catch (err) {
      console.error(err);
      return { ok: false };
    }
  }

  // `pressed` is what the mouse was last pressed on. `rest`: the screen's box has opened or closed since
  // a first press, so if that was a double click, the rest isn't for what's there now: a set picked with
  // one never creates the disc whose Create was under it, and the second press neither opens a drop-down
  // there nor takes the focus.
  const clicks = { pressed: null, rest: false };
  document.addEventListener("mousedown", function (event) {
    clicks.pressed = event.target;
    if (event.detail <= 1) clicks.rest = false;
    else if (clicks.rest) event.preventDefault();
  });

  document.addEventListener("click", function (event) {
    if (event.detail > 1 && clicks.rest) return;
    // Outside the screen's box, and not at the end of a drag that began inside it.
    if (event.target === over.shade && clicks.pressed === over.shade) {
      run("box.close");
      return;
    }
    const target = event.target && event.target.closest ? event.target.closest("[data-act]") : null;
    if (!target) return;
    if (target.classList.contains("off") || target.getAttribute("aria-disabled") === "true") return;
    const parsed = argOf(target);
    if (!parsed.ok) return;
    const name = target.getAttribute("data-act");
    parts.clicked(name, parsed.text);
    run(name, parsed.arg, target);
  });

  // What Tab stops at in a box.
  function stopsIn(box) {
    return Array.prototype.filter.call(
      box.querySelectorAll("input, button, select, textarea, [tabindex]"),
      function (node) { return !node.disabled && !node.classList.contains("off") && node.getAttribute("tabindex") !== "-1"; });
  }

  // Where the focus starts in the screen's box: its first stop, and its Cancel only when there's no other.
  function firstStop(box) {
    const stops = stopsIn(box);
    return stops.find(function (node) { return node.getAttribute("data-act") !== "box.close"; }) || stops[0] || null;
  }

  // While a box shows, Tab and Shift+Tab stay inside the topmost one: the close box, else the
  // question's, else the screen's own. Nothing behind it can be reached with the keyboard.
  function keepTabInside(event) {
    const dialogs = el.layer.querySelectorAll(".dialog");
    const box = dialogs.length ? dialogs[dialogs.length - 1] : el.layer.querySelector(".qbox") || (over.open ? over.shade : null);
    if (!box) return;
    const stops = stopsIn(box);
    event.preventDefault();
    if (!stops.length) return;
    const at = stops.indexOf(document.activeElement);
    let next;
    if (at < 0) next = event.shiftKey ? stops[stops.length - 1] : stops[0];
    else if (event.shiftKey) next = stops[(at + stops.length - 1) % stops.length];
    else next = stops[(at + 1) % stops.length];
    next.focus();
  }

  document.addEventListener("keydown", function (event) {
    if (event.key === "Tab") {
      keepTabInside(event);
    } else if (event.key === "Enter") {
      // Enter held down counts once: it never adds or creates again, nor presses what has the focus by
      // then. Only a step's − and + go on.
      const on = event.target && event.target.closest ? event.target : null;
      if (event.repeat && on && on.closest("[data-act]") && !on.closest(".ch-step")) event.preventDefault();
      const field = on ? on.closest("[data-submit]") : null;
      if (!field || field.disabled) return;
      event.preventDefault();
      if (event.repeat) return;
      const parsed = argOf(field);
      if (parsed.ok) run(field.getAttribute("data-submit"), parsed.arg, field);
    } else if (event.key === "Escape") {
      // The screen's box first, unless a question or the close box is over it: those aren't closed by Escape.
      if (over.open) {
        if (!over.covered) run("box.close");
      } else if (state.activity.open) {
        closeActivity();
      }
    }
  });

  document.addEventListener("input", function (event) {
    const key = event.target && event.target.getAttribute ? event.target.getAttribute("data-input") : null;
    if (key) parts.typed(key, event.target.value);
  });

  // A drop-down list with data-pick="<action>" (a Change row's): picking runs the action with its
  // data-arg and the list, which the action reads the picked value from. A field of a form (a stat
  // line's list and its boxes) has data-field="<name>" too: what it holds is in the arg under that
  // name, and a box runs the action at each key.
  function picked(event) {
    const field = event.target && event.target.closest ? event.target.closest("[data-pick]") : null;
    if (!field || field.disabled || event.type !== (field.nodeName === "SELECT" ? "change" : "input")) return;
    const parsed = argOf(field);
    if (!parsed.ok) return;
    const name = field.getAttribute("data-field");
    if (name) parsed.arg[name] = field.value;
    run(field.getAttribute("data-pick"), parsed.arg, field);
  }
  document.addEventListener("change", picked);
  document.addEventListener("input", picked);

  // ---- Events from the engine ----

  function setTheme(theme) {
    if (!theme || typeof theme !== "object") return;
    state.theme = theme;
    document.documentElement.setAttribute("data-theme", theme.dark ? "dark" : "light");
  }

  function setFacts(facts) {
    if (!facts || typeof facts !== "object") return;
    state.facts = facts;
    loadScripts();
    if (!state.ready) return;
    if (state.screen && !state.first && !entryFor(state.screen)) {
      // The screen showing has left the menu (Battles on Upstream remielle): back to the first.
      const first = entries().find(function (entry) { return !entry.off; });
      if (first) {
        go(first.id);
        return;
      }
    }
    redraw();
    // The reminder comes and goes with the facts.
    drawActivity();
  }

  function setTask(task) {
    const before = state.task;
    state.task = task && typeof task === "object" ? task : null;
    if (!state.ready) return;
    const here = state.screen;
    if ((state.task && state.task.screen === here) || (before && before.screen === here)) drawScreen();
    drawMenu();
    drawLayer();
  }

  on("facts", setFacts);
  on("activity", addLine);
  on("task", setTask);
  // `update` (an update check has ended, no data) goes to the screens that show what it found:
  // Update, and Settings' About. Each listens with engine.on.
  // `changed` ({screen, ok}: a change sent from a Change screen has ended, its lines in the
  // Activity and its refusal, if any, on an error card already) goes to the screen named, which
  // reads its facts again. The facts' `sending` is true while a change is being sent.
  // Browse…'s pick: it fills the waiting question's box and the focus goes to its OK, so Enter
  // sends it. A pick for a question that isn't showing is let go.
  on("browsed", function (data) {
    const q = state.task && state.task.state === "asking" ? state.task.question : null;
    if (!data || !q || q.id !== data.question || typeof data.path !== "string") return;
    const key = "question-" + q.id;
    parts.typed(key, data.path);
    redraw();
    const box = document.querySelector('[data-key="' + key + '"]');
    if (!box) return;
    const field = box.querySelector("input.field");
    // A box already typed in keeps what it shows when its value attribute changes.
    if (field) field.value = data.path;
    const ok = box.querySelector(".btn.primary:not(.off)");
    if (ok) ok.focus();
  });
  // The first launch is over (something is set up and the player goes on, or a terminal did it):
  // the menu and the Activity strip come, and the window opens Play.
  on("first", function (data) {
    if (data !== false || !state.first) return;
    state.first = false;
    document.body.classList.remove("first");
    state.screen = null;
    drawActivity();
    // The menu's rows may have changed with the install (Battles is left out on Upstream).
    go("play");
    call("facts").then(setFacts, function () {});
  });
  on("theme", function (theme) {
    setTheme(theme);
    if (state.ready) drawScreen();
  });
  on("closing", function (data) {
    // Null data: the task ended by itself, so the close box has no use now.
    if (data === null || data === undefined) {
      if (state.box && state.box.kind === "closing") {
        state.box = null;
        drawLayer();
      }
      return;
    }
    state.box = { kind: "closing", words: data, sending: false };
    drawLayer();
  });
  on("stopping", function (data) {
    state.box = { kind: "stopping", words: data || {} };
    drawLayer();
  });
  // The servers stopped for closing (Play's run): the box says whether everyone was saved, and its
  // Close closes the window.
  on("stopped", function (data) {
    state.box = { kind: "stopped", words: data || {}, sending: false };
    drawLayer();
  });
  on("error", function (data) {
    showError(data && data.text);
  });

  // ---- Drag and drop ----

  // Nothing dropped on the window is ever opened or shown: every drag and drop is cancelled here.
  // A question that wants a file or folder (its box has data-drop) shows it can take one, and a
  // drop posts the dropped items for the engine, which fits them to the question.
  function carriesFiles(e) {
    const types = e.dataTransfer && e.dataTransfer.types;
    return !!types && Array.prototype.indexOf.call(types, "Files") >= 0;
  }

  function dropTarget() {
    return document.querySelector("[data-drop]");
  }

  function stopDragging() {
    document.body.classList.remove("dragging");
  }

  document.addEventListener("dragover", function (e) {
    e.preventDefault();
    if (carriesFiles(e) && dropTarget()) {
      if (e.dataTransfer) e.dataTransfer.dropEffect = "copy";
      document.body.classList.add("dragging");
    } else if (e.dataTransfer) {
      e.dataTransfer.dropEffect = "none";
    }
  });
  document.addEventListener("dragleave", function (e) {
    // Leaving the window itself (no element is entered), not just moving between its parts.
    if (!e.relatedTarget) stopDragging();
  });
  document.addEventListener("drop", function (e) {
    e.preventDefault();
    stopDragging();
    const target = dropTarget();
    if (!target || !carriesFiles(e)) return;
    const question = parseInt(target.getAttribute("data-drop"), 10);
    if (!Number.isInteger(question)) return;
    // WebView2 gives a dropped item's path through its File object, for a folder too; a file
    // system handle from a drop arrives empty. The files are only readable during the event.
    const files = Array.prototype.slice.call(e.dataTransfer.files || []);
    call("drop", { question: question }, { objects: files }).catch(function () { /* the engine's refusal is on screen already */ });
  });

  // ---- Start ----

  window.engine = { call: call, on: on };
  window.screens = screens;
  window.app = { state: state, go: go, redraw: redraw, error: showError };

  // Until hello answers, <html> has no theme, so the page is see-through and the window's own
  // background (already in the theme's colour) shows: no flash of the wrong colour.
  call("hello").then(function (hello) {
    const h = hello || {};
    state.version = h.version || null;
    setTheme(h.theme);
    state.task = h.task || null;
    if (h.latest) state.latest = h.latest;
    state.first = h.first === true;
    document.body.classList.toggle("first", state.first);
    state.ready = true;
    setFacts(h.facts);
    if (state.first) {
      // The first launch has one screen of its own, which is no menu row.
      state.screen = "welcome";
      el.screen.innerHTML = "";
      el.screen.__html = null;
      show("welcome");
      redraw();
      drawCards();
    } else {
      const start = h.screen && entryFor(h.screen) ? h.screen : (entries().find(function (entry) { return !entry.off; }) || {}).id;
      if (start) go(start);
    }
    drawActivity();
  }, function () {
    if (!document.documentElement.getAttribute("data-theme")) {
      const dark = !!(window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches);
      setTheme({ setting: "follow", dark: dark });
    }
    drawActivity();
  });
})();
