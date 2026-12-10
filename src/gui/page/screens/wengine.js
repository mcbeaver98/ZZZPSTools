// The W-Engine screen (spec 8): on the left the Player UID box with Kick, the search, the W-Engine
// ID box, the chips and the grid, lowest ID first; on the right the one picked, with its Level,
// Modification and Phase and Add to player. The engine's `wengine.view` says what to show, and
// `wengine.add` sends one through the Change lane. gear.js does what every screen that adds gear
// does, the one picked and the ID box too; this draws what the view says, keeps what the player has
// set, and sends what the player does.
(function () {
  "use strict";

  const parts = window.parts;
  const esc = parts.esc;

  // What the player has set, kept until the window closes: the search and the chips, and in `form` each
  // row set ({key: value}), the same whichever W-Engine is picked.
  const want = { q: "", specialty: null, rarity: null };
  const form = {};

  const gear = window.gear.screen({
    id: "wengine",
    title: "W-Engine",
    idBox: "W-Engine ID",
    args: function () { return want; },
  });

  // Each row at the value the player set, else where the engine starts it.
  function valueOf(row) {
    return Object.prototype.hasOwnProperty.call(form, row.key) ? form[row.key] : row.start;
  }

  // ---- Drawing ----

  function tools(data) {
    const chips = data.chips || {};
    return '<div class="ch-tools" data-key="tools1"><input class="field ch-search" type="text" spellcheck="false" autocomplete="off"' +
      ' placeholder="Search for a W-Engine" aria-label="Search for a W-Engine" data-wengine-search value="' + esc(want.q) + '">' +
      gear.idBox() + "</div>" +
      '<div class="ch-tools" data-key="tools2">' + parts.chips(chips.specialty, null, "wengine.specialty") + '<span class="ch-gap"></span>' +
      parts.chips(chips.rarity, null, "wengine.rarity") + "</div>";
  }

  function right(p) {
    return '<div class="ch-right" data-key="right" aria-label="' + esc(p.name) + '">' +
      '<div class="ch-who" data-key="who">' + parts.pic(p.pic, 88, true) + "<div><h4>" + esc(p.name) + "</h4>" +
      (p.facts ? '<div class="ch-note">' + esc(p.facts) + "</div>" : "") + "</div></div>" +
      '<div class="ch-sep" data-key="sep"></div>' +
      p.rows.map(function (row) { return parts.changeRow(row, valueOf(row), "wengine.set"); }).join("") +
      '<div class="ch-note" data-key="note">' + esc(p.note) + "</div>" +
      '<div class="ch-acts" data-key="acts">' + parts.button(p.button, "wengine.add", { primary: true, off: gear.off() }) + "</div></div>";
  }

  function draw() {
    const data = gear.data();
    if (!data) {
      return '<section class="ch-wrap" aria-label="W-Engine"><div class="ch-left" data-key="left">' +
        '<div class="note" data-key="loading">Loading…</div></div></section>';
    }
    const p = gear.panel();
    return '<section class="ch-wrap" aria-label="W-Engine"><div class="ch-left" data-key="left">' + gear.head() + gear.say() + tools(data) +
      parts.tileGrid(data.tiles, p ? p.id : null, "wengine.pick", data.empty, true) + "</div>" + (p ? right(p) : "") + "</section>";
  }

  // ---- What the player does ----

  // The search is asked once the typing pauses; the box keeps its focus and caret meanwhile.
  document.addEventListener("input", function (e) {
    const field = e.target;
    if (!field || !field.hasAttribute || !field.hasAttribute("data-wengine-search")) return;
    want.q = field.value;
    gear.later();
  });

  function toggleChip(name, value) {
    want[name] = want[name] === value ? null : value;
    return gear.refresh();
  }

  window.screens.add("wengine", {
    draw: draw,
    show: gear.show,
    actions: Object.assign({}, gear.actions, {
      "wengine.specialty": function (value) { return toggleChip("specialty", value); },
      "wengine.rarity": function (value) { return toggleChip("rarity", value); },
      "wengine.set": function (arg) {
        form[arg.key] = arg.value;
        window.app.redraw();
      },
      // One more copy of the W-Engine shown, with the rows as they are.
      "wengine.add": function () {
        const p = gear.panel();
        if (!p) return undefined;
        const args = { id: p.id };
        p.rows.forEach(function (row) { args[row.key] = valueOf(row); });
        return gear.send("wengine.add", args);
      },
    }),
  });
})();
