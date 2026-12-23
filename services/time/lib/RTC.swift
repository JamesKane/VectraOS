// SPDX-License-Identifier: BSD-3-Clause

// Dates of the Gregorian calendar as time since the Unix epoch, UTC, and the
// text a clock driver gives and takes them in.

public enum RTC {
  /// Days from 1970-01-01 to a proleptic Gregorian date (Howard Hinnant's
  /// days_from_civil).
  public static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
    let y = Int64(month <= 2 ? year - 1 : year)
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let mp = Int64((month + 9) % 12)
    let doy = (153 * mp + 2) / 5 + Int64(day) - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146_097 + doe - 719_468
  }

  public static func daysIn(month: Int, year: Int) -> Int {
    switch month {
    case 2: return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
    case 4, 6, 9, 11: return 30
    default: return 31
    }
  }
}

extension RTC {
  /// `2026-11-01T18:04:05Z` (the `Z` optional, a newline after it
  /// ignored) as nanoseconds since the Unix epoch, UTC: how a
  /// clock driver gives its date (`rtc`, time(4)).
  public static func unixNanoseconds(text: String) -> Int64? {
    let b = Array(text.utf8.filter { $0 != 0x0A })
    guard b.count == 19 || b.count == 20 && b[19] == UInt8(ascii: "Z") else { return nil }
    func number(_ at: Int, _ n: Int) -> Int? {
      var v = 0
      for c in b[at..<(at + n)] {
        guard c >= 0x30, c <= 0x39 else { return nil }
        v = v * 10 + Int(c - 0x30)
      }
      return v
    }
    let marks: [(Int, UInt8)] = [(4, 0x2D), (7, 0x2D), (10, UInt8(ascii: "T")), (13, 0x3A), (16, 0x3A)]
    guard marks.allSatisfy({ b[$0.0] == $0.1 }), let y = number(0, 4), let mo = number(5, 2), let d = number(8, 2),
      let h = number(11, 2), let mi = number(14, 2), let s = number(17, 2),
      y >= 1970, mo >= 1, mo <= 12, d >= 1, d <= daysIn(month: mo, year: y), h < 24, mi < 60, s < 60
    else { return nil }
    return (daysFromCivil(year: y, month: mo, day: d) * 86_400 + Int64(h * 3600 + mi * 60 + s)) * 1_000_000_000
  }

  /// `seconds` past the epoch as that text.
  public static func text(unixSeconds seconds: Int64) -> String {
    // The inverse of `daysFromCivil` (Hinnant's civil_from_days).
    let days = seconds >= 0 ? seconds / 86_400 : (seconds - 86_399) / 86_400, rest = seconds - days * 86_400
    let z = days + 719_468, era = (z >= 0 ? z : z - 146_096) / 146_097, doe = z - era * 146_097
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100), mp = (5 * doy + 2) / 153
    let day = doy - (153 * mp + 2) / 5 + 1, month = mp < 10 ? mp + 3 : mp - 9
    let year = yoe + era * 400 + (month <= 2 ? 1 : 0)
    var out: [UInt8] = []
    func put(_ v: Int64, _ digits: Int, _ after: UInt8) {
      var scale: Int64 = 1
      for _ in 1..<digits { scale *= 10 }
      while scale > 0 {
        out.append(0x30 + UInt8(v / scale % 10))
        scale /= 10
      }
      out.append(after)
    }
    put(year, 4, 0x2D)
    put(month, 2, 0x2D)
    put(day, 2, UInt8(ascii: "T"))
    put(rest / 3600, 2, 0x3A)
    put(rest / 60 % 60, 2, 0x3A)
    put(rest % 60, 2, UInt8(ascii: "Z"))
    return String(decoding: out, as: UTF8.self)
  }
}
