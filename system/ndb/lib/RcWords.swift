// SPDX-License-Identifier: BSD-3-Clause

// rc's quoting, which the trusted prompt speaks in both directions (a question and its reply): a word is split
// at blanks (space, tab, CR, LF); a quote starts a quoted run, in which blanks are the word's own and two quotes
// are one. Unlike an ndb value, any byte can be written in it, so a value holding `"` or `#` comes back as it
// went. (Directives has the same split for manifests; it isn't linked into every program that holds a prompt.)

/// A value as a word: quoted if it has blanks or quotes, or is empty.
public func rcQuoted(_ v: String) -> String {
  let special = v.utf8.isEmpty || v.utf8.contains { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D || $0 == 0x27 }
  guard special else { return v }
  var out: [UInt8] = [0x27]
  for c in v.utf8 {
    out.append(c)
    if c == 0x27 { out.append(c) }
  }
  out.append(0x27)
  return String(decoding: out, as: UTF8.self)
}

/// `name=value` as one word: the value quoted if it needs it, the whole word if the name does (a name never
/// holds `=`).
public func rcPair(_ name: String, _ value: String) -> String {
  let n = rcQuoted(name)
  return n.utf8.elementsEqual(name.utf8) ? name + "=" + rcQuoted(value) : rcQuoted(name + "=" + value)
}

/// The words of `bytes` as rc reads them; nil if a quote is left open.
public func rcWords(_ bytes: [UInt8]) -> [String]? {
  var out: [String] = [], word: [UInt8] = []
  var inWord = false, quoting = false
  var i = 0
  while i < bytes.count {
    let c = bytes[i]
    if quoting {
      if c == 0x27 {
        if i + 1 < bytes.count && bytes[i + 1] == 0x27 {
          word.append(c)
          i += 1
        } else {
          quoting = false
        }
      } else {
        word.append(c)
      }
    } else if c == 0x27 {
      quoting = true
      inWord = true
    } else if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D {
      if inWord { out.append(String(decoding: word, as: UTF8.self)) }
      word = []
      inWord = false
    } else {
      word.append(c)
      inWord = true
    }
    i += 1
  }
  if quoting { return nil }
  if inWord { out.append(String(decoding: word, as: UTF8.self)) }
  return out
}

/// `bytes`' words as `attr=value` pairs, split at the first `=` of the unquoted word (a word with none is an
/// attribute alone): what a prompt's question and its reply are made of. nil if a quote is left open.
public func rcPairs(_ bytes: [UInt8]) -> [NdbPair]? {
  guard let words = rcWords(bytes) else { return nil }
  return words.map { w in
    let b = Array(w.utf8)
    guard let eq = b.firstIndex(of: 0x3D), eq > 0 else { return NdbPair(w, "") }
    return NdbPair(String(decoding: b[..<eq], as: UTF8.self), String(decoding: b[(eq + 1)...], as: UTF8.self))
  }
}
