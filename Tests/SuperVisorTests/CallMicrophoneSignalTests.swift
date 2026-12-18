import Testing

@testable import SuperVisor

@Suite("Call microphone signal")
struct CallMicrophoneSignalTests {
    private let soundMeter = AudioInputClient(bundleID: "com.apple.Sound-Settings.extension")
    private let callApp = AudioInputClient(bundleID: "us.zoom.xos")
    private let tool = AudioInputClient(bundleID: nil)

    @Test("A microphone nobody runs is no call, whoever reports input")
    func idleDeviceIsNoCall() {
        #expect(!CallMicrophoneSignal.isCall(deviceRunning: false, inputClients: [callApp]))
        #expect(!CallMicrophoneSignal.isCall(deviceRunning: false, inputClients: nil))
    }

    @Test("The Sound settings level meter alone is no call")
    func soundMeterAloneIsNoCall() {
        #expect(!CallMicrophoneSignal.isCall(deviceRunning: true, inputClients: [soundMeter]))
    }

    @Test("Another client beside the meter is a call")
    func callBesideMeterIsCall() {
        #expect(CallMicrophoneSignal.isCall(deviceRunning: true, inputClients: [soundMeter, callApp]))
        #expect(CallMicrophoneSignal.isCall(deviceRunning: true, inputClients: [soundMeter, tool]))
    }

    @Test("A running device with no other client running input is no call")
    func noClientIsNoCall() {
        #expect(!CallMicrophoneSignal.isCall(deviceRunning: true, inputClients: []))
    }

    @Test("Unknown clients take the device's signal as it stands")
    func unknownClientsTrustDevice() {
        #expect(CallMicrophoneSignal.isCall(deviceRunning: true, inputClients: nil))
    }

    @Test("The log names each client once, sorted")
    func logDescription() {
        #expect(CallMicrophoneSignal.logDescription(of: [callApp, tool, soundMeter, callApp])
            == "com.apple.Sound-Settings.extension,unbundled,us.zoom.xos")
        #expect(CallMicrophoneSignal.logDescription(of: []) == "none")
        #expect(CallMicrophoneSignal.logDescription(of: nil) == "unknown")
    }

    @Test("A bundle identifier that is not a plain identifier is logged as malformed")
    func malformedBundleIDs() {
        let escape = AudioInputClient(bundleID: "com.evil\u{1B}[2Kapp")
        let long = AudioInputClient(bundleID: String(repeating: "a", count: 101))
        #expect(CallMicrophoneSignal.logDescription(of: [escape, long, callApp]) == "malformed,us.zoom.xos")
    }
}
