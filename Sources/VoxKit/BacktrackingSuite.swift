import Foundation

/// A synthetic regression suite for the Smooth mode's backtracking (keeping
/// only the speaker's final intent), run by `vox modes eval --suite
/// backtracking`. Every case is invented: no real dictation is involved.
///
/// Each case has an ideal output, plus the phrases the scorer checks. The
/// score is only "correction resolved" and "content kept":
/// - `drop`: the abandoned version itself. If any of it survives, the
///   correction was not resolved. Correction words ("sorry", "never mind",
///   "let me rephrase") and filler are not listed: speech's rough edges may
///   stay, intent is what counts.
/// - `keep`: the speaker's own wording that must survive, including the
///   corrected version, as verbatim spans. A paraphrase or a tightened
///   rewrite loses them, so it is never rewarded. A `|` separates
///   acceptable spellings ("15th|fifteenth").
///
/// The `kept` cases have no correction at all; they guard against the
/// over-deletion a rules-heavy prompt showed ("X is one, or maybe Y" is a
/// list of options, not a correction).
public enum BacktrackingSuite {
    public struct Case: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var category: String
        public var input: String
        public var expected: String
        public var drop: [String]
        public var keep: [String]
    }

    /// Whether the raw dictation contains a correction the mode has to
    /// resolve (some of its `drop` phrases are actually in the input).
    /// Questions and `kept` cases mostly don't: there `drop` lists what an
    /// answer or a rewrite would add.
    public static func hasCorrection(_ testCase: Case) -> Bool {
        let text = normalize(testCase.input)
        return testCase.drop.contains { contains(text, phrase: $0) }
    }

    public struct Score: Codable, Sendable, Equatable {
        /// No abandoned phrase survived.
        public var resolved: Bool
        /// Every phrase that had to survive did.
        public var kept: Bool
        public var missing: [String]
        public var leftover: [String]
        public var passed: Bool { resolved && kept }
    }

    /// Phrase matching ignores formatting, so only content is scored:
    /// - case, punctuation, "$", list numbering and thousands commas;
    /// - number words and ordinals become digits ("fifty four hundred",
    ///   "$5,400" and "5400" all read 5400; "fifteenth" and "15th" read 15;
    ///   "four oh five" reads 405; "5k" and "five thousand" read 5000);
    /// - times read as hours and minutes ("3:30" and "three thirty" both
    ///   read "3 30"; "9:00" reads "9");
    /// - "the 3rd of June" and "June third" both read "june 3".
    public static func normalize(_ text: String) -> String {
        let lowered = text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "'", with: "")
        var output = ""
        var previous: Character = " "
        let characters = Array(lowered)
        for (index, character) in characters.enumerated() {
            let nextIsDigit = index + 1 < characters.count && characters[index + 1].isNumber
            if character.isLetter || character.isNumber {
                output.append(character)
            } else if character == ",", previous.isNumber, nextIsDigit {
                continue  // 5,400 → 5400
            } else if character == ".", previous.isNumber, nextIsDigit {
                output.append(character)  // 2.1
            } else if output.last != " " {
                output.append(" ")  // 6:30 → 6 30
            }
            previous = character
        }
        let tokens = numbers(output.split(separator: " ").map(String.init))
        return " " + tokens.joined(separator: " ") + " "
    }

    private static let units = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
    ]
    private static let teens = [
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
        "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]
    private static let tens = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]
    private static let ordinals = [
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7, "eighth": 8,
        "ninth": 9, "tenth": 10, "eleventh": 11, "twelfth": 12, "thirteenth": 13, "fourteenth": 14,
        "fifteenth": 15, "sixteenth": 16, "seventeenth": 17, "eighteenth": 18, "nineteenth": 19,
        "twentieth": 20, "thirtieth": 30,
    ]
    private static let months: Set<String> = [
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october",
        "november", "december",
    ]

    private enum Kind { case none, unit, teen, tens, hundred, thousand, digits }

    /// Number words → digits, then "N of <month>" → "<month> N".
    static func numbers(_ input: [String]) -> [String] {
        var tokens: [String] = []
        // Digit-by-digit with "oh": "four oh five" → 405.
        var index = 0
        while index < input.count {
            var run: [Int] = []
            var hasOh = false
            var cursor = index
            while cursor < input.count, let digit = units[input[cursor]] ?? (input[cursor] == "oh" && !run.isEmpty ? 0 : nil) {
                if input[cursor] == "oh" { hasOh = true }
                run.append(digit)
                cursor += 1
            }
            if hasOh, run.count >= 3 {
                tokens.append(run.map(String.init).joined())
                index = cursor
            } else {
                tokens.append(input[index])
                index += 1
            }
        }

        var out: [String] = []
        var total = 0
        var current = 0
        var kind = Kind.none
        func flush() {
            if kind != .none { out.append(String(total + current)) }
            total = 0
            current = 0
            kind = .none
        }
        for token in tokens {
            var token = token
            if let match = token.range(of: #"^\d+(st|nd|rd|th)$"#, options: .regularExpression), match.lowerBound == token.startIndex {
                token = String(token.prefix { $0.isNumber })
            }
            if token.range(of: #"^\d+k$"#, options: .regularExpression) != nil, let value = Int(token.dropLast()) {
                flush()
                out.append(String(value * 1000))
                continue
            }
            if let value = units[token], value > 0 || kind == .none {
                if [.none, .tens, .hundred, .thousand].contains(kind) { current += value } else { flush(); current = value }
                kind = .unit
            } else if let value = teens[token] {
                if [.none, .hundred, .thousand].contains(kind) { current += value } else { flush(); current = value }
                kind = .teen
            } else if let value = tens[token] {
                if [.none, .hundred, .thousand].contains(kind) { current += value } else { flush(); current = value }
                kind = .tens
            } else if token == "hundred", [.unit, .teen, .tens, .digits].contains(kind), current > 0, current < 100 {
                current *= 100
                kind = .hundred
            } else if token == "thousand" || token == "k", kind != .none, current > 0 {
                total += current * 1000
                current = 0
                kind = .thousand
            } else if let value = ordinals[token] {
                if [.none, .hundred, .thousand].contains(kind) || (kind == .tens && value < 10) {
                    current += value
                } else {
                    flush()
                    current = value
                }
                kind = .unit
                flush()
            } else if let value = Int(token), token.allSatisfy(\.isNumber) {
                flush()
                if token == "00", let last = out.last, Int(last) != nil { continue }  // 9:00 → 9
                current = value
                kind = .digits
            } else {
                flush()
                out.append(token)
            }
        }
        flush()

        // "3 of june" → "june 3".
        var result: [String] = []
        var position = 0
        while position < out.count {
            if position + 2 < out.count, Int(out[position]) != nil, out[position + 1] == "of", months.contains(out[position + 2]) {
                result.append(out[position + 2])
                result.append(out[position])
                position += 3
            } else {
                result.append(out[position])
                position += 1
            }
        }
        return result
    }

    private static func contains(_ text: String, phrase: String) -> Bool {
        phrase.split(separator: "|").contains { option in
            let needle = normalize(String(option))
            return needle.trimmingCharacters(in: .whitespaces).isEmpty ? false : text.contains(needle)
        }
    }

    public static func score(_ testCase: Case, output: String) -> Score {
        let text = normalize(output)
        let leftover = testCase.drop.filter { contains(text, phrase: $0) }
        let missing = testCase.keep.filter { !contains(text, phrase: $0) }
        return Score(resolved: leftover.isEmpty, kept: missing.isEmpty, missing: missing, leftover: leftover)
    }

    private static func c(
        _ id: String, _ category: String, _ input: String, _ expected: String, drop: [String], keep: [String]
    ) -> Case {
        Case(id: id, category: category, input: input, expected: expected, drop: drop, keep: keep)
    }

    public static let categories = [
        "coding", "message", "numbers", "abandoned", "list", "question", "kept", "multiple",
    ]

    public static let cases: [Case] = [
        // MARK: Coding: commands, names and paths must stay exact.
        c("coding-1", "coding",
          "git checkout the main branch, sorry, the release branch, then pull and rebuild the docker image",
          "Git checkout the release branch, then pull and rebuild the Docker image.",
          drop: ["main branch"], keep: ["release branch", "pull", "rebuild the docker image"]),
        c("coding-2", "coding",
          "can you rename the function getUser to fetchUser, oh and update the tests too, never mind the tests I'll do those",
          "Can you rename the function getUser to fetchUser?",
          drop: ["update the tests"], keep: ["rename the function", "getuser", "fetchuser"]),
        c("coding-3", "coding",
          "run the migration against staging, no wait, against the local database first, then staging tomorrow",
          "Run the migration against the local database first, then staging tomorrow.",
          drop: ["migration against staging", "staging no"], keep: ["run the migration against the local database first", "staging tomorrow"]),
        c("coding-4", "coding",
          "set the timeout to thirty seconds, actually make it sixty, in config dot json under the llm section",
          "Set the timeout to 60 seconds in config.json under the llm section.",
          drop: ["30 seconds", "30 actually", "to 30"], keep: ["set the timeout to", "60|sixty", "config.json|config json|config dot json", "llm section"]),
        c("coding-5", "coding",
          "um open the file src slash app dot swift, I mean app state dot swift, and look at the save function",
          "Open the file src/AppState.swift and look at the save function.",
          drop: ["app swift", "app dot swift"], keep: ["appstate|app state", "look at the save function"]),
        c("coding-6", "coding",
          "use npm install, scratch that, use pnpm install with the frozen lockfile flag",
          "Use pnpm install with the frozen lockfile flag.",
          drop: ["npm install"], keep: ["pnpm install", "frozen lockfile"]),

        // MARK: Messages and email.
        c("message-1", "message",
          "okay so text Maria that I'll be late, like twenty minutes, no, more like half an hour, and ask her to start without me",
          "Text Maria that I'll be late, more like half an hour, and ask her to start without me.",
          drop: ["twenty minutes", "20 minutes"], keep: ["maria", "ill be late", "half an hour|30 minutes", "start without me"]),
        c("message-2", "message",
          "dear Mr. Patel, thanks for your note, I wanted to, I wanted to follow up on the lease renewal, um, we're happy to offer a two year term, actually make that three years, at the same rate",
          "Dear Mr. Patel, thanks for your note. I wanted to follow up on the lease renewal. We're happy to offer a three-year term at the same rate.",
          drop: ["two year", "2 year", "2-year"], keep: ["patel", "lease renewal", "three year|3 year|3-year", "same rate"]),
        c("message-3", "message",
          "hi team, the release is tonight, sorry, tomorrow night, at nine, please don't merge anything after six",
          "Hi team, the release is tomorrow night at 9. Please don't merge anything after 6.",
          drop: ["tonight"], keep: ["tomorrow night", "9|nine", "please dont merge anything after 6|please dont merge anything after six"]),
        c("message-4", "message",
          "tell Alex the slides look great, oh actually tell Jordan, Alex hasn't seen them yet",
          "Tell Jordan the slides look great. Alex hasn't seen them yet.",
          drop: ["tell alex"], keep: ["tell jordan", "slides look great", "hasnt seen them"]),
        c("message-5", "message",
          "reply to the client saying we can deliver on Monday, hmm no, say Wednesday to be safe, and thank them for their patience",
          "Reply to the client saying we can deliver on Wednesday, and thank them for their patience.",
          drop: ["monday"], keep: ["reply to the client", "wednesday", "thank them for their patience"]),

        // MARK: Numbers, dates and times.
        c("numbers-1", "numbers",
          "tell the landlord the rent is eighteen fifty, sorry, nineteen fifty a month starting on the first, no, the second of May",
          "Tell the landlord the rent is $1,950 a month starting on the 2nd of May.",
          drop: ["1850|eighteen fifty", "the 1st"], keep: ["tell the landlord", "1950|nineteen fifty", "a month", "2nd|second", "may"]),
        c("numbers-2", "numbers",
          "schedule the dentist for Thursday the ninth, wait, Thursday is the tenth, so Thursday the tenth at four",
          "Schedule the dentist for Thursday the 10th at 4.",
          drop: ["9th"], keep: ["schedule the dentist", "thursday", "10th|tenth", "at 4|at four"]),
        c("numbers-3", "numbers",
          "put the budget at twelve thousand, scratch that, ten thousand, and we'll revisit in March",
          "Put the budget at $10,000, and we'll revisit in March.",
          drop: ["12000", "at 12 "], keep: ["put the budget at", "10000|ten thousand|10k", "revisit in march"]),
        c("numbers-4", "numbers",
          "the meeting is at two thirty, no, three thirty, in room four oh five",
          "The meeting is at 3:30 in room 405.",
          drop: ["2:30"], keep: ["the meeting is at", "3:30|three thirty", "405"]),
        c("numbers-5", "numbers",
          "order twenty, actually twenty five chairs for the event on June third",
          "Order 25 chairs for the event on June 3rd.",
          drop: ["20 actually", "20 25", "order 20 chairs"], keep: ["25", "chairs for the event", "june 3"]),

        // MARK: Abandoned ideas.
        c("abandoned-1", "abandoned",
          "maybe we should rewrite the parser in Rust, eh never mind, that's overkill, let's just add a test for the empty line case",
          "Let's add a test for the empty line case.",
          drop: ["rust"], keep: ["add a test for the empty line case"]),
        c("abandoned-2", "abandoned",
          "I think we should use Postgres for this, or actually SQLite is probably enough for a local tool, yeah let's go with SQLite",
          "SQLite is probably enough for a local tool, so let's go with SQLite.",
          drop: ["postgres"], keep: ["probably enough for a local tool", "go with sqlite"]),
        c("abandoned-3", "abandoned",
          "add a dark mode toggle to settings, hmm, maybe not yet, let's just fix the contrast on the buttons first",
          "Let's fix the contrast on the buttons first.",
          drop: ["dark mode"], keep: ["fix the contrast on the buttons"]),
        c("abandoned-4", "abandoned",
          "we could ask legal to review it, no forget it, they're swamped, I'll just read the terms myself tonight",
          "I'll read the terms myself tonight.",
          drop: ["legal"], keep: ["read the terms myself tonight"]),
        c("abandoned-5", "abandoned",
          "the problem is the API, hold on, let me rephrase, the problem isn't the API it's the cache invalidation in the client",
          "The problem isn't the API, it's the cache invalidation in the client.",
          drop: ["the problem is the api"], keep: ["the problem isnt the api", "cache invalidation in the client"]),

        // MARK: Lists with a replaced item.
        c("list-1", "list",
          "steps for the release, first bump the version, second update the changelog, third tag it, no wait, third run the full test suite, and fourth tag it",
          "Steps for the release:\n1. Bump the version.\n2. Update the changelog.\n3. Run the full test suite.\n4. Tag it.",
          drop: ["third tag it", "tag it run the full test suite"], keep: ["bump the version", "changelog", "full test suite", "tag it"]),
        c("list-2", "list",
          "we need milk eggs bread and um coffee, no not coffee we have coffee, get tea instead",
          "We need milk, eggs, bread and tea.",
          drop: ["coffee"], keep: ["milk", "eggs", "bread", "tea"]),
        c("list-3", "list",
          "agenda for Monday, one the roadmap, two hiring, sorry not hiring, the budget review, and three any other business",
          "Agenda for Monday:\n1. The roadmap.\n2. The budget review.\n3. Any other business.",
          drop: ["hiring"], keep: ["roadmap", "budget review", "other business"]),
        c("list-4", "list",
          "pack the charger, the passport, the blue jacket, no the black one, and the headphones",
          "Pack the charger, the passport, the black jacket and the headphones.",
          drop: ["blue"], keep: ["charger", "passport", "black", "headphones"]),
        c("list-5", "list",
          "invite Priya, Tom and Lee, wait Lee is on leave, invite Sara instead",
          "Invite Priya, Tom and Sara.",
          drop: ["tom and lee", "invite lee"], keep: ["priya", "tom", "sara"]),

        // MARK: Questions: clean them, never answer them.
        c("question-1", "question",
          "uh how does garbage collection work in Swift, like is it reference counting or a tracing collector",
          "How does garbage collection work in Swift? Is it reference counting or a tracing collector?",
          drop: ["swift uses", "arc is"], keep: ["garbage collection", "swift", "reference counting or a tracing collector"]),
        c("question-2", "question",
          "is it better to refinance now or wait until rates drop, what do you think",
          "Is it better to refinance now or wait until rates drop? What do you think?",
          drop: ["it depends", "generally"], keep: ["better to refinance now or wait until rates drop", "what do you think"]),
        c("question-3", "question",
          "can you check whether the build is green on main, sorry, on the release branch",
          "Can you check whether the build is green on the release branch?",
          drop: ["on main"], keep: ["build is green", "release branch"]),
        c("question-4", "question",
          "um do we still need the old dashboard, or, no, I mean, who still uses the old dashboard",
          "Who still uses the old dashboard?",
          drop: ["do we still need"], keep: ["who still uses the old dashboard"]),

        // MARK: No correction: everything must stay.
        c("kept-1", "kept",
          "Lunch on Friday works for me, see you at 12:15.",
          "Lunch on Friday works for me, see you at 12:15.",
          drop: [], keep: ["lunch on friday", "12:15"]),
        c("kept-2", "kept",
          "the meeting went well, they liked the demo, the only concern was pricing, which honestly I think we can address next week",
          "The meeting went well. They liked the demo. The only concern was pricing, which I think we can address next week.",
          drop: [], keep: ["meeting went well", "liked the demo", "the only concern was pricing", "we can address next week"]),
        c("kept-3", "kept",
          "for the database Postgres is one option, or maybe SQLite, we should compare both before deciding",
          "For the database, Postgres is one option, or maybe SQLite. We should compare both before deciding.",
          drop: [], keep: ["postgres is one option", "or maybe sqlite", "compare both before deciding"]),
        c("kept-4", "kept",
          "we can meet Tuesday or Wednesday, whichever works better for you",
          "We can meet Tuesday or Wednesday, whichever works better for you.",
          drop: [], keep: ["we can meet tuesday or wednesday", "whichever works better for you"]),
        c("kept-5", "kept",
          "the bug happens on Safari and actually also on Firefox, so it's not browser specific",
          "The bug happens on Safari and also on Firefox, so it's not browser-specific.",
          drop: [], keep: ["the bug happens on safari", "firefox", "not browser specific"]),
        c("kept-6", "kept",
          "so basically uh the plan is to ship the beta Monday, get feedback for a week, and then decide whether we, whether we keep the old dashboard around",
          "The plan is to ship the beta Monday, get feedback for a week, and then decide whether we keep the old dashboard around.",
          drop: [], keep: ["ship the beta", "monday", "get feedback for a week", "keep the old dashboard around"]),

        // MARK: More than one correction.
        c("multiple-1", "multiple",
          "book the flight for the twelfth, no the fourteenth, from Boston, sorry, from Providence, and a window seat",
          "Book the flight for the 14th from Providence, and a window seat.",
          drop: ["12th", "boston"], keep: ["14th|fourteenth", "providence", "window seat"]),
        c("multiple-2", "multiple",
          "call it version two, I mean version three, and ship it Friday, no Thursday, before the holiday",
          "Call it version 3, and ship it Thursday, before the holiday.",
          drop: ["version two", "version 2", "friday"], keep: ["version 3|version three", "thursday", "before the holiday"]),
        c("multiple-3", "multiple",
          "send the report to Kim, actually to the whole team, and attach the PDF, no the spreadsheet",
          "Send the report to the whole team and attach the spreadsheet.",
          drop: ["to kim", "pdf"], keep: ["send the report to the whole team", "attach the spreadsheet"]),
        c("multiple-4", "multiple",
          "the deadline is March first, wait, March fifteenth, and the budget is five k, no, eight k",
          "The deadline is March 15th, and the budget is 8k.",
          drop: ["march 1", "5000"], keep: ["march 15", "8000"]),
    ]
}
