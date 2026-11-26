import XCTest
import VoiceHubControl
@testable import VoiceCore

/// Recognized lists read without writes; unrecognized lists fail closed.
extension SpeechServerPersistenceTests {
    static let boundID = ServerAddressSetTests.serverID

    /// The list this build writes for a bound server with two learned
    /// addresses, a remembered path and its key name, plus a damaged entry.
    static var addressSetList: Data {
        let entries = [
            #"{"id":"first","name":"","reported_name":"speech-box","host":"100.101.102.103","port":18788,"#
                + #""server_id":"\#(boundID)","key_name":"macbook","addresses":["#
                + #"{"host":"100.101.102.103","network":"tailscale","source":"typed"},"#
                + #"{"host":"192.0.2.10","network":"lan","source":"server"},"#
                + #"{"host":"100.101.102.103","network":"tailscale","source":"server","dns_name":"speech-box.example.ts.net"}],"#
                + #""last_path":[{"fingerprint":"en0|198.51.100.0/24","host":"192.0.2.10"}]}"#,
            #"{"id":"damaged","name":"","host":"speech-box.local","port":8788}"#,
            #"{"id":"older","name":"Old","host":"100.64.0.9","port":8788}"#,
        ]
        return Data(("[" + entries.joined(separator: ",") + "]").utf8)
    }

    /// Shapes of `speech.servers` that are neither the earlier list nor this
    /// build's: each is unknown and fails closed.
    static let unknownAddressSetLists: [(name: String, value: Any)] = [
        ("a versioned object holding this build's entries",
         Data(#"{"version":2,"servers":[{"id":"a","name":"","host":"192.0.2.7","port":8788}]}"#.utf8)),
        ("an entry with a key this build does not know (a later or unreleased build)",
         Data(#"[{"id":"a","name":"","host":"192.0.2.7","port":8788,"schema":3}]"#.utf8)),
        ("an entry missing its name",
         Data(#"[{"id":"a","host":"192.0.2.7","port":8788}]"#.utf8)),
        ("an address on an unknown network",
         Data(#"[{"id":"a","name":"","host":"192.0.2.7","port":8788,"addresses":[{"host":"192.0.2.7","network":"wan","source":"typed"}]}]"#.utf8)),
        ("an address from an unknown source",
         Data(#"[{"id":"a","name":"","host":"192.0.2.7","port":8788,"addresses":[{"host":"192.0.2.7","network":"lan","source":"guessed"}]}]"#.utf8)),
        ("an address with a key this build does not know",
         Data(#"[{"id":"a","name":"","host":"192.0.2.7","port":8788,"addresses":[{"host":"192.0.2.7","network":"lan","source":"typed","open":true}]}]"#.utf8)),
        ("a null server ID", Data(#"[{"id":"a","name":"","host":"192.0.2.7","port":8788,"server_id":null}]"#.utf8)),
        ("addresses of another type", Data(#"[{"id":"a","name":"","host":"192.0.2.7","port":8788,"addresses":"192.0.2.7"}]"#.utf8)),
        ("a path with a key this build does not know",
         Data(#"[{"id":"a","name":"","host":"192.0.2.7","port":8788,"last_path":[{"fingerprint":"en0|x","host":"192.0.2.7","at":1}]}]"#.utf8)),
        ("a port that is not a whole number", Data(#"[{"id":"a","name":"","host":"192.0.2.7","port":8788.5}]"#.utf8)),
        ("an entry that is not an object", Data(#"["192.0.2.7"]"#.utf8)),
        ("more entries than this build saves",
         Data(("[" + (0...SpeechServerSettings.maximumServers).map { #"{"id":"s\#($0)","name":"","host":"","port":8788}"# }
            .joined(separator: ",") + "]").utf8)),
        ("nesting past the decoder limit", Data((String(repeating: "[", count: 80) + String(repeating: "]", count: 80)).utf8)),
        ("truncated bytes of this build's list", Data(addressSetList.prefix(120))),
    ]

    // MARK: Recognised lists are read with no write

    func testReadingAnAlreadyRecognisedListMakesNoWrites() throws {
        try inPersistenceChild {
            let earlier = try JSONEncoder().encode([SpeechServer(id: "first", host: Self.host, port: Self.port),
                                                    Self.unrelated])
            for (name, list) in [("the earlier list", earlier), ("this build's list", Self.addressSetList)] {
                let disk = Disk()
                disk.setValue("servers", SpeechServerSettingsStore.locationKey)
                disk.setValue(list, SpeechServerSettingsStore.serversKey)
                disk.setItem("vhk_aaaaaaaa_first", "server-first")
                let before = savedState(disk)
                var first: SpeechServerSettings?
                for run in ["first launch", "second launch"] {
                    let launch = Launch(disk)
                    let (app, settings) = readApp(launch)
                    XCTAssertEqual(launch.log, [], "\(name), \(run)")
                    XCTAssertEqual(savedState(disk), before, "\(name), \(run)")
                    XCTAssertFalse(app.store.savedListUnreadable, "\(name), \(run)")
                    XCTAssertEqual(settings.location, .servers, "\(name), \(run)")
                    XCTAssertEqual(try app.keys.loadKey(server: "first"), "vhk_aaaaaaaa_first", "\(name), \(run)")
                    if let first { XCTAssertEqual(settings, first, "\(name), \(run)") }
                    first = settings
                }
            }
            // This build's list as it reads.
            let disk = Disk()
            disk.setValue(Self.addressSetList, SpeechServerSettingsStore.serversKey)
            let (_, settings) = readApp(Launch(disk))
            XCTAssertEqual(settings.servers.map(\.id), ["first", "damaged", "older"])
            XCTAssertEqual(settings.servers[0].serverID, Self.boundID)
            XCTAssertEqual(settings.servers[0].keyName, "macbook")
            XCTAssertEqual(settings.servers[0].addresses.map(\.source), [.typed, .server, .server])
            XCTAssertEqual(settings.servers[0].lastPath, [ServerNetworkPath(fingerprint: "en0|198.51.100.0/24", host: "192.0.2.10")])
            XCTAssertTrue(settings.servers[1].isDamaged)
            XCTAssertNil(settings.servers[2].serverID)
            XCTAssertEqual(settings.usableServers.map(\.id), ["first", "older"])
        }
    }

    // MARK: Everything else fails closed
    func testUnknownListShapesFailClosed() throws {
        try inPersistenceChild(seconds: 60) {
            for list in Self.unknownAddressSetLists {
                for beside in Beside.allCases {
                    let disk = self.unreadableListDisk(list.value, beside: beside)
                    self.assertFailsClosed(disk, list: list.value, "\(list.name), \(beside)")
                }
            }
        }
    }

    // MARK: Reset

    func testResetReplacesAnUnknownListAndAFailedResetLeavesItByteForByte() throws {
        try inPersistenceChild(seconds: 30) {
            for list in Self.unknownAddressSetLists {
                for failure in ["refused", "lost"] {
                    let context = "\(list.name), \(failure)"
                    let disk = self.unreadableListDisk(list.value, beside: .choiceOnly)
                    let reset = Launch(disk)
                    if failure == "refused" { reset.refuse = ["set speech.servers"] } else { reset.crashBefore = 1 }
                    XCTAssertFalse(self.app(reset).store.resetUnreadableList(), context)
                    self.assertSameValue(disk.value(SpeechServerSettingsStore.serversKey), list.value,
                                         "the list byte for byte: \(context)")
                    // Still unknown at the next launches: it fails closed again.
                    self.assertFailsClosed(disk, list: list.value, "after a failed reset: \(context)")
                    // The user's Reset that takes replaces it.
                    let again = Launch(disk)
                    XCTAssertTrue(self.app(again).store.resetUnreadableList(), context)
                    XCTAssertEqual(disk.value(SpeechServerSettingsStore.serversKey) as? Data, Data("[]".utf8), context)
                }
            }
        }
    }

    // MARK: Binding is one write

    /// Bind the current entry in a single commit.
    private func bindCurrent(_ disk: Disk, _ launch: Launch) throws -> (App, Data, Result<Void, Error>) {
        let (app, settings) = readApp(launch)
        var bound = settings
        try bound.bind("first", SpeechServerAddressRulesTests.verified(Self.boundID, lan: ["192.0.2.10"], tailscale: [Self.host]))
        let previous = try XCTUnwrap(disk.value(SpeechServerSettingsStore.serversKey) as? Data)
        return (app, previous, Result { try app.store.commit(bound) })
    }

    func testABindingCommitsIDAddressesAndKeyNameInOneWrite() throws {
        try inPersistenceChild {
            let disk = try Disk.configured()
            let launch = Launch(disk)
            let (_, _, result) = try bindCurrent(disk, launch)
            XCTAssertNoThrow(try result.get())
            XCTAssertEqual(launch.log, ["set speech.engineLocation", "set speech.servers"], "the list is one write")
            let (app, settings) = readApp(Launch(disk))
            let entry = try XCTUnwrap(settings.servers.first)
            XCTAssertEqual(entry.id, "first", "the local ID stays")
            XCTAssertEqual(entry.serverID, Self.boundID)
            XCTAssertEqual(entry.keyName, "macbook")
            XCTAssertEqual(entry.addresses.map(\.host), [Self.host, "192.0.2.10", Self.host])
            XCTAssertEqual(entry.endpoint, ServerEndpoint(host: Self.host, port: Self.port))
            XCTAssertEqual(try app.keys.loadKey(server: "first"), Self.firstKey, "the same Keychain item, no second key")
            XCTAssertEqual(disk.itemNames, ["server-first"])
        }
    }

    func testAFailedBindingSaveLeavesThePreviousStateIntact() throws {
        try inPersistenceChild {
            for failure in ["refused", "lost"] {
                let disk = try Disk.configured()
                let before = savedState(disk)
                let launch = Launch(disk)
                if failure == "refused" { launch.refuse = ["set speech.servers"] } else { launch.crashBefore = 1 }
                let (_, previous, result) = try bindCurrent(disk, launch)
                XCTAssertThrowsError(try result.get(), failure) {
                    XCTAssertEqual($0 as? ServerSettingsError, .notSaved, failure)
                }
                XCTAssertEqual(disk.value(SpeechServerSettingsStore.serversKey) as? Data, previous, "byte for byte: \(failure)")
                XCTAssertEqual(savedState(disk), before, failure)
                for run in ["next launch", "the launch after"] {
                    let (_, settings) = readApp(Launch(disk))
                    XCTAssertNil(settings.servers.first?.serverID, "\(failure), \(run)")
                    XCTAssertEqual(settings.servers.first?.addresses.count, 1, "\(failure), \(run)")
                    XCTAssertNil(settings.servers.first?.keyName, "\(failure), \(run)")
                }
            }
        }
    }

    /// A new Add: its key goes to a new item first, which is deleted again
    /// when the list write fails, so no entry, ID or Keychain item is left.
    func testANewEntrysKeyIsRemovedWhenItsListWriteFails() throws {
        try inPersistenceChild {
            let disk = Disk()
            disk.setValue(Data("[]".utf8), SpeechServerSettingsStore.serversKey)
            let launch = Launch(disk)
            launch.refuse = ["set speech.servers"]
            let (app, settings) = readApp(launch)
            var added = settings
            try added.add(SpeechServer(id: "new", host: "100.64.0.5"),
                          verified: SpeechServerAddressRulesTests.verified())
            XCTAssertThrowsError(try app.store.addEntry(added, id: "new", key: "vhk_newnew00_aFreshKey", keyStore: app.keys))
            XCTAssertNil(disk.item("server-new"), "the key is removed again")
            XCTAssertEqual(disk.itemNames, [], "no item of the new entry is left")
            XCTAssertEqual(disk.value(SpeechServerSettingsStore.serversKey) as? Data, Data("[]".utf8))
            XCTAssertEqual(launch.log.filter { $0.hasPrefix("key") }, ["key save", "key delete"])
            // A refused key writes no list at all.
            let refusedKey = Launch(disk)
            refusedKey.refuse = ["key save"]
            let (keyApp, _) = readApp(refusedKey)
            XCTAssertThrowsError(try keyApp.store.addEntry(added, id: "new", key: "vhk_newnew00_aFreshKey", keyStore: keyApp.keys))
            XCTAssertEqual(refusedKey.log.filter { !$0.contains(SpeechServerWriter.itemsToCheckKey) && $0 != "flush" },
                           ["key save", "key delete"], "no list write; the new item's name is deleted to be sure")
            // And one that takes saves both.
            let good = Launch(disk)
            let (goodApp, _) = readApp(good)
            XCTAssertNoThrow(try goodApp.store.addEntry(added, id: "new", key: "vhk_newnew00_aFreshKey", keyStore: goodApp.keys))
            let entry = try XCTUnwrap(goodApp.store.load().server(id: "new"))
            XCTAssertNil(entry.keyItem, "a new entry's id is new: its first key goes to the item named after it")
            XCTAssertEqual(disk.item("server-new"), "vhk_newnew00_aFreshKey")
            XCTAssertEqual(entry.serverID, SpeechServerAddressRulesTests.serverID)
        }
    }

    /// An unknown list is never committed over, and nothing is written.
    func testACommitNeverReplacesAnUnknownList() throws {
        try inPersistenceChild {
            let disk = unreadableListDisk(Data(#"{"version":2,"servers":[]}"#.utf8), beside: .nothingElse)
            let launch = Launch(disk)
            let (app, _) = readApp(launch)
            XCTAssertThrowsError(try app.store.commit(SpeechServerSettings(servers: [SpeechServer(id: "a", host: "100.64.0.1")]))) {
                XCTAssertEqual($0 as? ServerSettingsError, .unreadableList)
            }
            XCTAssertThrowsError(try app.store.addEntry(SpeechServerSettings(servers: [SpeechServer(id: "a", host: "100.64.0.1")]),
                                                        id: "a", key: "vhk_aaaaaaaa_k", keyStore: app.keys))
            XCTAssertEqual(launch.log, [], "no list write, and no key saved for an entry that can't be added")
            XCTAssertNil(disk.item("server-a"))
        }
    }
}
