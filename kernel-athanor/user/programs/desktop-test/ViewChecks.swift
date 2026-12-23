// A view's token (radharc-window(5)): who holds it can show the view, and learns nothing of its input.
import IPC
import Node
import Radharc
import Sys

/// Whether `window` is refused `token` as its embedding `id`, as `invalid`.
func embedRefused(_ window: inout RadharcIPC.WindowClient, _ token: consuming Handle, id: UInt32) -> Bool {
  do throws(IPCError<RadharcIPC.WindowError>) {
    try window.embed(token, id: id, area: RadharcIPC.Area(x: 0, y: 0, width: 20, height: 20))
    return false
  } catch {
    if case .remote(.invalid) = error { return true }
    return false
  }
}

func viewChecks(_ ns: Namespace, _ compositor: inout RadharcIPC.CompositorClient) {
  guard let hostOpened = try? compositor.open(title: "view-host", width: 200, height: 120) else { return check(false, "a view's host opens") }
  var host = windowClient(hostOpened)
  check((try? host.place(x: 320, y: 300)) != nil, "the host places itself")
  guard let opened = try? compositor.openView(title: "view", width: 10, height: 10) else { return check(false, "a view opens") }
  var inputMemory: Handle?, doorbell: Handle?
  var view = windowClient(opened, input: &inputMemory, doorbell: &doorbell)
  guard let memory = inputMemory, let bellSignal = doorbell,
    let map = try? Mapping(shared: memory, length: UInt64(WindowInput.memoryBytes))
  else { return check(false, "the view's input ring") }
  let bell = Bell(signal: bellSignal, mapping: map)
  guard var ring = unsafe InputConsumer(attaching: bell.mapping.address, size: WindowInput.size) else {
    return check(false, "the view's input ring")
  }
  check((try? host.viewToken()) == nil, "a window that isn't a view has no token")

  // The token: one page, to read alone.
  guard let token = try? view.viewToken(), let page = try? Mapping(shared: token, length: 4096, writable: false) else {
    return check(false, "a view gives its token")
  }
  check((try? Memory.info(token))?.pages == 1, "the token is one page")
  check((try? Mapping(shared: token, length: 4096, writable: true)) == nil, "its holder can't write it")
  func copy() -> Handle? { try? token.duplicate(Rights.mapRead | Rights.grant) }
  /// The page's words after the mark, together.
  func rest() -> UInt64 { stride(from: UInt64(8), to: 4096, by: 8).reduce(0) { $0 | ath_load64(page.base + $1) } }

  // What isn't a token.
  if let input = try? memory.duplicate(Rights.mapRead | Rights.grant) {
    check(embedRefused(&host, input, id: 1), "the view's input memory is no token")
  } else {
    check(false, "a copy of the view's input memory")
  }
  if let other = try? Memory.create(pages: 1), let filled = try? Mapping(other, length: 4096) {
    store64(filled.base, ath_load64(page.base))
    check(embedRefused(&host, other, id: 1), "a memory of the embedder's own, with the mark last seen, is no token")
  } else {
    check(false, "a memory of the test's own")
  }
  let resizable = sys(Call.memCreate, 1, 4, 2, 0)
  check(resizable.status == 0 && embedRefused(&host, Handle(raw: resizable.r1), id: 1), "a memory its giver can shrink is refused")
  if let pager = try? Endpoint.create() {
    let paged = sys(Call.memCreate, 1, 8, 0, pager.raw)
    check(paged.status == 0 && embedRefused(&host, Handle(raw: paged.r1), id: 1), "a memory its giver may never supply is refused")
    _ = consume pager
  }

  // Shown: configured for its area, and drawn there.
  let area = RadharcIPC.Area(x: 20, y: 20, width: 60, height: 40)
  guard let first = copy(), (try? host.embed(first, id: 1, area: area)) != nil else { return check(false, "the host embeds the view by its token") }
  var seq: UInt64 = 0
  check(waitFor(&view, seconds: 10) { e in
    if case .configure(let c) = e, c.width == 60, c.height == 40 { seq = c.seq; return true }
    return false
  }, "the view is configured for the area")
  let all = RadharcIPC.Area(x: 0, y: 0, width: 60, height: 40)
  let presented = (try? view.present(seq: seq, width: 60, height: 40, layers: [RadharcIPC.Layer(image: 0, color: 0x0012_3456, area: all)],
                                     damage: [], acquire: 0, number: 1)) != nil
  guard let place = listedArea(ns, "view-host") else { return check(false, "the host is listed") }
  let (x, y) = (place[0] + 50, place[1] + 40)
  check(presented && until { pixel(ns, x, y, is: "123456") }, "the embedder's window shows what the view draws")

  // Its input is its own: a press over it comes to its ring, and the token's page is as it was.
  let mark = ath_load64(page.base)
  checkInput(click(ns, x, y), "the pointer clicks the view")
  checkInput(waitFor(&ring, bell, seconds: 20) { $0.kind == .buttonDown }, "the press comes to the view's owner")
  check(ath_load64(page.base) == mark && rest() == 0, "the token shows its mark, and nothing of the input")

  // Copied, it is still one view: the first to show it keeps it.
  if let second = copy() { check(embedRefused(&host, second, id: 2), "a view already shown is refused to a second embedding") }
  // (Off the pointer, which is drawn at (x, y).)
  check(pixel(ns, x - 20, y - 10, is: "123456"), "and stays where it was")
  check((try? host.unembed(id: 1)) != nil, "the host lets it go")
  if let again = copy() { check((try? host.embed(again, id: 2, area: area)) != nil, "a copy of the token then embeds it") }

  // Gone: its token names nothing.
  _ = consume view
  check(waitFor(&host, seconds: 10) { if case .viewGone(2) = $0 { true } else { false } }, "the host hears that the view has gone")
  if let stale = copy() { check(embedRefused(&host, stale, id: 3), "the token of a view that has gone is refused") }
  _ = consume host
}
