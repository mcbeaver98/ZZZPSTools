// The Discset screen (spec 8): all six Drive discs on one page. On top the 4-piece set for discs 1 to 4
// and the 2-piece set for discs 5 and 6, the level for all six, Create all six and Clear all; then the
// six discs, each with its main stat, substats, rolls, Clear, Create and Copy substats to all; then the
// rolls of all six added up. A click on a set opens a box over the window to pick another (app.js shows
// it). The engine's `discset.view` says what the sets and the box show, `discset.form` settles the form
// and says what each button waits for, and `discset.create` sends one disc or all six through the Change
// lane. gear.js does what every screen that adds gear does; this draws what the engine says, and sends
// what the player does.
(function () {
  "use strict";

  const parts = window.parts;
  const esc = parts.esc;

  // The sets, the level and the six discs as the player has set them, kept until the window closes.
  const form = window.gear.form({ call: "discset.form", blank: null });

  // Whose box is open: "four", "two" or null.
  let choosing = null;

  const gear = window.gear.screen({
    id: "discset",
    title: "Discset",
    form: form,
    args: function () {
      const now = form.now();
      return { four: now ? now.four : null, two: now ? now.two : null };
    },
    // A set the build doesn't have any more comes back as not chosen: the form lets it go too. Not when the
    // list couldn't be read: then the sets may still be there, and Create waits until it can.
    came: function (data, asked) {
      if (data.empty) return undefined;
      const now = form.now();
      const gone = data.sets.filter(function (s) { return s.id === null && asked[s.half] !== null && now[s.half] === asked[s.half]; });
      if (!gone.length) return undefined;
      return form.edit(function (f) { gone.forEach(function (s) { f[s.half] = null; }); });
    },
  });

  function setOf(half) {
    return gear.data().sets.find(function (s) { return s.half === half; });
  }

  // What disc `which`'s Create, or Create all six (0), waits for, in the engine's words, or null.
  function whyNot(which) {
    const r = form.reply();
    return which ? r.discs[which - 1].why : r.all.why;
  }

  // It waits for that, and until the sets shown are the form's, so what's created is what's shown;
  // gear.off() waits for the rest.
  function waits(which) {
    return gear.off() || gear.data().sets.some(function (s) { return s.id !== form.now()[s.half]; }) || !!whyNot(which);
  }

  // ---- The form's stats, by the line's key: the disc's number, then "main" or "sub.0" to "sub.3" ----

  function statOf(f, key) {
    const at = key.split(".");
    const disc = f.discs[Number(at[0]) - 1];
    return at[1] === "main" ? disc.main : disc.subs[Number(at[2])];
  }

  // ---- Drawing ----

  // What a Create that is off says on hover: its own reason, or, when the sets' list couldn't be read
  // (so the sets chosen can't be checked), the engine's words for that.
  function hover(which) {
    const data = gear.data();
    return whyNot(which) || (data.empty && waits(which) ? data.empty : null);
  }

  // Create, or Create all six; what it waits for is its hover text.
  function create(which, label, primary) {
    return parts.button(label, "discset.create", { primary: primary, off: waits(which), title: hover(which), arg: which });
  }

  // A set's picture, "?" while none is chosen; `hover` is what it says on hover.
  function setPic(s, size, hover) {
    return parts.pic(Object.assign({}, s.pic || { letter: "?" }, { name: hover }), size, true);
  }

  function setBox(s) {
    const bonus = function (label, spans) {
      return spans.length ? '<span class="ch-note ds-bonus">' + esc(label) + parts.spans(spans) + "</span>" : "";
    };
    return '<button type="button" class="ds-set" data-key="set-' + esc(s.half) + '" aria-haspopup="dialog" data-act="discset.choose" data-arg="' +
      esc(JSON.stringify(s.half)) + '" title="' + esc(s.hover) + '">' + setPic(s, 48, s.hover) + '<span class="ds-text"><span class="pc grad">' + esc(s.pc) +
      "</span> <b>" + esc(s.name) + '</b> <span class="ch-note">' + esc(s.where) + "</span>" + bonus("2-piece: ", s.two) + bonus("4-piece: ", s.four) + "</span></button>";
  }

  function top(data, r) {
    return '<div class="ds-top" data-key="top">' + data.sets.map(setBox).join("") + '<div class="ds-side" data-key="side">' +
      parts.changeRow(r.row, form.now().level, "discset.set") + create(0, r.all.button, true) + parts.button("Clear all", "discset.clear", { arg: 0 }) + "</div></div>";
  }

  // "Crit Rate ×3"
  function counted(list) {
    return list.map(function (c) { return "<span>" + esc(c.label) + " <b>&times;" + esc(c.count) + "</b></span>"; }).join("");
  }

  function card(d, r) {
    const n = d.disc;
    const disc = form.now().discs[n - 1];
    const line = function (key, label, options, rolls) {
      return parts.statLine({ key: n + "." + key, label: d.title + ", " + label, options: options, stat: statOf(form.now(), n + "." + key), rolls: rolls, set: "discset.stat" });
    };
    // The picture has a place of its own: one that came or went before the buttons would move them.
    return '<section class="ds-disc" data-key="disc-' + esc(n) + '" aria-label="' + esc(d.title) + '"><h4><span>' + setPic(setOf(d.half), 20, d.set) +
      "</span><span>" + esc(d.title) + '</span><small title="' + esc(d.set) + '">' + esc(d.set) + '</small><span class="ds-acts">' + parts.button("Clear", "discset.clear", { arg: n }) +
      create(n, "Create", false) + "</span></h4>" +
      (d.mains ? line("main", "main stat", d.mains, null) : '<div class="ds-fixed" data-key="main">' + esc(d.main) + "</div>") +
      disc.subs.map(function (sub, i) { return line("sub." + i, "substat " + (i + 1), r.stats, r.rolls); }).join("") +
      '<div class="ds-rolls" data-key="rolls">' + (d.lines.length ? counted(d.lines) : "<span>" + esc(d.none) + "</span>") + "</div>" +
      '<button type="button" class="ch-link" data-key="copy" data-act="discset.copy" data-arg="' + esc(n) + '">Copy substats to all</button></section>';
  }

  function totals(r) {
    return '<section class="ds-total" data-key="total" aria-label="Total rolls across all six discs"><h4><span>Total rolls across all six discs</span><span class="push">' +
      esc(r.total) + '</span></h4><div class="ds-sums">' + r.totals.map(function (c) {
      return "<div" + (c.count ? "" : ' class="zero"') + "><span>" + esc(c.label) + "</span><b>&times;" + esc(c.count) + "</b></div>";
    }).join("") + '</div><div class="ch-note">' + esc(r.note) + "</div></section>";
  }

  function draw() {
    const data = gear.data();
    const r = form.reply();
    if (!data || !r) return '<section class="ds" aria-label="Discset"><div class="note" data-key="loading">Loading…</div></section>';
    return '<section class="ds" aria-label="Discset">' + gear.head() + gear.say() + top(data, r) +
      '<div class="ds-board" data-key="board">' + r.discs.map(function (d) { return card(d, r); }).join("") + "</div>" + totals(r) + "</section>";
  }

  // The box over the window: the build's sets, with the one chosen marked.
  function drawBox() {
    const data = gear.data();
    if (!choosing || !data) return "";
    const title = setOf(choosing).title;
    return '<div class="pickbox" role="dialog" aria-modal="true" data-key="pick-' + esc(choosing) + '" aria-label="' + esc(title) + '"><div class="ch-head" data-key="head"><h3>' +
      esc(title) + "</h3>" + parts.button("Cancel", "box.close") + "</div>" +
      parts.tileGrid(data.tiles, form.now()[choosing], "discset.pick", data.empty, true) + "</div>";
  }

  // ---- What the player does ----

  window.screens.add("discset", {
    draw: draw,
    show: gear.show,
    box: { draw: drawBox, close: function () { choosing = null; } },
    actions: Object.assign({}, gear.actions, {
      // A set box: the box with the sets opens.
      "discset.choose": function (half) {
        choosing = half;
        window.app.redraw();
      },
      // A set in it: the box closes, and the form and the view are asked with it.
      "discset.pick": function (id) {
        const half = choosing;
        choosing = null;
        return Promise.all([form.edit(function (f) { f[half] = id; }), gear.refresh()]);
      },
      // The level.
      "discset.set": function (arg) {
        return form.edit(function (f) { f[arg.key] = arg.value; });
      },
      // A stat line: its drop-down, its rolls, or a key typed in one of its boxes.
      "discset.stat": function (arg, element) { return form.stat(arg, statOf, element); },
      // Clear puts disc `n` back to the blank form's; Clear all (0) everything, the sets and the level too.
      "discset.clear": function (n) {
        const blank = form.blank();
        if (n) return form.edit(function (f) { f.discs[n - 1] = blank.discs[n - 1]; });
        return Promise.all([form.edit(function (f) { Object.assign(f, blank); }), gear.refresh()]);
      },
      // Disc `n`'s four substats, with their rolls and what's typed in their boxes, on the other five too.
      "discset.copy": function (n) {
        return form.edit(function (f) {
          const subs = f.discs[n - 1].subs;
          f.discs.forEach(function (disc) { disc.subs = subs.map(function (sub) { return Object.assign({}, sub); }); });
        });
      },
      // Disc `which`, or all six (0), with the form as the engine answered it.
      "discset.create": function (which) {
        if (waits(which)) return undefined;
        return gear.send("discset.create", { which: which, form: form.reply().form });
      },
    }),
  });
})();
