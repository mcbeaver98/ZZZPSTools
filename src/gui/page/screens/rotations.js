// The Shiyu Defense / Deadly Assault screen (spec 8): on the left the two tabs, the search, Show,
// what each entry is set to now and Use by ID; on the right the heading with the Player UID box and
// Kick, then the tab's rotations, newest first, each opening to its Use, its bosses and their buffs.
// The engine's `rotations.view` says what to show, and `rotations.use` and `rotations.typed` send one
// through the Change lane. gear.js does what it does for the screens that add gear; this draws what
// the view says, keeps what the player has set, and sends what the player does.
(function () {
  "use strict";

  const parts = window.parts;
  const esc = parts.esc;

  // What the player has set, kept until the window closes: the tab, the search, Show and the open rows
  // (both tabs'); in `to` the entry picked for each use, by its target; and what's in Use a rotation by
  // ID, its entry for each tab.
  const want = { tab: "deadly_assault", q: "", status: "all", open: [] };
  const to = {};
  const byId = { entrance: {}, text: "" };

  const gear = window.gear.screen({
    id: "rotations",
    title: function () { return gear.data().title; },
    everyone: true,
    args: function () { return Object.assign({}, want, { open: want.open.slice() }); },
    came: came,
  });

  // Another search or Show starts its list from the top; any other answer leaves the scroll where it is.
  // (Another tab is another list.)
  let listed = { q: want.q, status: want.status };
  function came(data, asked) {
    const list = document.querySelector(".da-list");
    if (list && (asked.q !== listed.q || asked.status !== listed.status)) list.scrollTop = 0;
    listed = { q: asked.q, status: asked.status };
  }

  // ---- Drawing ----

  // The entry picked, while it's offered; else the first.
  function pickedOf(entries, value) {
    return entries.find(function (e) { return e.value === value; }) || entries[0] || null;
  }

  function arg(value) {
    return ' data-arg="' + esc(JSON.stringify(value)) + '"';
  }

  // A drop-down of entries ({value, label}). Picking runs `pick` with {…of, entrance}.
  function entryList(entries, on, label, pick, of) {
    return '<select class="select" aria-label="' + esc(label) + '" data-pick="' + pick + '" data-field="entrance"' + arg(of) + ">" +
      entries.map(function (e) {
        return '<option value="' + esc(e.value) + '"' + (e === on ? " selected" : "") + ">" + esc(e.label) + "</option>";
      }).join("") + "</select>";
  }

  // A picture or its letter tile; `size` is its class ("row", "tall" or "small"). `alone`: it has no name
  // beside it, so a screen reader gets the name from it.
  function pic(p, size, alone) {
    const says = ' title="' + esc(p.name) + '"';
    return p.picture
      ? '<img class="pic da-pic-' + size + '" src="' + esc(p.picture) + '" alt="' + (alone ? esc(p.name) : "") + '" draggable="false"' + says + ">"
      : '<span class="pic da-pic-' + size + '"' + says + (alone ? ' role="img" aria-label="' + esc(p.name) + '"' : "") + ">" + esc(p.letter) + "</span>";
  }

  // The name beside a picture, in full on hover: a long one ends in "…".
  function nameOf(p) {
    return '<span class="da-name" title="' + esc(p.name) + '">' + esc(p.name) + "</span>";
  }

  function head(text) {
    return '<div class="da-h">' + esc(text) + "</div>";
  }

  // Attributes' pictures, those that are kept.
  function icons(list) {
    const kept = list.filter(function (el) { return el.icon; });
    if (!kept.length) return "";
    return '<span class="da-els">' + kept.map(function (el) {
      return '<img src="' + esc(el.icon) + '" alt="' + esc(el.name) + '" title="' + esc(el.name) + '" draggable="false">';
    }).join("") + "</span>";
  }

  function panel(data) {
    const set = data.set.rows.map(function (s) {
      // A left-over ID is marked, and says why on hover; so does a copy, unmarked.
      return '<div data-key="set-' + esc(s.entrance) + '"><span>' + esc(s.name) + "</span><span" + (s.old ? ' class="da-old"' : "") +
        (s.hover ? ' title="' + esc(s.hover) + '"' : "") + ">" + esc(s.id) + (s.old ? " !" : "") + "</span></div>";
    }).join("");
    const entries = data.by_id.entries;
    const on = pickedOf(entries, byId.entrance[data.tab]);
    const use = { entrance: on ? on.value : "" };
    return '<div class="da-panel" data-key="panel">' +
      // The one picked is lit at once, so the other can be gone back to while its answer is on its way.
      parts.seg(data.tabs, want.tab, "rotations.tab") +
      '<div data-key="search"><label class="da-lab" for="rotations-search">' + esc(data.search.label) + "</label>" +
      '<input id="rotations-search" class="field" type="text" spellcheck="false" autocomplete="off" placeholder="' + esc(data.search.hint) + '"' +
      ' data-pick="rotations.search" data-field="q"' + arg({}) + ' value="' + esc(want.q) + '"></div>' +
      '<div data-key="show"><div class="da-lab">Show</div><div class="ch-tools">' + parts.chips(data.statuses, null, "rotations.show") + "</div></div>" +
      '<div class="ch-sep" data-key="sep1"></div>' +
      '<div data-key="set"><div class="da-lab">Currently set</div><div class="da-set">' + set + "</div>" +
      '<div class="ch-note">' + esc(data.set.note) + "</div></div>" +
      '<div class="ch-sep" data-key="sep2"></div>' +
      '<div data-key="by-id"><div class="da-lab">Use a rotation by ID</div>' +
      entryList(entries, on, "Use a rotation by ID", "rotations.entry", { tab: data.tab }) +
      '<div class="da-by-id"><input class="field" type="text" spellcheck="false" autocomplete="off" inputmode="numeric"' +
      ' placeholder="Rotation ID" aria-label="Rotation ID" data-pick="rotations.text" data-field="text" data-submit="rotations.typed"' + arg(use) +
      ' value="' + esc(byId.text) + '">' +
      parts.button("Use", "rotations.typed", { primary: true, off: !on || byId.text.trim() === "" || gear.off(), arg: use }) + "</div>" +
      '<div class="ch-note">' + esc(data.by_id.note) + "</div></div></div>";
  }

  // A closed row always has three places for its bosses and one for its hard mode, so they line up.
  function row(r) {
    const open = r.open && want.open.indexOf(r.id) >= 0 ? r.open : null;
    const bosses = [0, 1, 2].map(function (i) {
      const b = r.bosses[i];
      if (!b) return "<span></span>";
      return '<span class="da-boss' + (b.hit ? " hit" : "") + '">' + pic(b.pic, "row") +
        '<span class="da-who">' + nameOf(b.pic) + icons(b.weak) + "</span></span>";
    }).join("");
    const when = (r.status ? '<span class="da-pill ' + r.status.kind + '">' + esc(r.status.text) + "</span> " : "") + esc(r.dates);
    return '<div class="da-card' + (open ? " open" : "") + '" data-key="row-' + r.id + '">' +
      '<button type="button" class="da-row" data-key="row" aria-expanded="' + (open ? "true" : "false") + '" data-act="rotations.row"' + arg(r.id) + ">" +
      '<span class="arr">&#x25B8;</span><span class="da-lead"><span class="da-title">' + esc(r.name) + "<small>" + r.id + "</small>" +
      (r.latest ? '<span class="da-pill latest">Latest</span>' : "") + "</span>" +
      (when ? '<span class="da-when">' + when + "</span>" : "") +
      (r.in_use ? '<span class="da-used"><span class="grad">' + esc(r.in_use) + "</span></span>" : "") +
      (r.absent ? '<span class="da-absent">' + esc(r.absent) + "</span>" : "") + "</span>" + bosses +
      (r.hard ? '<span class="da-hard' + (r.hard.hit ? " hit" : "") + '">' + pic(r.hard.pic, "row", true) + "</span>" : "<span></span>") + "</button>" +
      (open ? inside(open, r.note) : "") + "</div>";
  }

  // `note`: why there are no parts, for a rotation without details.
  function inside(open, note) {
    return '<div class="da-in" data-key="in">' + open.uses.map(useLine).join("") + '<div class="ch-note" data-key="note">' + esc(open.note) + "</div>" +
      (note ? '<div class="ch-note" data-key="no-details">' + esc(note) + "</div>" : "") + open.parts.map(part).join("") + "</div>";
  }

  // One use: its entry, the button, and the warning on a line of its own, its place always drawn.
  function useLine(use) {
    const on = pickedOf(use.entries, to[use.target]);
    return '<div class="da-use" data-key="use-' + use.target + '"><span>' + esc(use.label) + "</span>" +
      (use.entries.length > 1 ? entryList(use.entries, on, use.label, "rotations.pick", { target: use.target }) : "<b>" + esc(on.label) + "</b>") +
      parts.button(on.here ? use.already : use.button, "rotations.use", { primary: true, off: on.here || gear.off(), arg: { entrance: on.value, id: use.target } }) +
      '<div class="da-warn" data-key="warn"' + (on.warning ? "" : " hidden") + ">" + esc(on.warning) + "</div></div>";
  }

  // A mode, or Shiyu Defense's top floor. One with no title (the normal mode) has its ranks at the end.
  function part(p) {
    const title = [p.title, p.title ? p.ranks : null].filter(Boolean).join(" · ");
    const sides = p.cards.length === 2 && p.cards[0].side;
    return '<div class="da-part">' + (title ? head(title) : "") +
      '<div class="da-grid' + (sides ? " two" : "") + '">' + p.cards.map(card).join("") + "</div>" +
      p.blocks.map(function (b) {
        return head(b.title) + (b.boxed
          ? '<div class="da-grid">' + b.buffs.map(function (buff) { return '<div class="da-box da-text">' + buffs([buff]) + "</div>"; }).join("") + "</div>"
          : '<div class="da-text">' + buffs(b.buffs) + "</div>");
      }).join("") + (!p.title && p.ranks ? head(p.ranks) : "") + "</div>";
  }

  function buffs(list) {
    return list.map(function (b) {
      return "<p>" + (b.title ? "<b>" + esc(b.title) + "</b><br>" : "") + parts.spans(b.text) + "</p>";
    }).join("");
  }

  function attributes(label, list) {
    return esc(label) + " " + (list.length
      ? icons(list) + " " + esc(list.map(function (el) { return el.name; }).join(", "))
      : "&mdash;");
  }

  function card(c) {
    const facts = (c.facts ? [esc(c.facts)] : []).concat(attributes("Weak", c.weak), attributes("Resists", c.resists));
    const numbers = c.hp.map(function (h) {
      return esc(h.label) + " <b>" + esc(h.value) + "</b>" + (h.after ? " " + esc(h.after) : "");
    }).concat(c.stats ? [esc(c.stats)] : []);
    return '<div class="da-enemy' + (c.hit ? " hit" : "") + '">' + (c.side ? head(c.side) : "") +
      '<div class="da-top">' + pic(c.pic, "tall") + "<div><h4>" + esc(c.pic.name) + '</h4><div class="da-text">' + facts.join("<br>") + "</div></div></div>" +
      (numbers.length ? '<div class="da-text">' + numbers.join("<br>") + "</div>" : "") +
      (c.buffs.length ? "<div>" + head(c.buffs_title) + '<div class="da-text">' + buffs(c.buffs) + "</div></div>" : "") +
      (c.others.length ? "<div>" + head(c.others_title) + '<div class="da-others">' + c.others.map(other).join("") + "</div></div>" : "") + "</div>";
  }

  function other(o) {
    return '<div class="da-boss' + (o.hit ? " hit" : "") + '">' + pic(o.pic, "small") + '<span class="da-who">' + nameOf(o.pic) +
      (o.hp ? '<span class="da-text">' + esc(o.hp) + "</span>" : "") + "</span></div>";
  }

  function draw() {
    const data = gear.data();
    const wrap = '<section class="ch-wrap" aria-label="Shiyu Defense / Deadly Assault">';
    if (!data) return wrap + '<div class="ch-left" data-key="loading"><div class="note">Loading…</div></div></section>';
    // Another tab's list is another element, so it starts at the top.
    return wrap + panel(data) + '<div class="da-right" data-key="right">' + gear.head() +
      '<div class="da-list" data-key="list-' + esc(data.tab) + '">' + data.rows.map(row).join("") +
      (data.empty ? '<div class="ch-note da-empty" data-key="empty">' + esc(data.empty) + "</div>" : "") + "</div></div></section>";
  }

  // ---- What the player does ----

  window.screens.add("rotations", {
    draw: draw,
    show: gear.show,
    actions: Object.assign({}, gear.actions, {
      // A boss isn't an enemy of the other tab's, so the search starts again.
      "rotations.tab": function (tab) {
        want.tab = tab;
        want.q = "";
        window.app.redraw();
        return gear.refresh();
      },
      // The search is asked once the typing pauses.
      "rotations.search": function (a) {
        want.q = a.q;
        gear.later();
      },
      "rotations.show": function (status) {
        want.status = status;
        return gear.refresh();
      },
      // A row closes at once; it opens when the view has what's inside it, and stays closed when that's refused.
      "rotations.row": function (id) {
        const at = want.open.indexOf(id);
        if (at < 0) {
          want.open.push(id);
          return gear.refresh().catch(function (err) {
            want.open = want.open.filter(function (one) { return one !== id; });
            throw err;
          });
        }
        want.open.splice(at, 1);
        window.app.redraw();
        return undefined;
      },
      "rotations.pick": function (a) {
        to[a.target] = a.entrance;
        window.app.redraw();
      },
      "rotations.entry": function (a) {
        byId.entrance[a.tab] = a.entrance;
        window.app.redraw();
      },
      "rotations.text": function (a) {
        byId.text = a.text;
        window.app.redraw();
      },
      "rotations.use": function (a) { return gear.send("rotations.use", a); },
      // Use, or Enter in the ID box.
      "rotations.typed": function (a) {
        if (byId.text.trim() === "") return undefined;
        return gear.send("rotations.typed", { entrance: a.entrance, text: byId.text });
      },
    }),
  });
})();
