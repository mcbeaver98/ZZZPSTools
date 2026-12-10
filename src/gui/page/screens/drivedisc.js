// The Drive disc screen (spec 8): on the left the Player UID box with Kick, the Disc set ID box and
// the grid of sets, lowest ID first, with their bonuses on hover; on the right the one picked with its
// bonuses, the disc's Slot, Level, main stat and substats, and Add to player. The engine's
// `drivedisc.view` says what to show, `drivedisc.form` settles the form and says what Add waits for,
// and `drivedisc.add` sends one through the Change lane. gear.js does what every screen that adds gear
// does, the set picked, the ID box and the form's asking too; this draws what the engine says and sends
// what the player does.
(function () {
  "use strict";

  const parts = window.parts;
  const esc = parts.esc;

  // The disc as the player has set it, kept until the window closes, the same whichever set is picked.
  const form = window.gear.form({ call: "drivedisc.form", blank: null });

  const gear = window.gear.screen({
    id: "drivedisc",
    title: "Drive disc",
    idBox: "Disc set ID",
    form: form,
  });

  // Add waits while the engine says why not yet; gear.off() waits for its answer.
  function waits() {
    return gear.off() || !!form.reply().why;
  }

  // ---- The form's stats, by the line's key: "main", or "sub.0" to "sub.3" ----

  function statOf(f, key) {
    return key === "main" ? f.disc.main : f.disc.subs[Number(key.slice("sub.".length))];
  }

  // ---- Drawing ----

  // "2-piece: …" in the game's colours. Always drawn, hidden with no bonus, so nothing under it moves
  // and loses its focus when another set shows.
  function bonus(key, label, spans) {
    const none = !spans.length;
    return '<div class="ch-note" data-key="' + key + '"' + (none ? " hidden>" : ">" + esc(label) + parts.spans(spans)) + "</div>";
  }

  function fields() {
    const r = form.reply();
    if (!r) return "";
    const now = form.now();
    const line = function (key, label, options, rolls) {
      return parts.statLine({ key: key, label: label, options: options, stat: statOf(now, key), rolls: rolls, set: "drivedisc.stat" });
    };
    return r.rows.map(function (row) { return parts.changeRow(row, now[row.key], "drivedisc.set"); }).join("") +
      '<div class="ch-row ds-main" data-key="main"><span class="ch-label">Main stat</span>' + line("main", "Main stat", r.mains, null) + "</div>" +
      '<div class="ch-sep" data-key="sep-subs"></div><div class="ch-row" data-key="subs"><span class="ch-group">Substats</span></div>' +
      now.disc.subs.map(function (sub, i) { return line("sub." + i, "Substat " + (i + 1), r.stats, r.rolls); }).join("") +
      '<div class="ch-note" data-key="note">' + esc(r.note) + "</div>";
  }

  // Why Add is off, and Add. The line is always drawn too, or Add would lose its focus when it goes.
  function add() {
    const r = form.reply();
    if (!r) return "";
    return '<div class="ch-acts" data-key="acts"><div class="ch-why" data-key="why"' + (r.why ? "" : " hidden") + ">" + esc(r.why) + "</div>" +
      parts.button(r.button, "drivedisc.add", { primary: true, off: waits() }) + "</div>";
  }

  function right(p) {
    return '<div class="ch-right" data-key="right" aria-label="' + esc(p.name) + '">' +
      '<div class="ch-who" data-key="who">' + parts.pic(p.pic, 88, true) + "<div><h4>" + esc(p.name) + "</h4>" +
      (p.note ? '<div class="ch-note" data-key="by-id">' + esc(p.note) + "</div>" : "") + bonus("two", "2-piece: ", p.two) + "</div></div>" +
      bonus("four", "4-piece: ", p.four) + '<div class="ch-sep" data-key="sep"></div>' + fields() + add() + "</div>";
  }

  function draw() {
    const data = gear.data();
    if (!data) {
      return '<section class="ch-wrap" aria-label="Drive disc"><div class="ch-left" data-key="left">' +
        '<div class="note" data-key="loading">Loading…</div></div></section>';
    }
    const p = gear.panel();
    return '<section class="ch-wrap" aria-label="Drive disc"><div class="ch-left" data-key="left">' + gear.head() + gear.say() +
      '<div class="ch-tools" data-key="tools">' + gear.idBox() + "</div>" +
      parts.tileGrid(data.tiles, p ? p.id : null, "drivedisc.pick", data.empty, true) + "</div>" + (p ? right(p) : "") + "</section>";
  }

  // ---- What the player does ----

  window.screens.add("drivedisc", {
    draw: draw,
    show: gear.show,
    actions: Object.assign({}, gear.actions, {
      // Slot or Level.
      "drivedisc.set": function (arg) {
        return form.edit(function (f) { f[arg.key] = arg.value; });
      },
      // A stat line: its drop-down, its rolls, or a key typed in one of its boxes.
      "drivedisc.stat": function (arg, element) { return form.stat(arg, statOf, element); },
      // One disc of the set shown, with the form as the engine answered it.
      "drivedisc.add": function () {
        const p = gear.panel();
        if (!p || waits()) return undefined;
        return gear.send("drivedisc.add", { id: p.id, form: form.reply().form });
      },
    }),
  });
})();
