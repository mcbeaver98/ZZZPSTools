// The Loadout screen (its design, 4): a character, their W-Engine and the two sets on top, each a box to
// pick from; on the left the W-Engine's level and Phase, the main stats and the rolls for the whole set; on
// the right the stats the game would show, and the buttons that put it on, create it or clear it; and under
// them the six discs, folded until they're opened. The engine's `loadout.form` settles all of it, works out
// what a click does, and says every number and why a button waits; `loadout.view` says what the boxes hold;
// `loadout.create` and `loadout.puton` send it through the Change lane. gear.js does what every screen that
// adds gear does; this draws what the engine says, and sends what the player does.
(function () {
  "use strict";

  const parts = window.parts;
  const esc = parts.esc;

  // What the player has set up, kept until the window closes.
  const form = window.gear.form({
    call: "loadout.form", blank: null, fresh: true,
    args: function () { return { uid: gear.boxText() }; },
  });

  // Whose box is open: "who", "engine", "four", "two" or null, and whether the W-Engines' shows every one.
  let choosing = null;
  let every = false;
  // What the view's answer was asked with, so a box never shows another character's W-Engines.
  let held = null;
  // The discs that are open, by number.
  const opened = {};
  // The stats shown last, {who, sheet}, for while the save is being written.
  let kept = null;

  const gear = window.gear.screen({
    id: "loadout",
    title: "Loadout",
    form: form,
    args: function () {
      const now = form.now();
      return { who: now ? now.who : null, all: every };
    },
    came: function (data, asked) { held = asked; },
  });

  // Put on and the Creates wait for `why`, the engine's words, and gear.off() for the rest.
  function waits(why) { return gear.off() || !!why; }

  // The {pick, id, value, rolls} of "5.main" or "5.sub.2".
  function statOf(f, key) {
    const at = key.split(".");
    const disc = f.discs[Number(at[0]) - 1];
    return at[1] === "main" ? disc.main : disc.subs[Number(at[2])];
  }

  // ---- The four boxes ----

  function topBox(key, b, fit) {
    const bonus = function (label, spans) {
      return spans.length ? '<span class="ch-note ds-bonus">' + esc(label) + parts.spans(spans) + "</span>" : "";
    };
    return '<button type="button" class="ds-set' + (b.off ? " off" : "") + '" data-key="box-' + esc(key) + '" aria-haspopup="dialog" title="' + esc(b.hover) + '"' +
      (b.off ? ' aria-disabled="true"' : parts.act("loadout.choose", key)) + ">" + parts.pic(Object.assign({}, b.pic || { letter: "?" }, { name: b.hover }), 48, fit) +
      '<span class="ds-text">' + (b.pc ? '<span class="pc grad">' + esc(b.pc) + "</span> " : "") + "<b>" + esc(b.name) + "</b>" +
      (b.where ? ' <span class="ch-note lo-where">' + esc(b.where) + "</span>" : "") +
      b.lines.map(function (line) { return '<span class="ch-note lo-under">' + esc(line) + "</span>"; }).join("") +
      bonus("2-piece: ", b.two) + bonus("4-piece: ", b.four) + "</span></button>";
  }

  // ---- The left side: the W-Engine, the main stats and the rolls ----

  function engineLine(r) {
    const engine = form.now().engine;
    const rows = r.engine_rows;
    return '<div class="lo-line" data-key="engine"><b>W-Engine</b>' + (engine && rows
      ? parts.changeRow(rows.level, engine.level, "loadout.engine") + '<span class="ch-note">' + esc(rows.modification) + "</span>" + parts.changeRow(rows.phase, engine.phase, "loadout.engine")
      : '<span class="ch-note">' + esc(r.no_engine) + "</span>") + "</div>";
  }

  function mainsLine(r) {
    return '<div class="lo-line lo-mains" data-key="mains"><b>Main stats</b>' + r.mains.map(function (m) {
      const key = m.disc + ".main";
      return '<div class="lo-main" data-key="' + key + '"><span>' + esc(m.label) + "</span>" +
        parts.statLine({ key: key, label: m.label + ", main stat", options: m.options, stat: statOf(form.now(), key), rolls: null, set: "loadout.stat" }) + "</div>";
    }).join("") + "</div>";
  }

  function rollRow(one) {
    // The step is at the count, so what it gives is one more or one less.
    const step = parts.step(one.label + ", rolls for the whole set", one.count, 0, Infinity, function (n) {
      return parts.act("loadout.roll", { key: one.key, by: n - one.count });
    }, one.more);
    return '<div class="lo-roll" data-key="roll-' + esc(one.key) + '"><span>' + esc(one.label) + "</span><em>" + esc(one.sum) + "</em>" + step +
      '<small class="' + (one.over ? "lo-over" : one.low ? "lo-low" : "") + '">' + (one.limit === null ? "" : "/ " + esc(one.limit)) + "</small></div>";
  }

  // A drop-down next to the TC standard.
  function setting(key, label, options, value, title) {
    return '<label class="lo-pick" data-key="set-' + key + '"' + (title ? ' title="' + esc(title) + '"' : "") + "><span>" + esc(label) + '</span><select class="select" data-pick="loadout.setting" data-field="value" data-arg="' +
      esc(JSON.stringify({ key: key })) + '">' + options.map(function (o) {
      return '<option value="' + esc(o.value) + '"' + (o.value === value ? " selected" : "") + ">" + esc(o.label) + "</option>";
    }).join("") + "</select></label>";
  }

  function rollsPanel(r) {
    const now = form.now();
    const s = r.standard;
    return '<section class="ds-total lo-rolls" data-key="rolls" aria-label="' + esc(r.rolled.title) + '">' + engineLine(r) + mainsLine(r) +
      "<h4><span>" + esc(r.rolled.title) + '</span><span class="push' + (r.rolled.over ? " lo-over" : "") + '">' + esc(r.rolled.text) + "</span></h4>" +
      '<div class="lo-bar"' + (now.standard ? "" : " hidden") + '><i style="width:' + Number(r.rolled.part) + '%"></i></div>' +
      '<div class="lo-grid">' + r.rolls.map(rollRow).join("") + "</div>" +
      '<div class="lo-foot" data-key="foot">' + parts.check(s.label, "loadout.standard", now.standard, { title: s.hover }) +
      (now.standard ? setting("effective", s.effective.label, s.effective.options, String(now.effective)) : "") +
      (now.standard && s.plus ? setting("plus", s.plus.label, s.plus.options, now.plus === null ? "" : String(now.plus), s.plus.hover) : "") +
      (s.over ? '<span class="lo-over" data-key="over" role="status">' + esc(s.over) + "</span>" : "") + "</div></section>";
  }

  // ---- The right side: the stats and the buttons ----

  // The stats as the engine words them, or the last ones while the save is being written.
  function sheetOf(r) {
    const who = form.now().who;
    if (r.sheet.wait) return kept && kept.who === who ? kept.sheet : r.sheet;
    kept = { who: who, sheet: r.sheet };
    return r.sheet;
  }

  function statsPanel(r) {
    const s = sheetOf(r);
    return '<section class="ds-total lo-sheet" data-key="sheet" aria-label="' + esc(s.title) + '"><h4><span>' + esc(s.title) + "</span></h4>" +
      (s.rows.length ? '<div class="lo-stats" data-key="stats">' + s.rows.map(function (row) {
        return "<div" + (row.hover ? ' class="more" title="' + esc(row.hover) + '"' : "") + "><span>" + esc(row.label) + "</span><b>" + esc(row.value) + "</b></div>";
      }).join("") + "</div>" : "") +
      (s.note ? '<div class="ch-note" data-key="note">' + esc(s.note) + "</div>" : "") + "</section>";
  }

  function buttons(r) {
    return '<div class="ds-side lo-side" data-key="side">' + parts.changeRow(r.level, form.now().level, "loadout.level") +
      parts.button(r.put.label, "loadout.puton", { primary: true, off: waits(r.put.why), title: r.put.why }) +
      '<div class="ch-note lo-note" data-key="put-note">' + esc(r.put.note) + "</div>" +
      '<div class="lo-two">' + parts.button(r.all.label, "loadout.create", { off: waits(r.all.why), title: r.all.why, arg: 0 }) + parts.button("Clear all", "loadout.clear", { arg: 0 }) + "</div></div>";
  }

  // ---- The six discs ----

  function card(d, r) {
    const n = d.disc;
    const isOpen = !!opened[n];
    const disc = form.now().discs[n - 1];
    const lines = d.lines.length ? d.lines.map(function (c) { return "<span>" + esc(c.label) + " <b>&times;" + esc(c.count) + "</b></span>"; }).join("") : "<span>" + esc(d.none) + "</span>";
    const inside = !isOpen ? '<div class="lo-sum" data-key="sum">' + lines + "</div>" : disc.subs.map(function (sub, i) {
      const key = n + ".sub." + i;
      // A line with nothing picked has no rolls to change.
      return parts.statLine({ key: key, label: d.title + ", substat " + (i + 1), options: r.stats, stat: sub, rolls: sub.pick ? r.line_rolls : { min: 1, max: 1 }, set: "loadout.stat", why: d.more[i] });
    }).join("") + '<div class="ds-acts lo-acts" data-key="acts">' + parts.button("Clear", "loadout.clear", { arg: n }) +
      parts.button("Create", "loadout.create", { off: waits(d.why), title: d.why, arg: n }) + "</div>";
    return '<section class="ds-disc lo-disc' + (isOpen ? " open" : "") + '" data-key="disc-' + esc(n) + '" aria-label="' + esc(d.title) + '"><button type="button" class="lo-fold" data-key="fold" aria-expanded="' + isOpen + '"' +
      parts.act("loadout.fold", n) + '><span class="arr">&#9656;</span>' + parts.pic(Object.assign({}, d.pic || { letter: "?" }, { name: d.set }), 20, true) + "<b>" + esc(d.title) + '</b><small title="' + esc(d.set) + '">' + esc(d.set) + "</small>" +
      (d.mark ? '<span class="tag mini">' + esc(d.mark) + "</span>" : "") + '<span class="lo-is" title="' + esc(d.main) + '">' + esc(d.main) + "</span></button>" + inside + "</section>";
  }

  function allOpen() {
    return [1, 2, 3, 4, 5, 6].every(function (n) { return opened[n]; });
  }

  function draw() {
    const r = form.reply();
    if (!gear.data() || !r) return '<section class="ds" aria-label="Loadout"><div class="note" data-key="loading">Loading…</div></section>';
    return '<section class="ds lo" aria-label="Loadout">' + gear.head() + gear.say() +
      '<div class="ds-top" data-key="top">' + topBox("who", r.who, false) + topBox("engine", r.engine, true) + topBox("four", r.four, true) + topBox("two", r.two, true) + "</div>" +
      '<div class="lo-mid" data-key="mid">' + rollsPanel(r) + '<div class="lo-right" data-key="right">' + statsPanel(r) + buttons(r) + "</div></div>" +
      '<div class="lo-heading" data-key="discs"><b>The six discs</b><button type="button" class="ch-link"' + parts.act("loadout.foldall") + ">" + (allOpen() ? "Close all" : "Open all") + "</button></div>" +
      '<div class="ds-board" data-key="board">' + r.discs.map(function (d) { return card(d, r); }).join("") + "</div></section>";
  }

  // ---- The box over the window ----

  function drawBox() {
    const data = gear.data();
    const now = form.now();
    if (!choosing || !data || !now) return "";
    let list = data.who;
    let title = data.who.title;
    let extra = "";
    if (choosing === "engine") {
      list = data.engines;
      title = list.title;
      // Another character's, or the other chip's, until the view has answered for these.
      if (!held || held.who !== now.who || held.all !== every) list = { tiles: [], empty: "Loading…", chips: list.chips, note: null };
      extra = '<div class="lo-chips" data-key="chips">' + parts.chips(list.chips, null, "loadout.engines") + (list.note ? '<span class="ch-note">' + esc(list.note) + "</span>" : "") + "</div>";
    } else if (choosing !== "who") {
      list = data.sets;
      title = list[choosing];
    }
    const picked = choosing === "engine" ? now.engine && now.engine.id : now[choosing];
    return '<div class="pickbox" role="dialog" aria-modal="true" data-key="pick-' + esc(choosing) + '" aria-label="' + esc(title) + '"><div class="ch-head" data-key="head"><h3>' +
      esc(title) + "</h3>" + parts.button("Cancel", "box.close") + "</div>" + extra + parts.tileGrid(list.tiles, picked, "loadout.pick", list.empty, choosing !== "who") + "</div>";
  }

  // ---- What the player does ----

  // The view is read again with what the engine made of it: the W-Engines are the new character's.
  function thenRead(asking) {
    return Promise.resolve(asking).then(gear.refresh);
  }

  window.screens.add("loadout", {
    draw: draw,
    show: gear.show,
    box: { draw: drawBox, close: function () { choosing = null; every = false; } },
    actions: Object.assign({}, gear.actions, {
      // A box at the top: its box over the window opens.
      "loadout.choose": function (what) {
        choosing = what;
        window.app.redraw();
        return gear.refresh();
      },
      // A tile in it. A character comes with what they have on.
      "loadout.pick": function (id) {
        const what = choosing;
        // A second click on it: the first one picked.
        if (!what) return undefined;
        choosing = null;
        every = false;
        // The box goes at once, not when the engine has answered, which takes a while on a slow PC.
        window.app.redraw();
        if (what === "who" || what === "engine") return thenRead(form.act({ do: what, id: id }));
        return form.edit(function (f) {
          f[what] = id;
          // It counts for all of its discs from now on.
          for (let i = what === "four" ? 0 : 4; i < (what === "four" ? 4 : 6); i++) f.own[i] = null;
        });
      },
      // The W-Engines of their specialty, or all.
      "loadout.engines": function (value) {
        every = value === "all";
        window.app.redraw();
        return gear.refresh();
      },
      // The W-Engine's level, whose Modification follows it, and its Phase.
      "loadout.engine": function (arg) {
        return form.edit(function (f) {
          if (!f.engine) return;
          f.engine[arg.key] = arg.value;
          if (arg.key === "level") f.engine.star = null;
        });
      },
      "loadout.level": function (arg) {
        return form.edit(function (f) { f.level = arg.value; });
      },
      // A roll for the whole set, more or less: the engine knows on which disc.
      "loadout.roll": function (arg) { return form.act({ do: arg.by > 0 ? "more" : "less", key: arg.key }); },
      // A stat line: its drop-down, its rolls, or a key typed in one of its boxes.
      "loadout.stat": function (arg, element) {
        const change = "pick" in arg && arg.key.indexOf(".sub.") > 0 ? Object.assign({ rolls: 1 }, arg) : arg;
        return form.stat(change, statOf, element);
      },
      "loadout.standard": function () { return form.edit(function (f) { f.standard = !f.standard; }); },
      // Effective substats, and the substat its +2 is on.
      "loadout.setting": function (arg) {
        return form.edit(function (f) { f[arg.key] = arg.value === "" ? null : Number(arg.value); });
      },
      // Disc `n`, or all of it (0).
      "loadout.clear": function (n) { return form.act(n ? { do: "clear", disc: n } : { do: "clear" }); },
      // Disc `which`, or all six (0), with the form as the engine answered it.
      "loadout.create": function (which) {
        const r = form.reply();
        if (waits(which ? r.discs[which - 1].why : r.all.why)) return undefined;
        return gear.send("loadout.create", { which: which, form: r.form });
      },
      "loadout.puton": function () {
        const r = form.reply();
        if (waits(r.put.why)) return undefined;
        return gear.send("loadout.puton", { form: r.form });
      },
      // A disc's head opens it, or folds it again.
      "loadout.fold": function (n) {
        opened[n] = !opened[n];
        window.app.redraw();
      },
      "loadout.foldall": function () {
        const all = allOpen();
        for (let n = 1; n <= 6; n++) opened[n] = !all;
        window.app.redraw();
      },
    }),
  });
})();
