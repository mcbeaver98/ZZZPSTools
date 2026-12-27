// What the Change screens that add gear (W-Engine, Drive disc, Loadout) do the same way (spec 8):
// the Player UID box with Kick, reading the screen's view and when to read it again, sending an add
// through the Change lane, which ends with the `changed` event, and a form the engine settles. The
// rules for reading are Character's, which keeps its own code. The screens' views, what's in their
// forms and everything the player has set are theirs. Shiyu Defense / Deadly Assault works the same
// way, but what it sends is for everyone on the server.
//
// window.gear.screen(o) for a screen that adds gear:
//   o.id, o.title   the menu row's id ("wengine"), and the heading; a function gives one that changes
//   o.everyone      optional: what's sent is for everyone, so it has no UID and doesn't wait for one. The
//                   box and Kick are still there
//   o.args()        optional: what else the view is asked for; the UID goes along by itself
//   o.came(data, asked)   optional: hears each answer of the view that's taken, and what was asked
//   o.idBox         optional, for a screen whose view has a grid and the `panel` of the one picked: what
//                   its ID box says ("W-Engine ID"). The one picked and that box are kept here then,
//                   and go along with the view as `selected` and `by_id`
//   o.form          optional: the screen's window.gear.form, asked again when the screen opens, and
//                   with each read while the engine's answer for it is missing
// It gives back:
//   data()          what the view last said, or null until it has answered
//   panel()         its `panel`: the one picked, or null
//   boxText()       what the Player UID box shows
//   off()           the add buttons wait
//   head(extra)     the heading with the Player UID box and Kick; `extra` is HTML before the box
//   say()           the engine's line for a box that holds no UID, hidden while there's none
//   idBox()         the ID box with its Open button, for o.idBox
//   refresh()       reads the view now
//   later()         reads it a quarter of a second after the last key
//   send(name, args)   sends an add, with the UID the view was read for (none for o.everyone); nothing
//                   while off()
//   show()          the screen's show: reads the view and keeps it fresh while the screen shows
//   actions         the screen's actions from here: `<id>.kick`, and for o.idBox `<id>.pick` (a tile)
//                   and `<id>.open` (Open, or Enter in the ID box)
//
// window.gear.form(o) for a form the engine settles: the page keeps what the player has set, which
// shows at once, and after each edit the engine is asked with the whole form. It answers with {form:
// what it was asked with, settled, and the form's lists and words}. It can be any plain object.
//   o.call          what's asked ("drivedisc.form"), with {form}
//   o.blank         the form to start from; null for the engine's own blank one
//   o.args()        optional: what else goes along ({uid}), for an answer that depends on it
//   o.fresh         optional: the answer depends on the player's save too, so it's asked again with every
//                   read of the screen's view
// It gives back:
//   now()           the form as the player has it: draw this. `blank` until the engine has answered
//   reply()         what the engine last said, or null until it has answered
//   ready()         whether it said that for the form as it is now, and for o.args() as it is. An add sends
//                   reply().form, and only then, so what's sent is what's shown and checked
//   edit(change, typed)   `change(form)` changes it; the engine is asked at once, or when `typed`, a
//                   quarter of a second after the last key. Nothing before the first answer
//   stat(arg, find, element)   a stat line's change as parts.statLine gives it, {key,
//                   pick|id|value|rolls}: `find(form, key)` gives the {pick, id, value, rolls} it's for.
//                   Its boxes are typed in. With `element`, what the player changed, they're scrolled
//                   into view when they open
//   act(a)          a click the engine works out ({do: "more", key}). Clicks go along in the order made as
//                   `acts`, and none is lost: a click made while an answer to one is on its way waits for
//                   it, and an edit made then shows at once and is made again on that answer
//   ask()           asks for the form as it is now
//   read()          asks, when the answer for it is missing and none is on its way
//   blank()         a copy of the form the engine first answered with, for starting over
// An answer is only taken for the form it was asked with: one for an older form is let go, so it never
// undoes an edit. An answer to clicks is always taken, since only the engine knows what they did. After a
// refusal the form stays as the player has it (clicks still waiting are let go), and the next edit or the
// screen's next read asks again. When that's refused too, the form goes back to the last one the engine took,
// so one it never takes can't keep the player from changing anything else.
(function () {
  "use strict";

  const parts = window.parts;
  const engine = window.engine;
  const esc = parts.esc;

  // The view is read this long after the last key.
  const pause = 250;
  // After a click, the add buttons stay off at least this long, however quickly the change ends: an
  // extra item can't be taken back from the window.
  const atLeast = 700;
  // While the screen shows, its view is read again this often (a new player logs in, say).
  const every = 10000;

  function facts() {
    return window.app && window.app.state ? window.app.state.facts : null;
  }

  function serversState() {
    const f = facts();
    return f && typeof f.servers_state === "string" ? f.servers_state : null;
  }

  // A change is being sent from this window (the facts' `sending`), from any Change screen.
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

  function copy(value) {
    return JSON.parse(JSON.stringify(value));
  }

  function form(o) {
    let now = o.blank;
    let reply = null;
    let first = null;
    // The number of the newest ask, so a late answer is let go, and whether it's still on its way.
    let asked = 0;
    let waiting = false;
    // The timer that asks once the typing pauses, or 0.
    let typing = 0;
    // What waits for the answer to clicks, in the order made: {act} for more of them, {edit} for changes.
    let queue = [];
    // Clicks are on their way.
    let acting = false;
    // The newest answer was a refusal.
    let refused = false;
    // What o.args() was for the reply, as JSON.
    let repliedTo = "";

    function along() {
      return o.args ? o.args() : null;
    }

    function ready() {
      return !!reply && !acting && !queue.length && JSON.stringify(now) === JSON.stringify(reply.form) && repliedTo === JSON.stringify(along());
    }

    // Asks for the form as it is now, with `acts` when there are clicks. Nothing while clicks are on their
    // way: their answer is as new as this one's would be, and this one would have it let go.
    function ask(acts) {
      if (acting) return undefined;
      clearTimeout(typing);
      typing = 0;
      asked += 1;
      const mine = asked;
      const sent = JSON.stringify(now);
      const args = along();
      waiting = true;
      acting = !!acts;
      return engine.call(o.call, Object.assign({ form: copy(now) }, args, acts ? { acts: acts } : null)).then(function (r) {
        if (mine !== asked) return undefined;
        waiting = false;
        acting = false;
        // Typed in since: the pause asks for the form as it is by then.
        if (!acts && JSON.stringify(now) !== sent) return undefined;
        refused = false;
        reply = r;
        repliedTo = JSON.stringify(args);
        now = copy(r.form);
        if (!first) first = r.form;
        const rest = queue.length ? next() : undefined;
        redraw();
        return rest;
      }, function (err) {
        if (mine === asked) {
          waiting = false;
          acting = false;
          queue = [];
          if (refused && reply) {
            now = copy(reply.form);
            redraw();
          }
          refused = true;
        }
        throw err;
      });
    }

    // What waited: the changes at the front are made now, and the clicks after them go with the next ask.
    function next() {
      while (queue.length && queue[0].edit) queue.shift().edit(now);
      const acts = [];
      while (queue.length && queue[0].act) acts.push(queue.shift().act);
      return ask(acts.length ? acts : undefined);
    }

    function act(a) {
      if (!reply) return undefined;
      queue.push({ act: a });
      return acting ? undefined : next();
    }

    function edit(change, typed) {
      if (!reply) return undefined;
      // While clicks are on their way it's made again on their answer, and shows meanwhile: the next click
      // on the same button goes on from it.
      if (acting) queue.push({ edit: change });
      change(now);
      redraw();
      if (acting) return undefined;
      if (!typed) return ask();
      clearTimeout(typing);
      typing = setTimeout(function () { quietly(ask()); }, pause);
      return undefined;
    }

    function stat(arg, find, element) {
      const asking = edit(function (f) {
        const s = find(f, arg.key);
        ["pick", "id", "value", "rolls"].forEach(function (name) {
          if (name in arg) s[name] = arg[name];
        });
      }, "id" in arg || "value" in arg);
      // The line has just been drawn with its two boxes.
      if (arg.pick === "custom" && element) element.closest(".ds-line").scrollIntoView({ block: "nearest" });
      return asking;
    }

    return {
      now: function () { return now; },
      reply: function () { return reply; },
      ready: ready,
      edit: edit,
      stat: stat,
      act: act,
      ask: function () { return ask(); },
      read: function () {
        if (o.fresh ? !typing : !ready() && !waiting && !typing) quietly(ask());
      },
      blank: function () { return copy(first); },
    };
  }

  function screen(o) {
    // What the view last said, and the UID box's text it was read for: an add goes to that UID, not
    // to what the box holds by then.
    let data = null;
    let dataUid = "";
    // For o.idBox, kept until the window closes: `selected` is the one picked, once one is known;
    // `byId` is the ID box's text, asked once; `idTyped` is what that box holds.
    let selected = null;
    let byId = null;
    let idTyped = "";
    // The number of the newest view asked for, so a late reply can't undo a newer one, and how many
    // are still waiting for the engine.
    let asked = 0;
    let reading = 0;
    // The last UID used (play.facts' uid), for the box until the player types in it.
    let lastUid = null;
    // An add of this screen's was sent, and hasn't ended.
    let sent = false;
    // The last click on an add button is less than `atLeast` ago.
    let held = false;
    let holding = 0;
    let typing = 0;
    // What the facts last said about the servers, and whether a change was being sent.
    let seen = null;
    let sendingSeen = false;
    // The id of the last task whose end was seen.
    let endSeen = null;
    let timer = 0;

    function shown() {
      return !!window.app && window.app.state.screen === o.id;
    }

    function boxText() {
      const typed = parts.uidText();
      if (typed !== null) return typed;
      return lastUid || "";
    }

    function panel() {
      return data && data.panel ? data.panel : null;
    }

    // Another one has been picked than the one shown.
    function between() {
      const p = panel();
      return byId !== null || (!!p && selected !== p.id);
    }

    // The add buttons wait while a change is being sent, for a moment after a click, while the box
    // holds another UID than the view was read for, while it holds none, until the engine has
    // answered for the form as it is now, and until the one picked shows, so it's always the one added.
    function off() {
      return !data || sent || held || sending() || (!o.everyone && (dataUid !== boxText() || !!data.no_uid)) ||
        (!!o.form && !o.form.ready()) || (!!o.idBox && between());
    }

    // ---- Asking the engine ----

    function refresh() {
      asked += 1;
      const mine = asked;
      const a = Object.assign({ uid: boxText() }, o.args ? o.args() : null, o.idBox ? { selected: selected, by_id: byId } : null);
      reading += 1;
      if (o.form) o.form.read();
      const done = function () { reading -= 1; };
      const call = engine.call(o.id + ".view", a);
      call.then(done, done);
      return call.then(function (reply) {
        // Late, or the screen was left: show() reads it anew.
        if (mine !== asked || !shown()) return;
        data = reply && typeof reply === "object" ? reply : null;
        dataUid = a.uid;
        if (data && o.idBox) took(data, a.by_id);
        if (data && o.came) quietly(o.came(data, a));
        redraw();
      });
    }

    function took(reply, opened) {
      if (opened !== null) {
        // The ID box is asked once; its refusal is a card.
        if (byId === opened) byId = null;
        if (reply.by_id && reply.by_id.refused) window.app.error(reply.by_id.refused);
      }
      // The one the engine picked (the first tile, or the one opened by ID) stays picked.
      if (reply.panel && (selected === null || opened !== null)) selected = reply.panel.id;
    }

    function refreshIfShown() {
      if (shown()) quietly(refresh());
    }

    function later() {
      clearTimeout(typing);
      typing = setTimeout(refreshIfShown, pause);
    }

    function send(name, args) {
      if (off()) return undefined;
      sent = true;
      held = true;
      clearTimeout(holding);
      holding = setTimeout(function () {
        held = false;
        if (shown()) redraw();
      }, atLeast);
      redraw();
      return engine.call(name, o.everyone ? args : Object.assign({ uid: dataUid }, args)).then(null, function (err) {
        // Refused: nothing was sent.
        sent = false;
        redraw();
        throw err;
      });
    }

    // ---- Drawing ----

    function head(extra) {
      const text = boxText();
      return '<div class="ch-head" data-key="head"><h3>' + esc(typeof o.title === "function" ? o.title() : o.title) + "</h3>" +
        parts.uidBar({ text: text, uid: data && dataUid === text ? data.uid : null, extra: extra, kick: o.id + ".kick" }) + "</div>";
    }

    // Always drawn, hidden while there are no words: a line that came and went would move what's under
    // it, and a box or a grid that is moved loses its focus, its typing and its scroll.
    function say() {
      const words = data && data.no_uid ? data.no_uid : "";
      return '<div class="ch-say" data-key="no-uid"' + (words ? "" : " hidden") + ">" + esc(words) + "</div>";
    }

    function idBox() {
      return parts.idBox(o.idBox, o.id + ".open", idTyped);
    }

    // ---- What the player does ----

    function read() {
      redraw();
      return refresh();
    }

    const actions = {};
    actions[o.id + ".kick"] = function () {
      const text = boxText();
      if (text.trim() === "") return undefined;
      return engine.call("play.kick", { uid: text }).then(function () {
        // The kick saves; the view is read again now and once more in a moment.
        refreshIfShown();
        setTimeout(refreshIfShown, 2000);
      });
    };

    if (o.idBox) {
      // A tile: that one on the right, with what the player has set as it is.
      actions[o.id + ".pick"] = function (id) {
        selected = id;
        byId = null;
        return read();
      };
      // Open, or Enter in the ID box.
      actions[o.id + ".open"] = function (arg, element) {
        byId = parts.idText(element);
        return read();
      };
      // The box is only kept: Open or Enter asks it.
      document.addEventListener("input", function (e) {
        if (e.target && e.target.getAttribute && e.target.getAttribute("data-submit") === o.id + ".open") idTyped = e.target.value;
      });
    }

    document.addEventListener("input", function (e) {
      const field = e.target;
      if (!field || !field.hasAttribute || !field.hasAttribute("data-change-uid") || !shown()) return;
      // Another UID: the add buttons are off at once, and come back when the view is read for it.
      parts.setUid(field.value);
      redraw();
      later();
    });

    // ---- When to read the view again ----

    function ended() {
      sent = false;
      if (!shown()) return;
      redraw();
      quietly(refresh());
    }

    engine.on("changed", function (d) {
      if (d && d.screen === o.id) ended();
    });

    engine.on("facts", function (f) {
      if (!f) return;
      const now = typeof f.servers_state === "string" ? f.servers_state : null;
      const wasSending = sendingSeen;
      const moved = now !== seen;
      sendingSeen = !!f.sending;
      seen = now;
      // The change has ended (its `changed` may have come already), or the servers started or stopped.
      if (wasSending && !f.sending) ended();
      else if (moved) refreshIfShown();
    });

    // A task ends (a Kick from the terminal's servers, an import): the players can have changed.
    engine.on("task", function (t) {
      if (!t || t.state !== "ended" || t.id === endSeen) return;
      endSeen = t.id;
      refreshIfShown();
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

    // What the player has set is the screen's own, and stays.
    function show() {
      // A reply asked for before the screen was left is dropped.
      asked += 1;
      data = null;
      dataUid = "";
      clearTimeout(typing);
      seen = serversState();
      sendingSeen = sending();
      startTimer();
      // Asked again even when it's answered: the names in its lists can have changed meanwhile.
      if (o.form) quietly(o.form.ask());
      if (parts.uidText() !== null) {
        quietly(refresh());
        return;
      }
      // The box starts with the last UID used, as Play's does.
      engine.call("play.facts", null, { quiet: true }).then(function (f) {
        lastUid = f && typeof f.uid === "string" ? f.uid : lastUid;
      }, function () {}).then(refreshIfShown);
    }

    return {
      data: function () { return data; },
      panel: panel,
      boxText: boxText,
      off: off,
      head: head,
      say: say,
      idBox: idBox,
      refresh: refresh,
      later: later,
      send: send,
      show: show,
      actions: actions,
    };
  }

  window.gear = { screen: screen, form: form };
})();
