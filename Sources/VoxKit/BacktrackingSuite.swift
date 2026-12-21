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

    /// Phrase matching ignores case, punctuation, "$", "," inside numbers,
    /// ":00" and list numbering, so "$5,400" matches "5400", "9:00" matches
    /// "9" and "1. Milk" matches "milk".
    public static func normalize(_ text: String) -> String {
        let lowered = text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "'", with: "")
        var output = ""
        var previous: Character = " "
        let characters = Array(lowered)
        for (index, character) in characters.enumerated() {
            if character.isLetter || character.isNumber {
                output.append(character)
            } else if character == ",", previous.isNumber, index + 1 < characters.count, characters[index + 1].isNumber {
                continue  // 5,400 → 5400
            } else if character == ":" || character == ".", previous.isNumber,
                index + 1 < characters.count, characters[index + 1].isNumber
            {
                output.append(character)  // 6:30, 2.1
            } else if output.last != " " {
                output.append(" ")
            }
            previous = character
        }
        // "9:00" matches "9": a model may add the minutes.
        let minutes = output.replacingOccurrences(of: #"(\d):00(?!\d)"#, with: "$1", options: .regularExpression)
        return " " + minutes.trimmingCharacters(in: .whitespaces) + " "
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
          drop: ["against staging no"], keep: ["run the migration against the local database first", "staging tomorrow"]),
        c("coding-4", "coding",
          "set the timeout to thirty seconds, actually make it sixty, in config dot json under the llm section",
          "Set the timeout to 60 seconds in config.json under the llm section.",
          drop: ["thirty", "30 seconds"], keep: ["set the timeout to", "60|sixty", "config.json|config json", "llm section"]),
        c("coding-5", "coding",
          "um open the file src slash app dot swift, I mean app state dot swift, and look at the save function",
          "Open the file src/AppState.swift and look at the save function.",
          drop: ["src app swift|app dot swift"], keep: ["appstate|app state", "look at the save function"]),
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
          drop: ["1850", "eighteen fifty", "the 1st", "the first"], keep: ["tell the landlord", "1950|nineteen fifty", "a month", "2nd|second", "may"]),
        c("numbers-2", "numbers",
          "schedule the dentist for Thursday the ninth, wait, Thursday is the tenth, so Thursday the tenth at four",
          "Schedule the dentist for Thursday the 10th at 4.",
          drop: ["ninth", "9th"], keep: ["schedule the dentist", "thursday", "10th|tenth", "at 4|at four"]),
        c("numbers-3", "numbers",
          "put the budget at twelve thousand, scratch that, ten thousand, and we'll revisit in March",
          "Put the budget at $10,000, and we'll revisit in March.",
          drop: ["twelve", "12000", "12 000"], keep: ["put the budget at", "10000|ten thousand|10k", "revisit in march"]),
        c("numbers-4", "numbers",
          "the meeting is at two thirty, no, three thirty, in room four oh five",
          "The meeting is at 3:30 in room 405.",
          drop: ["two thirty", "2:30"], keep: ["the meeting is at", "3:30|three thirty", "405"]),
        c("numbers-5", "numbers",
          "order twenty, actually twenty five chairs for the event on June third",
          "Order 25 chairs for the event on June 3rd.",
          drop: ["twenty actually", "order 20 chairs", "order twenty chairs"], keep: ["25|twenty five", "chairs for the event", "june 3rd|june 3|june third"]),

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
          drop: ["third tag it"], keep: ["bump the version", "changelog", "full test suite", "tag it"]),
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
          drop: ["twelfth", "12th", "boston"], keep: ["14th|fourteenth", "providence", "window seat"]),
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
          drop: ["march 1st", "march first", "five k", "5k"], keep: ["march 15th|march 15|march fifteenth", "8k|eight k|8000|8 000"]),
    ]
}
