// The Character screen (spec 8): on the left the Player UID box with Kick (and Unlock all when
// someone is locked), the search, the chips, the Character ID box and the grid; on the right the
// one picked, with what they have on now, the Change rows, Apply and Undo, or the unlock for a
// locked one. The engine's `character.view` says what to show, `character.changes` counts the
// changes and says which rows changed, and `character.apply` and `character.unlock` send them
// through the Change lane, which ends with the `changed` event. This only draws what they say,
// keeps what the player has set, and sends what the player does.
(function () {
  "use strict";

  const parts = window.parts;
  const engine = window.engine;
  const esc = parts.esc;

  // What `character.view` last said, or null until it has answered, and the UID box's text it was
  // read for: Apply and the unlock send that text, not what the box holds by then.
  let data = null;
  let dataUid = "";
  // What the next view asks for. `selected` is the character on the right once one is known;
  // `by_id` is the ID box's text, asked once.
  let want = fresh();
  // The number of the newest view asked for, so a late reply can't undo a newer one, and how many
  // are still waiting for the engine.
  let asked = 0;
  let reading = 0;
  // The last UID used (play.facts' uid), for the box until the player types in it.
  let lastUid = null;
  // The rows the player has set ({key: value}) for character `editsFor`. Undo, another character
  // or another UID clears them.
  let edits = {};
  let editsFor = null;
  // What `character.changes` last said ({count, edited, apply}), the form it was asked for, and
  // whether a newer count is on its way.
  let counted = null;
  let countedForm = null;
  let countAsked = 0;
  let counting = false;
  // Apply or an unlock was sent: their buttons stay off until the lane says `changed` and the view
  // has been read again after it (`release`: the view's number that lets them go).
  let sent = false;
  let release = 0;
  // See each disc.
  let discsOpen = false;
  // The right side goes back to its top once the next reply is drawn (another character).
  let toTop = false;
  // The search and the UID box are asked for a quarter of a second after the last key.
  const pause = 250;
  let typingSearch = 0;
  let typingUid = 0;
  // What the footer last said about the servers, and whether a change was being sent.
  let seen = null;
  let sendingSeen = false;
  // The id of the last task whose end was seen.
  let endSeen = null;
  // While Character shows, the view is read again every 10 s (a kick saves, and the save catches up).
  const every = 10000;
  let timer = 0;

  function fresh() {
    return { q: "", attribute: null, specialty: null, rarity: null, selected: null, by_id: null };
  }

  function shown() {
    return !!window.app && window.app.state.screen === "character";
  }

  function facts() {
    return window.app && window.app.state ? window.app.state.facts : null;
  }

  function serversState() {
    const f = facts();
    return f && typeof f.servers_state === "string" ? f.servers_state : null;
  }

  // A change is being sent from this window (the facts' `sending`).
  function sending() {
    const f = facts();
    return !!(f && f.sending);
  }

  function redraw() {
    if (window.app) window.app.redraw();
  }

  function quietly(promise) {
    if (promise) promise.then(null, function () {});
  }

  function boxText() {
    const typed = parts.uidText();
    if (typed !== null) return typed;
    return lastUid || "";
  }

  // Apply and the unlock wait while the box holds another UID than the view was read for, so a
  // change never reaches a player other than the one the box shows.
  function offNow() {
    return sent || sending() || dataUid !== boxText();
  }

  function panel() {
    return data && data.panel && typeof data.panel === "object" ? data.panel : null;
  }

  function rows() {
    const p = panel();
    return p && Array.isArray(p.rows) ? p.rows : [];
  }

  function valueOf(row) {
    return Object.prototype.hasOwnProperty.call(edits, row.key) ? edits[row.key] : row.value;
  }

  // The form: every row at the value the player set, else where the engine starts it.
  function form() {
    const f = {};
    rows().forEach(function (row) { f[row.key] = valueOf(row); });
    return f;
  }

  function clearForm(id) {
    edits = {};
    editsFor = id === undefined ? null : id;
    counted = null;
    countedForm = null;
    countAsked += 1;
    counting = false;
  }

  // ---- Asking the engine ----

  function args() {
    return { uid: boxText(), q: want.q, attribute: want.attribute, specialty: want.specialty, rarity: want.rarity, selected: want.selected, by_id: want.by_id };
  }

  function refresh() {
    asked += 1;
    const mine = asked;
    const a = args();
    reading += 1;
    const done = function () { reading -= 1; };
    const call = engine.call("character.view", a);
    call.then(done, done);
    return call.then(function (reply) {
      if (mine !== asked) return;
      // The ID box is asked once; its refusal is a card.
      if (a.by_id !== null && want.by_id === a.by_id) want.by_id = null;
      data = reply && typeof reply === "object" ? reply : null;
      dataUid = a.uid;
      if (sent && release && mine >= release) {
        sent = false;
        release = 0;
      }
      const p = panel();
      if (data && data.by_id && data.by_id.refused && a.by_id !== null && window.app) window.app.error(data.by_id.refused);
      if (p) {
        // The character the engine picked (the first tile, or the one opened by ID) stays picked.
        if (want.selected === null || a.by_id !== null) want.selected = p.id;
        if (p.id !== editsFor) {
          clearForm(p.id);
          discsOpen = false;
          toTop = true;
        }
      }
      recount();
      if (!shown()) return;
      redraw();
      settle();
    });
  }

  // After a reply is drawn: the right side at its top when another character shows.
  function settle() {
    if (!toTop) return;
    toTop = false;
    const right = document.querySelector(".ch-right");
    if (right) right.scrollTop = 0;
  }

  // `character.changes` for the form against where the rows start: how many changed, which, and
  // Apply's words. A row the engine says isn't changed any more is let go from the form.
  function recount() {
    countAsked += 1;
    const mine = countAsked;
    const list = rows();
    // What the player set for a row that's no longer shown is let go.
    Object.keys(edits).forEach(function (key) {
      if (!list.some(function (row) { return row.key === key; })) delete edits[key];
    });
    if (!list.length) {
      counted = null;
      countedForm = null;
      counting = false;
      return;
    }
    const start = {};
    list.forEach(function (row) { start[row.key] = row.value; });
    const f = form();
    const text = JSON.stringify(f);
    const id = editsFor;
    counting = true;
    engine.call("character.changes", { start: start, form: f }).then(function (reply) {
      if (mine !== countAsked) return;
      counting = false;
      counted = reply && typeof reply === "object" ? reply : null;
      countedForm = text;
      const edited = counted && Array.isArray(counted.edited) ? counted.edited : [];
      if (id === editsFor) {
        Object.keys(edits).forEach(function (key) {
          if (edited.indexOf(key) < 0 && edits[key] === f[key]) delete edits[key];
        });
      }
      if (shown()) redraw();
    }, function (err) {
      if (mine === countAsked) counting = false;
      throw err;
    }).then(null, function () {});
  }

  // Whether the count shown is for the form as it is now.
  function countIsNow() {
    return !!counted && !counting && countedForm === JSON.stringify(form());
  }

  function edited(key) {
    return !!counted && Array.isArray(counted.edited) && counted.edited.indexOf(key) >= 0;
  }

  // ---- Drawing ----

  function unlockAll() {
    const u = data.unlock_all;
    if (!u) return "";
    return parts.button(u.label, "character.unlock", { arg: "all", off: offNow(), title: u.hint });
  }

  function head() {
    const text = boxText();
    return '<div class="ch-head" data-key="head"><h3>Character</h3>' +
      parts.uidBar({ text: text, uid: dataUid === text ? data.uid : null, extra: unlockAll(), kick: "character.kick" }) + "</div>";
  }

  function tools() {
    const chips = data.chips || {};
    return '<div class="ch-tools" data-key="tools1"><input class="field ch-search" type="text" spellcheck="false" autocomplete="off"' +
      ' placeholder="Search for an agent" aria-label="Search for an agent" data-char-search value="' + esc(want.q) + '">' +
      parts.chips(chips.attribute, null, "character.attribute") + "</div>" +
      '<div class="ch-tools" data-key="tools2">' + parts.chips(chips.specialty, null, "character.specialty") + '<span class="ch-gap"></span>' +
      parts.chips(chips.rarity, null, "character.rarity") + parts.idBox("Character ID", "character.open") + "</div>";
  }

  function sep(key) {
    return '<div class="ch-sep" data-key="' + key + '"></div>';
  }

  function locked(p) {
    const l = p.locked;
    return sep("sep-locked") + '<div class="ch-h" data-key="locked-h">Locked</div>' +
      (l.lines || []).map(function (line, i) { return '<div class="ch-note" data-key="locked-' + i + '">' + esc(line) + "</div>"; }).join("") +
      '<div class="buttons" data-key="unlock">' + parts.button(l.button, "character.unlock", { primary: true, arg: "one", off: offNow() }) + "</div>";
  }

  // The Change rows, with Skill levels and Max all before the first skill row (the engine marks
  // them), then Apply and Undo.
  function change() {
    let html = sep("sep-change") + '<div class="ch-h" data-key="change-h">Change</div>';
    let grouped = false;
    rows().forEach(function (row) {
      if (!grouped && row.skill === true) {
        grouped = true;
        html += '<div class="ch-row" data-key="skills"><span class="ch-group">Skill levels</span>' +
          '<button type="button" class="ch-link" data-act="character.max">Max all</button></div>';
      }
      html += parts.changeRow(row, valueOf(row), "character.set", edited(row.key));
    });
    const now = countIsNow();
    const apply = counted ? counted.apply : "";
    const can = now && counted.count > 0 && !offNow();
    html += '<div class="ch-acts" data-key="acts">' + (apply ? parts.button(apply, "character.apply", { primary: true, off: !can }) : "") +
      parts.button("Undo", "character.undo", { off: !Object.keys(edits).length || sent }) + "</div>";
    return html;
  }

  function right() {
    const p = panel();
    if (!p) return "";
    let html = '<div class="ch-who' + (p.locked ? " locked" : "") + '" data-key="who">' + parts.pic(p.pic, 88) +
      '<div><h4>' + esc(p.name) + "</h4>" + (p.facts ? '<div class="ch-note">' + esc(p.facts) + "</div>" : "") + "</div></div>";
    if (p.saved) html += '<div class="ch-note" data-key="saved">' + esc(p.saved) + "</div>";
    if (p.note) html += '<div class="ch-say" data-key="note">' + esc(p.note) + "</div>";
    if (p.locked) html += locked(p);
    if (p.worn) {
      html += sep("sep-worn") + '<div class="ch-h" data-key="worn-h">Has on now</div>' +
        '<div class="ch-worn" data-key="worn">' + parts.worn(p.worn, { open: discsOpen, toggle: "character.discs" }) + "</div>";
    }
    if (rows().length) html += change();
    return '<div class="ch-right" data-key="right" aria-label="' + esc(p.name) + '">' + html + "</div>";
  }

  function draw() {
    if (!data) {
      return '<section class="ch-wrap" aria-label="Character"><div class="ch-left" data-key="left">' +
        '<div class="note" data-key="loading">Loading…</div></div></section>';
    }
    const p = panel();
    return '<section class="ch-wrap" aria-label="Character"><div class="ch-left" data-key="left">' + head() + tools() +
      parts.tileGrid(data.tiles, p ? p.id : null, "character.pick", data.empty) + "</div>" + right() + "</section>";
  }

  // ---- What the player does ----

  document.addEventListener("input", function (e) {
    const field = e.target;
    if (!field || !field.hasAttribute || !shown()) return;
    if (field.hasAttribute("data-char-search")) {
      // The search is asked once the typing pauses; the box keeps its focus and caret meanwhile.
      want.q = field.value;
      clearTimeout(typingSearch);
      typingSearch = setTimeout(function () {
        if (shown()) quietly(refresh());
      }, pause);
    } else if (field.hasAttribute("data-change-uid")) {
      // Another UID: what was set is let go, and the view is read for it once the typing pauses.
      parts.setUid(field.value);
      clearForm(editsFor);
      redraw();
      clearTimeout(typingUid);
      typingUid = setTimeout(function () {
        if (shown()) quietly(refresh());
      }, pause);
    }
  });

  function toggleChip(name, value) {
    want[name] = want[name] === value ? null : value;
    return refresh();
  }

  // Sent: Apply and the unlock are off until the lane says `changed`.
  function sendChange(name, a) {
    if (offNow()) return undefined;
    sent = true;
    release = 0;
    redraw();
    return engine.call(name, a).then(null, function (err) {
      sent = false;
      redraw();
      throw err;
    });
  }

  const actions = {
    "character.attribute": function (value) { return toggleChip("attribute", value); },
    "character.specialty": function (value) { return toggleChip("specialty", value); },
    "character.rarity": function (value) { return toggleChip("rarity", value); },
    // A tile: that character on the right, starting afresh.
    "character.pick": function (id) {
      if (id === want.selected && id === editsFor) return undefined;
      want.selected = id;
      want.by_id = null;
      clearForm(id);
      discsOpen = false;
      toTop = true;
      redraw();
      return refresh();
    },
    // Open, or Enter in the Character ID box.
    "character.open": function (arg, element) {
      const text = parts.idText(element);
      want.by_id = text;
      return refresh();
    },
    "character.kick": function () {
      const text = boxText();
      if (text.trim() === "") return undefined;
      return engine.call("play.kick", { uid: text }).then(function () {
        // The kick saves; the save is read again now and once more in a moment.
        if (shown()) quietly(refresh());
        setTimeout(function () {
          if (shown()) quietly(refresh());
        }, 2000);
      });
    },
    "character.set": function (arg, element) {
      if (!arg || typeof arg.key !== "string") return;
      let value = arg.value;
      if (value === undefined && element && element.value !== undefined) value = Number(element.value);
      if (typeof value !== "number" || !isFinite(value)) return;
      edits[arg.key] = value;
      recount();
      redraw();
    },
    "character.max": function () {
      rows().forEach(function (row) {
        if (row.skill === true && typeof row.max === "number") edits[row.key] = row.max;
      });
      recount();
      redraw();
    },
    "character.undo": function () {
      clearForm(editsFor);
      recount();
      redraw();
    },
    "character.discs": function () {
      discsOpen = !discsOpen;
      redraw();
    },
    "character.apply": function () {
      const p = panel();
      if (!p || !countIsNow() || !counted.count) return undefined;
      const f = form();
      const changed = {};
      (counted.edited || []).forEach(function (key) {
        if (Object.prototype.hasOwnProperty.call(f, key)) changed[key] = f[key];
      });
      return sendChange("character.apply", { uid: dataUid, id: p.id, form: changed });
    },
    // Unlock {Name} ("one"), or Unlock all ("all").
    "character.unlock": function (which) {
      const p = panel();
      if (which === "all") return sendChange("character.unlock", { uid: dataUid, all: true });
      if (!p) return undefined;
      return sendChange("character.unlock", { uid: dataUid, ids: [p.id] });
    },
  };

  // ---- When to read the view again ----

  // The lane has ended a change: Apply and the unlock come back once the view is read after it.
  function afterChange() {
    if (!sent) {
      if (shown()) quietly(refresh());
      return;
    }
    if (!shown()) {
      sent = false;
      return;
    }
    release = asked + 1;
    quietly(refresh());
  }

  engine.on("changed", function (d) {
    if (!d || d.screen !== "character") return;
    afterChange();
  });

  engine.on("facts", function (f) {
    if (!f) return;
    const now = typeof f.servers_state === "string" ? f.servers_state : null;
    const wasSending = sendingSeen;
    const moved = now !== seen;
    sendingSeen = !!f.sending;
    seen = now;
    if (!shown()) return;
    // The change has ended (its `changed` may have come already), or the servers started or stopped.
    if (wasSending && !f.sending) afterChange();
    else if (moved) quietly(refresh());
  });

  // A task ends (a Kick from the terminal's servers, an import): the save can have changed.
  engine.on("task", function (t) {
    if (!t || t.state !== "ended" || t.id === endSeen) return;
    endSeen = t.id;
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
      quietly(refresh());
    }, every);
  }

  window.screens.add("character", {
    draw: draw,
    show: function () {
      // A reply asked for before the screen was left is dropped.
      asked += 1;
      data = null;
      dataUid = "";
      want = fresh();
      clearForm(null);
      sent = false;
      release = 0;
      discsOpen = false;
      toTop = false;
      clearTimeout(typingSearch);
      clearTimeout(typingUid);
      seen = serversState();
      sendingSeen = sending();
      startTimer();
      if (parts.uidText() !== null) {
        quietly(refresh());
        return;
      }
      // The box starts with the last UID used, as Play's does.
      engine.call("play.facts", null, { quiet: true }).then(function (f) {
        lastUid = f && typeof f.uid === "string" ? f.uid : lastUid;
      }, function () {}).then(function () {
        if (shown()) quietly(refresh());
      });
    },
    actions: actions,
  });
})();
