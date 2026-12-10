// The Battles screen (spec 7): the left panel (Search, the dates with their sessions and battles,
// Sort battles by, Show only and the summary) and the battle cards beside it. The engine's
// `battles.list` reads every battle and says what to show, after its own rules (sorting, Show
// only, search, Best, the summary, the dates' order) and in its own words; this only draws it and
// sends what the player does. Each battle is parts.battleCard, shared with Play.
(function () {
  "use strict";

  const parts = window.parts;
  const engine = window.engine;
  const esc = parts.esc;

  // What `battles.list` last said, or null until it has answered.
  let data = null;
  // What the next call asks for. `day` and `sort` stay null until the player picks one, so the
  // engine's own choice (the newest date, its first sort) stands until then.
  let want = fresh();
  // The number of the newest call, so a late reply can't undo a newer one.
  let asked = 0;
  // How many calls are still waiting for the engine.
  let reading = 0;
  // The open cards, by key, once the player has opened or closed one; until then the first card is
  // open. Kept while the screen stays.
  let opened = null;
  // The battle opened last, which has the gradient bar in the left panel.
  let lit = null;
  // The open dates in the left panel, once the player has opened or closed one; until then the
  // picked date is open.
  let daysOpen = null;
  // A battle to scroll into view once it's drawn.
  let jumpTo = null;
  // The battle the screen was opened with (Play's latest battle), by key: once the first reply
  // says which date holds it, its date is picked and it opens, scrolled into view.
  let given = null;
  // The search is asked for a quarter of a second after the last key.
  const pause = 250;
  let typing = 0;
  // What the footer last said about the servers.
  let seen = null;
  // The id of the last task whose end was seen, so its snapshot coming again changes nothing.
  let endSeen = null;
  // While the servers run and Battles shows, the battles are read again every 10 s, so a new one
  // appears by itself.
  const every = 10000;
  let timer = 0;

  function fresh() {
    return { day: null, search: "", sort: null, only: {} };
  }

  function shown() {
    return !!window.app && window.app.state.screen === "battles";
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

  function view() {
    return data && data.view && typeof data.view === "object" ? data.view : {};
  }

  function cards() {
    return data && Array.isArray(data.cards) ? data.cards : [];
  }

  // ---- Asking the engine ----

  // The view's args: only what the engine takes (day, search, sort and each Show only that's on).
  function args() {
    const a = { day: want.day, search: want.search };
    if (want.sort) a.sort = want.sort;
    Object.keys(want.only).forEach(function (key) {
      if (want.only[key]) a[key] = true;
    });
    return a;
  }

  // `moved`: the view changed (a date, the sort, Show only, the search), so the cards start at the
  // top. Otherwise (a new reading of the same view) the cards being read stay put.
  function refresh(moved) {
    asked += 1;
    const mine = asked;
    reading += 1;
    const done = function () { reading -= 1; };
    const call = engine.call("battles.list", args());
    call.then(done, done);
    return call.then(function (reply) {
      if (mine !== asked) return;
      data = reply && typeof reply === "object" ? reply : null;
      if (!shown()) return;
      if (given !== null) return openGiven();
      redraw();
      settle(moved);
    });
  }

  // The date in the left panel that holds battle `key`, or null.
  function dayHolding(key) {
    const days = data && Array.isArray(data.days) ? data.days : [];
    for (let i = 0; i < days.length; i++) {
      const found = (days[i].sessions || []).some(function (s) {
        return (s.battles || []).some(function (b) { return b.key === key; });
      });
      if (found) return days[i].day;
    }
    return null;
  }

  // The battle the screen was opened with, as a click on it in the left panel: its date picked,
  // the battle open and scrolled into view. One that isn't there any more is let go.
  function openGiven() {
    const key = given;
    given = null;
    const day = dayHolding(key);
    if (day === null) {
      redraw();
      settle(false);
      return undefined;
    }
    return actions["battles.jump"]({ day: day, key: key, hidden: false });
  }

  // After a reply is drawn: the top when the view changed, then the battle to jump to, and the
  // sort list showing the engine's sort.
  function settle(moved) {
    const list = document.querySelector(".battles .bmain");
    if (moved && list) list.scrollTop = 0;
    scrollToJump();
    const select = document.querySelector("select[data-battles-sort]");
    const sort = view().sort;
    if (select && typeof sort === "string" && select.value !== sort) select.value = sort;
  }

  // A draw that isn't a new reading (a card or a date opened or closed). data-stick="top" keeps
  // what's being read in place when a new battle joins at the top; a card opening below the top
  // isn't that, so this draw leaves the cards' scroll as it is.
  function still() {
    const list = document.querySelector(".battles .bmain[data-stick]");
    if (list) list.removeAttribute("data-stick");
    redraw();
    if (list && list.isConnected && !list.hasAttribute("data-stick")) list.setAttribute("data-stick", "top");
  }

  function cardElement(key) {
    const all = document.querySelectorAll(".battles .bcard[data-key]");
    for (let i = 0; i < all.length; i++) {
      if (all[i].getAttribute("data-key") === key) return all[i];
    }
    return null;
  }

  function scrollToJump() {
    if (jumpTo === null) return;
    const card = cardElement(jumpTo);
    jumpTo = null;
    if (!card) return;
    const list = card.closest(".bmain");
    const tall = !!list && card.offsetHeight > list.clientHeight;
    card.scrollIntoView({ block: tall ? "start" : "nearest" });
  }

  // ---- Which cards and dates are open ----

  function isOpen(card, i) {
    return opened ? !!opened[card.key] : i === 0;
  }

  function litKey() {
    if (opened) return lit;
    const first = cards()[0];
    return first ? first.key : null;
  }

  function dayOpen(day) {
    return daysOpen ? !!daysOpen[day] : day === view().day;
  }

  // The player opens or closes a card for the first time: the first card was open until now.
  function touch() {
    if (opened) return;
    opened = {};
    const first = cards()[0];
    if (first) {
      opened[first.key] = true;
      lit = first.key;
    }
  }

  function toggle(key) {
    touch();
    if (opened[key]) {
      delete opened[key];
      if (lit === key) lit = null;
    } else {
      opened[key] = true;
      lit = key;
    }
  }

  // ---- Drawing ----

  function search() {
    return '<div class="bpanel-pad" data-key="search"><label class="lab" for="battles-search">Search</label>' +
      '<input id="battles-search" class="field" type="text" spellcheck="false" autocomplete="off" placeholder="Battle # or agent…"' +
      ' data-battles-search value="' + esc(want.search) + '"></div>';
  }

  // One battle under its session: its number and Best, the score or "unfinished", the line under it.
  function battleLine(day, b, shine) {
    let score = "<span></span>";
    if (b.score !== null && b.score !== undefined) score = "<span>" + esc(b.score) + "</span>";
    else if (b.unfinished) score = '<span class="unfinished">unfinished</span>';
    // `shown` false: the view's search or Show only hides it from the cards.
    const hidden = b.shown === false;
    return '<button type="button" class="bline' + (b.key === shine ? " lit" : "") + (hidden ? " hidden" : "") + '" data-key="' + esc(b.key) + '"' +
      ' data-act="battles.jump" data-arg="' + esc(JSON.stringify({ day: day, key: b.key, hidden: hidden })) + '">' +
      '<span class="top"><span>' + esc(b.number) + (b.best ? '<span class="tag mini">Best</span>' : "") + "</span>" + score + "</span>" +
      (b.line ? '<span class="under">' + esc(b.line) + "</span>" : "") + "</button>";
  }

  // The dates as dropdowns: each date's head, and when it's open its sessions and battles.
  function tree() {
    const days = Array.isArray(data.days) ? data.days : [];
    const picked = view().day;
    const shine = litKey();
    return '<div class="tree" data-key="tree">' + days.map(function (d) {
      const open = dayOpen(d.day);
      let html = '<div class="day' + (open ? " open" : "") + '" data-key="day-' + esc(d.day) + '">' +
        '<button type="button" class="day-head" aria-expanded="' + (open ? "true" : "false") + '"' +
        (d.day === picked ? ' aria-current="date"' : "") + ' data-act="battles.day" data-arg="' + esc(JSON.stringify(d.day)) + '">' +
        '<span class="arr">&#x25B8;</span><span>' + esc(d.label) + '</span><span class="count">' + esc(d.count) + "</span></button>";
      if (open) {
        html += '<div class="day-inside">' + (d.sessions || []).map(function (s) {
          return '<div class="session">' + esc(s.label) + "</div>" +
            (s.battles || []).map(function (b) { return battleLine(d.day, b, shine); }).join("");
        }).join("") + "</div>";
      }
      return html + "</div>";
    }).join("") + "</div>";
  }

  // Sort battles by, Show only, and the summary with the credit to kowa at the bottom right.
  function bottom() {
    const v = view();
    const sorts = Array.isArray(data.sorts) ? data.sorts : [];
    const only = Array.isArray(data.only) ? data.only : [];
    const summary = Array.isArray(data.summary) ? data.summary : [];
    return '<div class="bpanel-pad bpanel-bottom" data-key="bottom">' +
      '<label class="lab" for="battles-sort">Sort battles by</label>' +
      '<select id="battles-sort" class="select" data-battles-sort>' + sorts.map(function (s) {
        return '<option value="' + esc(s.value) + '"' + (s.value === v.sort ? " selected" : "") + ">" + esc(s.label) + "</option>";
      }).join("") + "</select>" +
      '<div class="lab" id="battles-only">Show only</div>' +
      '<div class="only" role="group" aria-labelledby="battles-only">' + only.map(function (o) {
        return parts.check(o.label, "battles.only", v[o.value] === true, { arg: o.value });
      }).join("") + "</div>" +
      '<div class="bsum"><div class="bsum-lines">' + summary.map(function (s) { return "<div>" + esc(s) + "</div>"; }).join("") +
      '</div><div class="credit">credit to kowa</div></div></div>';
  }

  function warning(key, text, reason) {
    return '<div class="warn-note" data-key="' + key + '"><span class="ic">!</span><div>' + esc(text) +
      (reason ? '<div class="note">' + esc(reason) + "</div>" : "") + "</div></div>";
  }

  // The right side: the engine's note and problem, then the cards, or the words for none.
  function main() {
    let html = "";
    if (data.note) html += warning("note", data.note, null);
    if (data.problem) html += warning("problem", data.problem.text, data.problem.reason);
    const list = cards();
    if (list.length) {
      html += list.map(function (card, i) { return parts.battleCard(card, { open: isOpen(card, i) }); }).join("");
    } else if (data.empty) {
      html += '<div class="blank" data-key="empty">' + esc(data.empty) + "</div>";
    }
    return '<div class="bmain" data-key="main" data-stick="top">' + html + "</div>";
  }

  function draw() {
    if (!data) {
      return '<section class="battles" aria-label="Battles"><div class="bmain" data-key="main">' +
        '<div class="note" data-key="loading">Loading…</div></div></section>';
    }
    // Not set up, or Upstream remielle: the engine's words alone.
    const panel = data.set_up && !data.upstream ? '<div class="bpanel" data-key="panel">' + search() + tree() + bottom() + "</div>" : "";
    return '<section class="battles" aria-label="Battles">' + panel + main() + "</section>";
  }

  // ---- What the player does ----

  // Typing in Search: asked once the typing pauses.
  document.addEventListener("input", function (e) {
    const field = e.target;
    if (!field || !field.hasAttribute || !field.hasAttribute("data-battles-search") || !shown()) return;
    want.search = field.value;
    clearTimeout(typing);
    typing = setTimeout(function () {
      if (shown()) quietly(refresh(true));
    }, pause);
  });

  // Sort battles by.
  document.addEventListener("change", function (e) {
    const select = e.target;
    if (!select || !select.hasAttribute || !select.hasAttribute("data-battles-sort") || !shown()) return;
    want.sort = select.value;
    quietly(refresh(true));
  });

  function focusArrow(key) {
    const card = cardElement(key);
    const arrow = card ? card.querySelector(".arr") : null;
    if (arrow) arrow.focus();
  }

  const actions = {
    // A click on a closed card, an open card's head, or the arrow: it opens or closes.
    "battle.press": function (key, element) {
      const refocus = !!element && !!element.classList && element.classList.contains("arr") && document.activeElement === element;
      toggle(key);
      still();
      if (refocus) focusArrow(key);
    },
    // A date's head: a closed date opens and is picked; an open date that isn't picked is picked;
    // the picked date closes.
    "battles.day": function (day) {
      const picked = view().day;
      if (!daysOpen) {
        daysOpen = {};
        if (picked) daysOpen[picked] = true;
      }
      if (daysOpen[day] && day === picked) {
        delete daysOpen[day];
        still();
        return undefined;
      }
      daysOpen[day] = true;
      if (day === picked) {
        still();
        return undefined;
      }
      want.day = day;
      still();
      return refresh(true);
    },
    // A battle in the left panel: its date is picked, the battle opens and is scrolled into view.
    // One the search or Show only hides first clears them (the sort stays), so it can show.
    "battles.jump": function (arg) {
      if (!arg || typeof arg !== "object" || typeof arg.key !== "string") return undefined;
      const cleared = arg.hidden === true;
      if (cleared) {
        want.search = "";
        want.only = {};
        clearTimeout(typing);
        // A typed-in box keeps its own text through a redraw, so it's emptied here.
        const field = document.querySelector("input[data-battles-search]");
        if (field) field.value = "";
      }
      touch();
      opened[arg.key] = true;
      lit = arg.key;
      jumpTo = arg.key;
      if (cleared || arg.day !== view().day) {
        want.day = arg.day;
        still();
        return refresh(true);
      }
      still();
      scrollToJump();
      return undefined;
    },
    // A Show only checkbox: `value` is its name in the engine's list.
    "battles.only": function (value) {
      want.only[value] = !want.only[value];
      return refresh(true);
    },
  };

  // ---- When to read the battles again ----

  // The servers start or stop.
  engine.on("facts", function (f) {
    if (!f || !shown()) return;
    const now = typeof f.servers_state === "string" ? f.servers_state : null;
    if (now !== seen) {
      seen = now;
      quietly(refresh(false));
    }
  });

  // A task ends: what's installed, and so what can be read, can have changed.
  engine.on("task", function (t) {
    if (!t || t.state !== "ended" || t.id === endSeen) return;
    endSeen = t.id;
    if (shown()) quietly(refresh(false));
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
      if (s === "here" || s === "terminal") quietly(refresh(false));
    }, every);
  }

  window.screens.add("battles", {
    draw: draw,
    // `opening`: {battle: "<card key>"} opens that battle (Play's latest battle), or nothing.
    show: function (opening) {
      data = null;
      want = fresh();
      opened = null;
      lit = null;
      daysOpen = null;
      jumpTo = null;
      given = opening && typeof opening === "object" && typeof opening.battle === "string" ? opening.battle : null;
      clearTimeout(typing);
      seen = serversState();
      startTimer();
      quietly(refresh(false));
    },
    actions: actions,
  });
})();
