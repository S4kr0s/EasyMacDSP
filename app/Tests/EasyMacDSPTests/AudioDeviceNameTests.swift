import Testing
@testable import EasyMacDSP

@Suite struct AudioDeviceNameTests {
    @Test func onlyTheUR44ItselfMatches() {
        #expect(CA.isUR44Audio("Steinberg UR44"))
        #expect(CA.isUR44Audio("UR44"))
        #expect(!CA.isUR44Audio("Steinberg UR44C"), "another interface must not take over the routes")
        #expect(!CA.isUR44Audio("UR44 Stream Mix"))
        #expect(!CA.isUR44Audio("UR44 Chat Mix"))
        #expect(!CA.isUR44Audio("Steinberg UR22mkII"))
    }
}
