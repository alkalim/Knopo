import Foundation
import KnopoCore

/// Only a time expression in the user's question may restrict retrieval.
struct AskJournalWindow {
    let question: String
    let range: ClosedRange<JournalDate>

    static func parse(
        _ input: String, now: Date = Date(), calendar: Calendar = .current
    ) -> Self? {
        let pattern = #/
            (?i)\b (?:(?<qualifier>in|over|during|from|for|within|since|before|after|until)\s+)? (?:the\s+)?
            (?:
                (?<day>today|yesterday)
              | (?:this\s+(?=past\b))? (?<period>last|past|previous|this)\s+
                (?:(?<number>[0-9]+|[a-z]+)\s+)? (?<unit>day|week|month|year)s?
            ) (?:['’]s)? \b
            /#
        let matches = input.matches(of: pattern)
        guard matches.count == 1, let match = matches.first else { return nil }
        let qualifier = match.qualifier?.lowercased()
        guard qualifier != "before", qualifier != "after", qualifier != "until" else { return nil }
        var endOfPeriod = match.range.upperBound
        if let join = input[endOfPeriod...].prefixMatch(of: #/(?i)\s+of\b/#) {
            // A rolling period can qualify a subject. The last day of a trip
            // has no reliable calendar date.
            guard match.period?.lowercased() == "past" else { return nil }
            endOfPeriod = join.range.upperBound
        }
        let today = calendar.startOfDay(for: now)
        let start: Date
        let end: Date
        if let day = match.day {
            guard let date = calendar.date(byAdding: .day, value: day.lowercased() == "today" ? 0 : -1,
                                           to: today) else { return nil }
            start = date
            end = date
        } else {
            guard let period = match.period?.lowercased(), let unit = match.unit?.lowercased() else { return nil }
            let component: Calendar.Component
            switch unit {
            case "day": component = .day
            case "week": component = .weekOfYear
            case "month": component = .month
            case "year": component = .year
            default: return nil
            }

            if match.number != nil || period == "past" {
                // A rolling week covers seven journal days including today.
                guard period != "this", let n = amount(match.number), (1...999).contains(n) else { return nil }
                let offset = component == .day || component == .weekOfYear ? 1 : 0
                guard let earlier = calendar.date(byAdding: component, value: -n, to: today),
                      let first = calendar.date(byAdding: .day, value: offset, to: earlier) else { return nil }
                start = first
                end = today
            } else {
                guard let current = calendar.dateInterval(of: component, for: today) else { return nil }
                if period == "this" {
                    start = current.start
                    end = today
                } else {
                    guard let prior = calendar.date(byAdding: component, value: -1, to: current.start),
                          let last = calendar.date(byAdding: .day, value: -1, to: current.start) else { return nil }
                    start = prior
                    end = last
                }
            }
        }
        let padding = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ","))
        let before = input[..<match.range.lowerBound].trimmingCharacters(in: padding)
        let after = input[endOfPeriod...].trimmingCharacters(in: padding)
        let space = !before.isEmpty && after.first?.isPunctuation == false ? " " : ""
        let first = JournalDate(date: start, calendar: calendar)
        let last = JournalDate(date: qualifier == "since" ? today : end, calendar: calendar)
        return Self(question: before + space + after, range: first...last)
    }

    private static func amount(_ token: Substring?) -> Int? {
        guard let token else { return 1 }
        if let value = Int(token) { return value }
        let words = NumberFormatter()
        words.locale = Locale(identifier: "en_US")
        words.numberStyle = .spellOut
        return words.number(from: token.lowercased())?.intValue
    }
}
