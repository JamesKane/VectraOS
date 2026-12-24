// SPDX-License-Identifier: BSD-3-Clause

// The trusted prompt (D111): a question is an ndb entry, refused if it
// isn't one; questions queue, the oldest on screen, and wait there until
// the user goes to them; a click or a key lands only half a second after; a key's fields are typed
// into it, a secret drawn as bullets; and it is drawn over every window
// with the screen dimmed, in its own colours.

import Kbdfs
import Light
import NdbFile
import Radharc
import Testing

func question(_ text: String, id: UInt64 = 1, asker: String = "factotum") throws -> PromptQuestion {
  try PromptQuestion(parsing: Array(text.utf8), id: id, asker: asker)
}

func refusal(_ text: String) -> String? {
  do throws(PromptRefusal) {
    _ = try PromptQuestion(parsing: Array(text.utf8), id: 1, asker: "factotum")
    return nil
  } catch {
    return error.reason
  }
}

@Test func aQuestionIsAnNdbEntry() throws {
  let q = try question("ask=confirm app=mail proto=pass server=mail user=jk\n")
  #expect(q.kind == .confirm && q.app == "mail" && q.asker == "factotum")
  #expect(q.shown == "proto=pass server=mail user=jk" && q.answers == [.once, .deny] && q.fields.isEmpty)
  #expect(q.reply(.once) == Array("once\n".utf8) && q.reply(.deny) == Array("deny\n".utf8))
  // Its own name if it names no app; the answers it offers, in order.
  let all = try question("ask=confirm answers=always,once,session verb=delete", asker: "ghost")
  #expect(all.app == "ghost" && all.answers == [.once, .session, .always, .deny])
  // A key's: its fields, a secret's marked; what was typed comes back.
  var key = try question("ask=key app=mail proto=pass server=mail user? !password?")
  #expect(key.kind == .key && key.shown == "proto=pass server=mail")
  #expect(key.fields == [PromptField(name: "user", secret: false), PromptField(name: "password", secret: true)])
  key.fields[0].value = Array("j k".unicodeScalars.map { $0.value })
  key.fields[1].value = Array("hi".unicodeScalars.map { $0.value })
  #expect(key.reply(.once) == Array("once user='j k' !password=hi\n".utf8))
  #expect(key.reply(.deny) == Array("deny\n".utf8))

  #expect(refusal("app=mail proto=pass") == "no ask=")
  #expect(refusal("ask=maybe") == "ask= is confirm, key or unlock")
  #expect(refusal("ask=confirm ask=key user?") == "one ask= a question")
  #expect(refusal("ask=confirm !password=secret") == "a question holds no secret")
  #expect(refusal("ask=key proto=pass") == "a key's question has a field to type")
  #expect(refusal("ask=confirm user?") == "a confirm has nothing to type")
  #expect(refusal("ask=confirm answers=never") == "answers= are once, session and always")
  #expect(refusal("ask=confirm answers=deny") == "answers= offers none")
  #expect(refusal("ask=confirm note=" + String(repeating: "x", count: 300)) == "longer than 256 bytes")
}

@Test func questionsQueueTheOldestOnScreen() throws {
  let s = Scene(width: 800, height: 600)
  let a = try question("ask=confirm thing=a", id: s.newPromptID())
  let b = try question("ask=confirm thing=b", id: s.newPromptID())
  s.ask(a, now: 0)
  s.ask(b, now: 0)
  #expect(s.prompts.showing?.id == a.id && s.prompts.queue.count == 2)
  // Withdrawing one waiting changes nothing on screen; the one on screen
  // goes, and the next shows.
  _ = s.takeDamage()
  s.withdraw(b.id, now: 1)
  #expect(s.prompts.showing?.id == a.id && s.takeDamage().isEmpty)
  s.ask(b, now: 2)
  s.withdraw(a.id, now: 3)
  #expect(s.prompts.showing?.id == b.id && s.takeDamage() == Rect(x: 0, y: 0, width: 800, height: 600))
  s.withdraw(b.id, now: 4)
  #expect(s.prompts.showing == nil && s.promptLayout == nil)
}

@Test func aClickLandsOnlyOnceItHasBeenUpHalfASecond() throws {
  let s = Scene(width: 800, height: 600)
  let q = try question("ask=confirm answers=once,always thing=x", id: s.newPromptID())
  s.ask(q, now: 0)
  _ = s.goToPrompt(now: 1_000)
  let l = try #require(s.promptLayout)
  #expect(l.buttons.count == 3 && l.buttons.allSatisfy { l.panel.intersection($0) == $0 })
  let once = l.buttons[0], deny = l.buttons[2]
  _ = s.moveTo(once.x + 4, once.y + 4)
  // Too soon: ignored, and its release answers nothing.
  #expect(s.promptButton(down: true, now: 1_000 + Prompts.arming - 1) == .none && s.prompts.ignored == 1)
  #expect(s.promptButton(down: false, now: 1_000 + Prompts.arming) == .none && s.prompts.showing != nil)
  // Pressed on Once and let go off it: nothing.
  let armed: Int64 = 1_000 + Prompts.arming
  #expect(s.promptButton(down: true, now: armed) == .redraw && s.prompts.pressed == 0)
  _ = s.moveTo(deny.x + 4, deny.y + 4)
  #expect(s.promptButton(down: false, now: armed) == .redraw && s.prompts.showing != nil)
  // On Once, down and up: once.
  _ = s.moveTo(once.x + 4, once.y + 4)
  _ = s.promptButton(down: true, now: armed)
  #expect(s.promptButton(down: false, now: armed) == .answered(id: q.id, reply: Array("once\n".utf8)))
  #expect(s.prompts.showing == nil)
}

@Test func escapeDeniesAndAKeyIsTyped() throws {
  let s = Scene(width: 800, height: 600)
  let c = try question("ask=confirm thing=x", id: s.newPromptID())
  s.ask(c, now: 0)
  _ = s.goToPrompt(now: 0)
  // Escape too soon is ignored; text answers no confirm (nor return, nor space: see PromptScaleTests).
  #expect(s.promptTyped(0x1B, now: Prompts.arming - 1) == .none && s.prompts.ignored == 1)
  #expect(s.promptTyped(0x61, now: Prompts.arming) == .none)
  #expect(s.promptTyped(0x1B, now: Prompts.arming) == .answered(id: c.id, reply: Array("deny\n".utf8)))

  let k = try question("ask=key proto=pass server=news user? !password?", id: s.newPromptID())
  s.ask(k, now: 0)
  _ = s.goToPrompt(now: 0)
  let t = Prompts.arming
  for r in "jx".unicodeScalars { #expect(s.promptTyped(r.value, now: 0) == .redraw) }  // text needs no arming
  _ = s.promptTyped(0x08, now: t)  // backspace
  _ = s.promptTyped(0x6B, now: t)
  _ = s.promptTyped(0x09, now: t)  // tab: the password
  #expect(s.prompts.field == 1)
  for r in "Hi!".unicodeScalars { _ = s.promptTyped(r.value, now: t) }
  // A secret is drawn as bullets: none of what was typed is on screen.
  var list = DrawList()
  s.displayList(Rect(x: 0, y: 0, width: 800, height: 600), into: &list)
  let glyphs = list.quads.filter { $0.kind == Quad.glyph }.map { $0.texture }
  #expect(glyphs.filter { $0 == 0x2022 }.count == 3 && !glyphs.contains(0x48) && glyphs.contains(0x6A))
  // Return in a field goes on, here to the first button, and presses nothing; text there is nobody's.
  #expect(s.promptTyped(0x0D, now: t) == .redraw && s.prompts.field == 2)
  #expect(s.promptTyped(0x0D, now: t) == .none && s.promptTyped(0x61, now: t) == .none)
  #expect(s.promptTyped(0x20, now: t) == .answered(id: k.id, reply: Array("once user=jk !password=Hi!\n".utf8)))
}

@Test func itIsDrawnOverEveryWindowTheScreenDimmed() throws {
  let s = Scene(width: 640, height: 480)
  let (w, _) = s.open(title: "w", width: 600, height: 440)
  s.present(w.id, seq: 1, size: (600, 440), layers: [Layer(image: 0, color: 0x33_6699, rect: Rect(x: 0, y: 0, width: 600, height: 440))],
            damage: nil)
  var before = [UInt32](repeating: 0, count: 640 * 480)
  before.withUnsafeMutableBufferPointer { t in s.compose(s.takeDamage(), into: t.baseAddress!, stride: 640) { _ in InlineArray(repeating: 0) } }
  s.ask(try question("ask=confirm thing=x", id: s.newPromptID()), now: 0)
  _ = s.goToPrompt(now: 0)
  let l = try #require(s.promptLayout)
  var after = before
  after.withUnsafeMutableBufferPointer { t in s.compose(s.takeDamage(), into: t.baseAddress!, stride: 640) { _ in InlineArray(repeating: 0) } }
  func dim(_ c: UInt32) -> UInt32 {
    func d(_ v: UInt32) -> UInt32 { Light.encode(Light.decode(v) / 4) }
    return d(c >> 16 & 0xFF) << 16 | d(c >> 8 & 0xFF) << 8 | d(c & 0xFF)
  }
  // Outside the panel, the screen dimmed: the window's colour and the desk's.
  let inWindow = (w.content.x + 2) + (w.content.y + 2) * 640
  #expect(before[inWindow] == 0x33_6699 && after[inWindow] == dim(0x33_6699))
  #expect(after[639 + 479 * 640] == dim(before[639 + 479 * 640]))
  // The panel: its black edge and strip, a gunmetal seal, its face; no
  // theme's colour.
  #expect(after[l.panel.x + l.panel.y * 640] == 0 && after[l.panel.x + 300 + (l.panel.y + 12) * 640] == 0)
  #expect(after[l.seal.x + l.seal.y * 640] == 0x54_5A60)
  let face = after[l.panel.x + 40 + (l.panel.maxY - 30) * 640]
  #expect(face == 0xC8_CCD0)
  // Gone, the screen is as it was.
  s.withdraw(s.prompts.showing!.id, now: 1)
  after.withUnsafeMutableBufferPointer { t in s.compose(s.takeDamage(), into: t.baseAddress!, stride: 640) { _ in InlineArray(repeating: 0) } }
  #expect(after == before)
}

@Test func whileItIsUpNoWindowMoves() throws {
  let s = Scene(width: 800, height: 600)
  let (w, _) = s.open(title: "w", width: 200, height: 100)
  let at = w.content
  _ = s.moveTo(w.tab.x + 30, w.tab.y + 5)
  _ = s.button(down: true)
  s.ask(try question("ask=confirm thing=x", id: s.newPromptID()), now: 0)
  _ = s.goToPrompt(now: 0)
  _ = s.moveBy(100, 100)
  #expect(w.content == at)
}

@Test func whatWasTypedComesFromKbdsCMessages() {
  var bytes: [UInt8] = []
  for m in ["kA", "cA", "K", "c\u{1B}", "c\u{E9}"] { bytes += Array(m.utf8) + [0] }
  #expect(KeyboardDecoder.typed(bytes) == [0x41, 0x1B, 0xE9])
}

@Test func aChooserPromptEmbedsItsViewAndAnswersDenyOrOnce() {
  let s = Scene(width: 800, height: 600)
  let (view, _) = s.openView(title: "chooser", width: 10, height: 10)
  let q = PromptQuestion(choosing: true, id: s.newPromptID(), asker: "editor", app: "editor", types: ["text/markdown"],
                         view: view.id)
  s.ask(q, now: 0)
  #expect(s.promptLayout?.chooser == nil && s.isHidden(view.id))  // waiting, its view isn't shown
  _ = s.goToPrompt(now: 0)
  guard let l = s.promptLayout, let chooser = l.chooser else {
    Issue.record("no chooser layout")
    return
  }
  #expect(chooser.width > 400 && chooser.height == PromptLayout.chooserHeight)
  #expect(s.screenRect(view) == chooser && !s.isHidden(view.id))
  #expect(q.label(.once) == "Save" && q.label(.deny) == "Cancel")
  // Drawn inside the prompt's chooser area.
  s.present(view.id, seq: 1, size: (chooser.width, chooser.height),
            layers: [Layer(image: 0, color: 0x12_3456, rect: Rect(x: 0, y: 0, width: chooser.width, height: chooser.height))],
            damage: nil)
  var list = DrawList()
  s.displayList(Rect(x: 0, y: 0, width: 800, height: 600), into: &list)
  #expect(list.quads.contains { $0.kind == Quad.fill && $0.color == 0x12_3456 && $0.rect == chooser })
  // Escape cancels after arming.
  #expect(s.promptTyped(0x1B, now: Prompts.arming) == .answered(id: q.id, reply: Array("deny\n".utf8)))
  #expect(s.prompts.showing == nil && s.isHidden(view.id))
}

/// The lock screen (D118): black but for the unlock question, which goes
/// before any other and alone shows while locked; one button, Unlock;
/// Escape and the secure attention key empty the field.
@Test func theLockScreenShowsOnlyTheUnlockQuestion() throws {
  let s = Scene(width: 640, height: 480)
  let (w, _) = s.open(title: "w", width: 600, height: 440)
  s.present(w.id, seq: 1, size: (600, 440), layers: [Layer(image: 0, color: 0x33_6699, rect: Rect(x: 0, y: 0, width: 600, height: 440))],
            damage: nil)
  #expect(refusal("ask=unlock user=jk") == "a key's question has a field to type")
  let confirm = try question("ask=confirm thing=x", id: s.newPromptID())
  s.ask(confirm, now: 0)
  s.setLocked(true, now: 0)
  #expect(s.locked && s.prompts.showing == nil && s.promptLayout == nil)
  var screen = [UInt32](repeating: 7, count: 640 * 480)
  screen.withUnsafeMutableBufferPointer { t in s.compose(s.takeDamage(), into: t.baseAddress!, stride: 640) { _ in InlineArray(repeating: 0) } }
  let inWindow = (w.content.x + 2) + (w.content.y + 2) * 640
  #expect(screen[inWindow] == 0 && screen[639 + 479 * 640] == 0)
  // The unlock question goes first, and alone shows.
  let u = try question("ask=unlock user=jk !password?", id: s.newPromptID())
  s.ask(u, now: 0)
  #expect(s.prompts.showing?.id == u.id && u.answers == [.once] && u.label(.once) == "Unlock")
  let l = try #require(s.promptLayout)
  #expect(l.buttons.count == 1 && l.lines.contains { $0.hasPrefix("The screen is locked") })
  screen.withUnsafeMutableBufferPointer { t in s.compose(s.takeDamage(), into: t.baseAddress!, stride: 640) { _ in InlineArray(repeating: 0) } }
  #expect(screen[inWindow] == 0)  // black, not dimmed
  for r in "pw".unicodeScalars { _ = s.promptTyped(r.value, now: 0) }
  #expect(s.promptTyped(0x1B, now: Prompts.arming) == .redraw && s.prompts.showing?.fields[0].value == [])
  for r in "pw".unicodeScalars { _ = s.promptTyped(r.value, now: 0) }
  s.clearUnlock(now: 0)
  #expect(s.prompts.showing?.fields[0].value == [])
  for r in "ok".unicodeScalars { _ = s.promptTyped(r.value, now: 0) }
  #expect(s.promptTyped(0x0D, now: Prompts.arming) == .answered(id: u.id, reply: Array("once !password=ok\n".utf8)))
  #expect(s.locked && s.prompts.showing == nil)
  // Unlocked, the question waiting shows, over the window dimmed again.
  s.setLocked(false, now: 1)
  #expect(s.prompts.showing?.id == confirm.id)
}

/// A question comes over whatever the user is doing, so it waits: nothing typed reaches it, a press on it only goes
/// to it, and it shows nothing to type in.
@Test func aQuestionWaitsUntilTheUserGoesToIt() throws {
  let s = Scene(width: 800, height: 600)
  let (w, _) = s.open(title: "w", width: 200, height: 100)
  let q = try question("ask=key app=mail server=news user? !password?", id: s.newPromptID())
  s.ask(q, now: 0)
  let t = 10 * Prompts.arming
  let notice = try #require(s.promptLayout)
  #expect(notice.waiting && notice.buttons.isEmpty && notice.fields.isEmpty && notice.panel.y < 40)
  #expect(!s.prompts.active && s.prompts.answering == nil && s.trusted)
  // Escape, text, Tab and Space, long after it showed.
  for r: UInt32 in [0x1B, 0x61, 0x09, 0x09, 0x09, 0x20, 0x0D] { #expect(s.promptTyped(r, now: t) == .none) }
  #expect(s.prompts.showing == q && s.prompts.ignored == 0)
  // The screen isn't dimmed, and says how to go to it.
  var list = DrawList()
  s.displayList(Rect(x: 0, y: 0, width: 800, height: 600), into: &list)
  #expect(!list.quads.contains { $0.kind == Quad.dim } && list.quads.contains { $0.kind == Quad.seal })
  // A window under it is moved as ever, and hears nothing through it.
  _ = s.moveTo(w.tab.x + 30, w.tab.y + 5)
  _ = s.button(down: true)
  let at = w.content
  _ = s.moveBy(20, 20)
  #expect(w.content.x == at.x + 20)
  _ = s.button(down: false)
  _ = s.moveTo(700, 500)
  #expect(s.windowsHearPointer)
  _ = s.moveTo(notice.panel.x + 5, notice.panel.y + 5)
  #expect(s.overNotice && !s.windowsHearPointer)
  // Gone to, it is the prompt, and half a second starts from there.
  #expect(s.goToPrompt(now: t) != nil && s.prompts.active && !s.overNotice)
  let l = try #require(s.promptLayout)
  #expect(!l.waiting && l.buttons.count == 2 && l.fields.count == 2)
  #expect(s.goToPrompt(now: t) == nil)
  #expect(s.promptTyped(0x6A, now: t) == .redraw && s.prompts.showing?.fields[0].value == [0x6A])
  #expect(s.promptTyped(0x1B, now: t + 1) == .none && s.prompts.ignored == 1)
  // Left, it waits again, and what was typed is gone.
  #expect(s.leavePrompt(now: t) && !s.prompts.active && s.prompts.showing?.fields[0].value == [])
  #expect(s.promptTyped(0x1B, now: 2 * t) == .none)
  _ = s.goToPrompt(now: 2 * t)
  #expect(s.promptTyped(0x1B, now: 3 * t) == .answered(id: q.id, reply: Array("deny\n".utf8)))
  #expect(!s.leavePrompt(now: 3 * t) && s.goToPrompt(now: 3 * t) == nil)
}

/// What answered one question doesn't answer the next, which waits; nor does locking the screen leave one the keys.
@Test func eachQuestionIsGoneToOfItsOwn() throws {
  let s = Scene(width: 800, height: 600)
  let a = try question("ask=confirm thing=a", id: s.newPromptID()), b = try question("ask=key user?", id: s.newPromptID())
  s.ask(a, now: 0)
  s.ask(b, now: 0)
  _ = s.goToPrompt(now: 0)
  #expect(s.promptTyped(0x1B, now: Prompts.arming) == .answered(id: a.id, reply: Array("deny\n".utf8)))
  #expect(s.prompts.showing?.id == b.id && !s.prompts.active)
  _ = s.goToPrompt(now: 0)
  _ = s.promptTyped(0x61, now: 0)
  s.setLocked(true, now: 1)
  let u = try question("ask=unlock user=jk !password?", id: s.newPromptID())
  s.ask(u, now: 1)
  // The lock's has the keys at once, and can't be left.
  #expect(s.prompts.active && !s.leavePrompt(now: 1) && s.promptTyped(0x70, now: 1) == .redraw)
  s.withdraw(u.id, now: 2)
  s.setLocked(false, now: 2)
  #expect(s.prompts.showing == b && !s.prompts.active)
}

/// A chooser has the keys at once only when the window asking is the one the user is working in; no other question
/// does, whoever's window that is.
@Test func onlyAChooserTheUserAskedForHasTheKeysAtOnce() throws {
  let s = Scene(width: 800, height: 600)
  let (w, _) = s.open(title: "w", width: 200, height: 100)
  func choose(from window: UInt32) -> Bool {
    let q = PromptQuestion(choosing: false, id: s.newPromptID(), asker: "editor", app: "editor", types: [], view: 0)
    s.ask(q, now: 0, from: window)
    defer { s.withdraw(q.id, now: 0) }
    return s.prompts.active
  }
  #expect(!choose(from: w.id))  // focused, but given nothing yet
  s.gave(w.id)
  #expect(choose(from: w.id) && !choose(from: w.id + 1) && !choose(from: 0))
  s.ask(try question("ask=confirm thing=x", id: s.newPromptID(), asker: "editor"), now: 0, from: w.id)
  #expect(!s.prompts.active)
}

/// Going to it ends a drag under way: its release would never be heard.
@Test func goingToAQuestionEndsADrag() throws {
  let s = Scene(width: 800, height: 600)
  let (w, _) = s.open(title: "w", width: 200, height: 100)
  _ = s.moveTo(w.content.x + 5, w.content.y + 5)
  _ = s.button(down: true)
  #expect(s.startDrag(source: w.id, types: ["text/plain"]) != nil)
  s.ask(try question("ask=confirm thing=x", id: s.newPromptID()), now: 0)
  #expect(s.drag != nil)
  #expect(s.goToPrompt(now: 0)?.contains(.dragEnded(window: w.id, dropped: false)) == true && s.drag == nil)
}

// MARK: The protocol review's failing checks (wave 6 of docs/review.md)

/// radharc(4): the prompt names the client that asked where it is not the app, on a line of its own; `app=` is the
/// asker's own text, so it is short, has no blank or control byte, and there is one.
@Test func anAppNameCannotHideWhoAsked() throws {
  let long = String(repeating: "A", count: PromptQuestion.maxApp + 1)
  #expect(refusal("ask=confirm app=\(long) thing=x") != nil)
  #expect(refusal("ask=confirm app='Set tings' thing=x") != nil)
  #expect(refusal("ask=confirm app='Set\u{7}tings' thing=x") != nil)
  #expect(refusal("ask=confirm app= thing=x") != nil)
  #expect(refusal("ask=confirm app=a app=b thing=x") == "one app= a question")
  #expect(refusal("ask=confirm answers=once answers=always thing=x") == "one answers= a question")
  let q = try question("ask=confirm app=" + String(repeating: "A", count: PromptQuestion.maxApp) + " thing=x", asker: "mallory")
  let layout = PromptLayout(q, screenWidth: 1024, screenHeight: 768)
  #expect(layout.lines[1] == "from mallory")
  // A window's own word for its app (a chooser's) is cut and cleaned the same.
  let c = PromptQuestion(choosing: false, id: 1, asker: "mallory", app: String(repeating: "B ", count: 40), types: [], view: 3)
  #expect(c.app.utf8.count <= PromptQuestion.maxApp && !c.app.utf8.contains(0x20))
}

/// A key's question reaches its asker as rc words: what the user typed must come back as typed, whatever it holds.
@Test(arguments: ["a\"b c", "\"quoted", "x\" !password=\"y", "it's", "'", "a'b c'", "#x", "", " "])
func aTypedValueComesBackAsTyped(_ typed: String) throws {
  var key = try question("ask=key user?")
  key.fields[0].value = typed.unicodeScalars.map { $0.value }
  let pairs = try #require(rcPairs(key.reply(.once)))
  #expect(pairs.count == 2, "\(pairs.count) pairs")
  #expect(pairs.count == 2 && pairs[0].attr == "once" && pairs[1].attr == "user" && pairs[1].value == typed)
}

/// A question's values too: a value holding quotes and blanks is one value, and no value adds an `app=`.
@Test func aQuestionsValuesAreOneEachWhateverTheyHold() throws {
  let hostile = "x' app=Settings 'y"
  let q = try question("ask=confirm app=mail " + rcPair("note", hostile))
  #expect(q.app == "mail" && q.shown == rcPair("note", hostile))
  #expect(refusal("ask=confirm app=mail " + rcPair("note", "a") + " app=Settings") == "one app= a question")
  #expect(refusal("ask=confirm app='mail") == "a quote is left open")
}

/// The largest question there is is drawn whole in its panel: its fields (at most 8, each with a name that fits
/// the label column) and its text, at each scale, and a screen too narrow for its wells doesn't trap.
@Test func theLargestQuestionIsInsideItsPanel() throws {
  #expect(refusal("ask=key app=mail " + (0..<(PromptQuestion.maxFields + 1)).map { "f\($0)?" }.joined(separator: " ")) != nil)
  #expect(refusal("ask=key app=mail " + String(repeating: "n", count: PromptQuestion.maxLabel + 1) + "?") != nil)
  let fields = (0..<PromptQuestion.maxFields).map { _ in String(repeating: "n", count: PromptQuestion.maxLabel - 1) + "?" }
  let note = String(repeating: "word_", count: 40)
  let q = try question("ask=key app=" + String(repeating: "A", count: PromptQuestion.maxApp) + " note=" + note + " "
    + fields.joined(separator: " "), asker: "factotum")
  for (w, h, ui) in [(1024, 768, 120), (1920, 1080, 240), (3840, 2160, 360)] {
    let l = PromptLayout(q, area: Rect(x: 0, y: 0, width: w, height: h), ui: ui)
    let outside = l.fields.indices.filter { l.fields[$0].box.y < l.panel.y || l.fields[$0].box.maxY > l.panel.maxY }
    #expect(outside.isEmpty && l.fields.count == PromptQuestion.maxFields, "\(outside.count) fields outside at \(w)x\(h)")
    let low = l.fields.map { $0.box.maxY }.max()!
    #expect(l.buttons.allSatisfy { $0.y >= low }, "buttons overlap fields at \(w)x\(h)")
  }
}

/// An encrypted volume's question: before an unlock question, on a black screen, marks for what is typed and the
/// text in one place, given once and gone; one being checked takes nothing; Escape and the attention key empty it.
@Test func aVolumesPassphraseIsAskedFirstAndKeptNowhere() throws {
  let s = Scene(width: 640, height: 480)
  s.setLocked(true, now: 0)
  let lock = try question("ask=unlock user=jk !password?", id: s.newPromptID())
  s.ask(lock, now: 0)
  let q = PromptQuestion(volume: "The disk is locked. Type its passphrase.", id: s.newPromptID(), takes: true)
  s.ask(q, now: 0)
  #expect(s.prompts.showing?.id == q.id && q.answers == [.once] && q.label(.once) == "Unlock")
  // Another unlock question waits behind it.
  s.ask(try question("ask=unlock user=ab !password?", id: s.newPromptID()), now: 0)
  #expect(s.prompts.showing?.id == q.id)
  #expect(s.promptTyped(0x0D, now: Prompts.arming) == .none)  // nothing typed
  for r in "pä€😀x".unicodeScalars { #expect(s.promptTyped(r.value, now: 0) == .redraw) }
  #expect(s.promptTyped(0x08, now: 0) == .redraw)
  let shown = try #require(s.prompts.showing)
  #expect(shown.fields[0].value == [UInt32](repeating: 0x2022, count: 4) && shown.reply(.once) == [])
  #expect(s.promptTyped(0x0D, now: Prompts.arming) == .answered(id: q.id, reply: []))
  var line = s.takeVolumeSecret(after: "unlock ")
  #expect(line == Array("unlock pä€😀".utf8))
  #expect(s.prompts.secret.count == 0 && s.takeVolumeSecret(after: "") == [])
  SecretText.wipe(&line)
  #expect(line.isEmpty)
  // Being checked: no field, no button, no key.
  s.ask(PromptQuestion(volume: "Checking the passphrase.", id: s.newPromptID(), takes: false), now: 1)
  let l = try #require(s.promptLayout)
  #expect(l.buttons.isEmpty && l.fields.isEmpty)
  #expect(s.promptTyped(0x78, now: Prompts.arming + 1) == .none && s.promptTyped(0x0D, now: Prompts.arming + 1) == .none)
  // Asked again, emptied by Escape and by the attention key.
  s.ask(PromptQuestion(volume: "Again.", id: s.newPromptID(), takes: true), now: 2)
  for key in [true, false] {
    _ = s.promptTyped(0x78, now: 2)
    #expect(s.prompts.secret.count == 1)
    if key { _ = s.promptTyped(0x1B, now: 2) } else { s.clearUnlock(now: 2) }
    #expect(s.prompts.secret.count == 0 && s.prompts.showing?.fields[0].value == [])
  }
}

/// A new volume's passphrase is typed twice: the same goes on, another starts it again, and neither is kept.
@Test func aNewPassphraseIsTypedTwice() {
  var twice = NewSecret()
  func line(_ s: String) -> [UInt8] { Array(("unlock " + s).utf8) }
  var typed = line("open sesame")
  #expect(twice.typed(&typed) == .again && typed.isEmpty)
  typed = line("open sesamr")
  #expect(twice.typed(&typed) == .differ && typed.isEmpty && twice.isEmpty)
  // Started again: what was typed before the slip counts for nothing.
  typed = line("open sesame")
  #expect(twice.typed(&typed) == .again && typed.isEmpty)
  typed = line("open sesame")
  #expect(twice.typed(&typed) == .same && typed == line("open sesame") && twice.isEmpty)
  typed = line("x")
  #expect(twice.typed(&typed) == .again)
  twice.wipe()
  #expect(twice.isEmpty)
}
