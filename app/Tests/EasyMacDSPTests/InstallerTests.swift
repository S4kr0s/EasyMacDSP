import Foundation
import Testing

/// The .pkg's choices: the app is required, the virtual devices are optional (shown, selected, can be unticked).
@Suite struct InstallerTests {
    @Test func virtualDevicesAreAnOptionalChoice() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Installer/distribution.xml")
        let xml = try XMLDocument(contentsOf: file)
        func one(_ path: String) throws -> XMLElement { try #require(try xml.nodes(forXPath: path).first as? XMLElement) }
        #expect(try one("//options").attribute(forName: "customize")?.stringValue == "always")
        let app = try one("//choice[@id='app']")
        #expect(app.attribute(forName: "enabled")?.stringValue == "false" && app.attribute(forName: "selected")?.stringValue == "true")
        let devices = try one("//choice[@id='virtual-devices']")
        for locked in ["enabled", "selected", "visible"] { #expect(devices.attribute(forName: locked) == nil, "\(locked) pins the choice") }
        #expect(devices.attribute(forName: "start_enabled")?.stringValue != "false")
        #expect(devices.attribute(forName: "start_visible")?.stringValue != "false")
        #expect(try xml.nodes(forXPath: "//choices-outline/line/@choice").compactMap(\.stringValue) == ["app", "virtual-devices"])
        // Installer reads the macOS minimum only inside volume-check (where productbuild --synthesize puts it).
        #expect(try one("/installer-gui-script/volume-check/allowed-os-versions/os-version").attribute(forName: "min") != nil)
        #expect(try xml.nodes(forXPath: "/installer-gui-script/allowed-os-versions").isEmpty)
        #expect(try one("//choice[@id='virtual-devices']/pkg-ref").attribute(forName: "id")?.stringValue == "de.sakros.EasyMacDSP.UR44Virtual")
    }
}
