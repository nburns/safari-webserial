import Testing
@testable import SerialCore

@Test func versionIsSet() {
    #expect(SerialCore.version == "0.1.0")
}
