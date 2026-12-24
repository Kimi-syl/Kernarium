// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import Kernarium

@MainActor
struct CommandSnippetTests {
    private func makeDefaults() -> UserDefaults {
        let suite = "command-snippets-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test
    func customSnippetsPersistAcrossStores() {
        let defaults = makeDefaults()
        let store = CommandSnippetStore(defaults: defaults)
        let snippet = CustomCommandSnippet(
            id: UUID(), title: "Scan", command: "nmap -sV 10.0.2.2")
        #expect(store.upsert(snippet))

        let reloaded = CommandSnippetStore(defaults: defaults)
        #expect(reloaded.custom == [snippet])
    }

    @Test
    func upsertEditsInPlaceAndDefaultsTitle() {
        let store = CommandSnippetStore(defaults: makeDefaults())
        var snippet = CustomCommandSnippet(
            id: UUID(), title: "", command: "  ls -la  ")
        #expect(store.upsert(snippet))
        #expect(store.custom.count == 1)
        #expect(store.custom[0].command == "ls -la")
        #expect(store.custom[0].title == "ls -la")

        snippet.title = "Files"
        snippet.command = "ls -lah"
        #expect(store.upsert(snippet))
        #expect(store.custom.count == 1)
        #expect(store.custom[0].title == "Files")
        #expect(store.custom[0].command == "ls -lah")
    }

    @Test
    func emptyCommandIsRefused() {
        let store = CommandSnippetStore(defaults: makeDefaults())
        let snippet = CustomCommandSnippet(
            id: UUID(), title: "Nothing", command: "   ")
        #expect(!store.upsert(snippet))
        #expect(store.custom.isEmpty)
    }

    @Test
    func deleteAndMovePersist() {
        let defaults = makeDefaults()
        let store = CommandSnippetStore(defaults: defaults)
        let first = CustomCommandSnippet(
            id: UUID(), title: "First", command: "one")
        let second = CustomCommandSnippet(
            id: UUID(), title: "Second", command: "two")
        store.upsert(first)
        store.upsert(second)
        store.move(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        #expect(store.custom.map(\.title) == ["Second", "First"])

        store.delete(id: second.id)
        let reloaded = CommandSnippetStore(defaults: defaults)
        #expect(reloaded.custom.map(\.title) == ["First"])
    }

    @Test
    func builtInsCoverTheGroupsAndAreNotInTheStore() {
        let titles = BuiltInCommandSnippets.groups.map(\.title)
        #expect(titles == ["Common", "Kernarium", "Kali / CTF"])
        let commands = BuiltInCommandSnippets.groups
            .flatMap(\.snippets).map(\.command)
        #expect(commands.contains("service list"))
        #expect(commands.contains("kernarium-container list"))
        #expect(commands.contains("opencode"))
        #expect(Set(commands).count == commands.count)

        // Built-ins live outside the store, so deleting every custom
        // snippet cannot remove one.
        let store = CommandSnippetStore(defaults: makeDefaults())
        #expect(store.custom.isEmpty)
        #expect(!BuiltInCommandSnippets.groups.isEmpty)
    }

    @Test
    func sendTextTypesWithoutEnterAndRunAddsIt() {
        final class Recorder: @unchecked Sendable {
            var sent: [Data] = []
        }
        let recorder = Recorder()
        let controller = SerialConsoleController { recorder.sent.append($0) }
        controller.sendText("ls -la", run: false)
        controller.sendText("ls -la", run: true)
        controller.sendText("echo one\necho two", run: false)
        controller.sendText("", run: true)
        #expect(recorder.sent == [
            Data("ls -la".utf8),
            Data("ls -la\r".utf8),
            Data("echo oneecho two".utf8),
        ])
    }
}
