import Testing

@testable import HostwatchCore

@Test func smoke() { #expect(HostwatchInfo.version == "0.1.0") }
