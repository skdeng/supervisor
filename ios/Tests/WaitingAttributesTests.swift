import Foundation
import Testing

@testable import SuperVisor

@Suite struct WaitingContentStateTests {
    private func decode(_ json: String) throws -> WaitingAttributes.ContentState {
        try JSONDecoder().decode(WaitingAttributes.ContentState.self, from: Data(json.utf8))
    }

    @Test func theStateThePushCarriesDecodesByTheRelaysKeyNames() throws {
        let state = try decode(#"{"ideas":2,"signIns":1,"macAsleep":true}"#)
        #expect(state == .init(ideas: 2, signIns: 1, macAsleep: true))
    }

    @Test func aKeyThePushLeavesOutReadsAsNothingWaiting() throws {
        #expect(try decode(#"{"ideas":3}"#) == .init(ideas: 3, signIns: 0, macAsleep: false))
        #expect(try decode("{}") == .init(ideas: 0, signIns: 0, macAsleep: false))
    }

    @Test func aKeyThisVersionDoesNotKnowIsIgnored() throws {
        #expect(try decode(#"{"ideas":1,"signIns":0,"macAsleep":false,"note":"words"}"#).ideas == 1)
    }
}

@Suite struct WaitingWordsTests {
    private func state(_ ideas: Int, _ signIns: Int = 0, asleep: Bool = false) -> WaitingAttributes.ContentState {
        .init(ideas: ideas, signIns: signIns, macAsleep: asleep)
    }

    @Test func theHeadlineCountsIdeasFirst() {
        #expect(WaitingWords.headline(state(1)) == "1 idea waiting")
        #expect(WaitingWords.headline(state(4, 2)) == "4 ideas waiting")
        #expect(WaitingWords.headline(state(0, 1)) == "1 sign-in needed")
        #expect(WaitingWords.headline(state(0, 3)) == "3 sign-ins needed")
        #expect(WaitingWords.headline(state(0)) == "Nothing waiting")
    }

    @Test func theSecondLineSaysWhatTheHeadlineDoesNot() {
        #expect(WaitingWords.detail(state(2, 1)) == "1 sign-in needed at your Mac")
        #expect(WaitingWords.detail(state(2)) == nil)
        #expect(WaitingWords.detail(state(0, 2)) == nil)
        #expect(WaitingWords.detail(state(2, 1, asleep: true)) == "Your Mac is asleep")
    }

    @Test func aCountOutsideWhatFitsIsShownAsItsBound() {
        #expect(WaitingWords.count(250) == "99+")
        #expect(WaitingWords.count(-4) == "0")
        #expect(WaitingWords.leadingCount(state(0, 7)) == "7")
        #expect(WaitingWords.headline(state(5000)) == "99+ ideas waiting")
    }
}
