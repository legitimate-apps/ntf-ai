// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import XCTest
@testable import ntfy

final class TopicServerAddressTests: XCTestCase {
    func testDefaultHidesAddressesForUniqueNames() {
        XCTAssertFalse(TopicServerAddressPolicy.showsAddress(name: "alerts", ambiguousNames: []))
        XCTAssertTrue(TopicServerAddressPolicy.showsAddress(name: "alerts", showAddresses: true, ambiguousNames: []))
        XCTAssertFalse(TopicServerAddressPolicy.showsAddress(name: "alerts", showAddresses: false, ambiguousNames: []))
    }

    func testSameNamesOnDifferentServersRemainIdentifiable() {
        let store = Store(inMemory: true)
        let first = store.saveSubscription(baseUrl: "https://one.example", topic: "alerts")
        let second = store.saveSubscription(baseUrl: "https://two.example", topic: "alerts")
        let unique = store.saveSubscription(baseUrl: "https://two.example", topic: "weather")
        let names = TopicServerAddressPolicy.ambiguousNames(in: [first, second, unique])
        XCTAssertEqual(names, ["alerts"])
        XCTAssertTrue(TopicServerAddressPolicy.showsAddress(name: first.shortDisplayName(), showAddresses: false, ambiguousNames: names))
        XCTAssertTrue(TopicServerAddressPolicy.showsAddress(name: second.shortDisplayName(), showAddresses: false, ambiguousNames: names))
        XCTAssertFalse(TopicServerAddressPolicy.showsAddress(name: unique.shortDisplayName(), showAddresses: false, ambiguousNames: names))
    }

    func testCustomNamesAndCaseCollisionsUseTheRenderedName() {
        let store = Store(inMemory: true)
        let first = store.saveSubscription(baseUrl: "https://one.example", topic: "first")
        let second = store.saveSubscription(baseUrl: "https://two.example", topic: "second")
        first.customDisplayName = " Work "; second.customDisplayName = "work"
        var names = TopicServerAddressPolicy.ambiguousNames(in: [first, second])
        XCTAssertEqual(names, ["work"])
        XCTAssertTrue(TopicServerAddressPolicy.showsAddress(name: first.shortDisplayName(), showAddresses: false, ambiguousNames: names))
        second.customDisplayName = "Personal"
        names = TopicServerAddressPolicy.ambiguousNames(in: [first, second])
        XCTAssertTrue(names.isEmpty)
        XCTAssertFalse(TopicServerAddressPolicy.showsAddress(name: first.shortDisplayName(), showAddresses: false, ambiguousNames: names))
    }

    func testCustomNamesOnSameServerAreAlsoAmbiguousUntilRemoved() {
        let store = Store(inMemory: true)
        let first = store.saveSubscription(baseUrl: "https://one.example", topic: "first")
        let second = store.saveSubscription(baseUrl: "https://one.example", topic: "second")
        first.customDisplayName = "Work"; second.customDisplayName = "Work"
        XCTAssertEqual(TopicServerAddressPolicy.ambiguousNames(in: [first, second]), ["work"])
        XCTAssertTrue(TopicServerAddressPolicy.ambiguousNames(in: [first]).isEmpty)
    }

    func testANameTypedInSettingsIsStoredOnlyWhenItDiffersFromTheTopics() {
        let topic = Store(inMemory: true).saveSubscription(baseUrl: "https://one.example", topic: "backup")
        for same in ["backup", " backup ", ""] { XCTAssertNil(topic.rename(to: same), same) }
        XCTAssertEqual(topic.rename(to: " Nightly backup "), "Nightly backup")
        topic.customDisplayName = "Nightly backup"
        XCTAssertNil(topic.rename(to: "Nightly backup"))
        for none in ["backup", " "] { XCTAssertEqual(topic.rename(to: none), "", none) }
    }
}
