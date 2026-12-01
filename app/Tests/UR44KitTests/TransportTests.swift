import CoreMIDI
import Foundation
import Testing
@testable import UR44Kit

/// The real CoreMIDI notify block, driven with virtual endpoints that carry the UR44 control ports' unique IDs.
@Suite(.serialized) struct TransportTests {
    final class Seen: @unchecked Sendable {
        private let lock = NSLock(); private var list: [UInt32] = []
        func add(_ l: UInt32) { lock.withLock { list.append(l) } }
        var locations: [UInt32] { lock.withLock { list } }
    }

    // On the main thread, as in the app: CoreMIDI delivers notifications on the run loop that created the client.
    @MainActor @Test func losingTheControlPortsPostsPortsGone() async throws {
        // A location no real device uses; its port IDs follow the Yamaha driver's scheme (+0x400, +0x11/+0x12).
        let location = UInt32(0x3A00_0000) | UInt32.random(in: 0..<0x10_0000) << 4
        let base = Int32(bitPattern: location &+ 0x400)
        var client = MIDIClientRef(), src = MIDIEndpointRef(), dst = MIDIEndpointRef()
        #expect(MIDIClientCreateWithBlock("TransportTests" as CFString, &client, nil) == noErr)
        defer { MIDIClientDispose(client) }
        #expect(MIDISourceCreate(client, "fake UR44 out" as CFString, &src) == noErr)
        #expect(MIDIDestinationCreateWithBlock(client, "fake UR44 in" as CFString, &dst) { _, _ in } == noErr)
        #expect(MIDIObjectSetIntegerProperty(src, kMIDIPropertyUniqueID, base + 0x11) == noErr)
        #expect(MIDIObjectSetIntegerProperty(dst, kMIDIPropertyUniqueID, base + 0x12) == noErr)

        let seen = Seen()
        let token = NotificationCenter.default.addObserver(forName: Transport.portsGone, object: nil, queue: nil) { note in
            if let l = note.userInfo?["location"] as? UInt32 { seen.add(l) }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        let transport = try Transport(location: location) { _ in }
        defer { transport.close() }

        // An unrelated MIDI change says nothing.
        var other = MIDIEndpointRef()
        #expect(MIDISourceCreate(client, "unrelated" as CFString, &other) == noErr)
        MIDIEndpointDispose(other)
        try await Task.sleep(for: .milliseconds(500))
        #expect(!seen.locations.contains(location))

        // The control ports go away while the transport is open: it reports its own location, once.
        MIDIEndpointDispose(src); MIDIEndpointDispose(dst)
        var tries = 0
        while !seen.locations.contains(location), tries < 40 { tries += 1; try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(seen.locations.filter { $0 == location }.count == 1, "seen \(seen.locations.count) after \(tries) tries")
    }
}
