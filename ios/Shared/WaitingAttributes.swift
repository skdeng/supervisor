import ActivityKit
import Foundation

/// The Live Activity that says ProVisor has something waiting.
///
/// Its content arrives in a push Apple can read and shows on the Lock Screen, so it is three
/// plain values and no text: every word on screen comes from this app's bundle. The type's
/// name and the state's keys are the push payload's `attributes-type` and `content-state`,
/// which the relay writes by name.
///
/// The relay writes those pushes and is not trusted with more. It can start the activity or
/// change its counts at will, and whoever held its push key could also send this app an alert
/// with words of their choosing. What no push can do is change what the app or this activity
/// renders, read anything, or decide anything.
struct WaitingAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// Proposals awaiting a decision.
        var ideas: Int
        /// Sites waiting on a sign-in at the Mac.
        var signIns: Int
        /// The Mac has stopped checking in, so the counts are as of when it last did.
        var macAsleep: Bool

        init(ideas: Int, signIns: Int, macAsleep: Bool) {
            self.ideas = ideas
            self.signIns = signIns
            self.macAsleep = macAsleep
        }

        /// A key the push leaves out reads as nothing waiting. The system drops an update
        /// whose state fails to decode, with no error anywhere, so a missing key must not be
        /// a failure.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            ideas = try container.decodeIfPresent(Int.self, forKey: .ideas) ?? 0
            signIns = try container.decodeIfPresent(Int.self, forKey: .signIns) ?? 0
            macAsleep = try container.decodeIfPresent(Bool.self, forKey: .macAsleep) ?? false
        }
    }
}

/// The words the activity shows for a state.
enum WaitingWords {
    /// The largest count shown as itself; a larger one shows as this with a plus sign.
    static let countCeiling = 99

    static func count(_ value: Int) -> String {
        value > countCeiling ? "\(countCeiling)+" : String(max(0, value))
    }

    /// The number the compact and minimal presentations carry: ideas, or sign-ins when no
    /// idea waits.
    static func leadingCount(_ state: WaitingAttributes.ContentState) -> String {
        count(state.ideas > 0 ? state.ideas : state.signIns)
    }

    static func headline(_ state: WaitingAttributes.ContentState) -> String {
        if state.ideas > 0 {
            return state.ideas == 1 ? "1 idea waiting" : "\(count(state.ideas)) ideas waiting"
        }
        if state.signIns > 0 {
            return state.signIns == 1 ? "1 sign-in needed" : "\(count(state.signIns)) sign-ins needed"
        }
        return "Nothing waiting"
    }

    /// The second line, when there is more to say than the headline does.
    static func detail(_ state: WaitingAttributes.ContentState) -> String? {
        if state.macAsleep { return "Your Mac is asleep" }
        guard state.ideas > 0, state.signIns > 0 else { return nil }
        return state.signIns == 1 ? "1 sign-in needed at your Mac" : "\(count(state.signIns)) sign-ins needed at your Mac"
    }
}
