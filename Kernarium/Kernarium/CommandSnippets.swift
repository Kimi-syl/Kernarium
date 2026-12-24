// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import Foundation
import SwiftUI

/// One command the snippets panel can type into the guest console.
struct CommandSnippet: Identifiable, Equatable {
    let id: String
    var title: String
    var command: String
}

/// A snippet the user added. Stored apart from the built-ins, which are
/// part of the application and cannot be edited or deleted.
struct CustomCommandSnippet: Codable, Identifiable, Equatable {
    var id: UUID
    var title: String
    var command: String

    var snippet: CommandSnippet {
        CommandSnippet(id: id.uuidString, title: title, command: command)
    }
}

enum BuiltInCommandSnippets {
    struct Group: Identifiable {
        let title: String
        let snippets: [CommandSnippet]
        var id: String { title }
    }

    private static func snippet(
        _ title: String, _ command: String
    ) -> CommandSnippet {
        CommandSnippet(id: "builtin:\(command)", title: title, command: command)
    }

    static let groups: [Group] = [
        Group(title: "Common", snippets: [
            snippet("List files", "ls -la"),
            snippet("Up one directory", "cd .."),
            snippet("Disk space", "df -h"),
            snippet("Memory", "free -h"),
            snippet("Processes", "ps aux"),
            snippet("Network addresses", "ip a"),
            snippet("Ping", "ping -c3 1.1.1.1"),
            snippet("Update packages (apt)", "apt update"),
            snippet("Update packages (dnf)", "dnf update"),
            snippet("Service status", "systemctl status"),
            snippet("Recent errors", "journalctl -xe"),
            snippet("Follow system log", "journalctl -f"),
            snippet("Clear", "clear"),
            snippet("History", "history"),
        ]),
        Group(title: "Kernarium", snippets: [
            snippet("List services", "service list"),
            snippet("Start SSH", "service ssh start"),
            snippet("SSH status", "service ssh status"),
            snippet("List containers", "kernarium-container list"),
            snippet("Container shell", "kernarium-container shell"),
            snippet("DNS configuration", "cat /etc/resolv.conf"),
            snippet("Show PATH", "echo $PATH"),
            snippet("Power off", "poweroff"),
            snippet("Reboot", "reboot"),
        ]),
        Group(title: "Kali / CTF", snippets: [
            snippet("Port scan", "nmap -sV"),
            snippet("Directory scan", "gobuster dir -u"),
            snippet("Fuzz URL", "ffuf -u"),
            snippet("SQL injection", "sqlmap -u"),
            snippet("Hashcat help", "hashcat --help"),
            snippet("John formats", "john --list=formats"),
            snippet("HTTP server", "python3 -m http.server 8000"),
            snippet("Netcat listener", "nc -lvnp 4444"),
            snippet("OpenCode", "opencode"),
        ]),
    ]
}

/// The user's own snippets, persisted as JSON in UserDefaults like the
/// per-guest settings.
@MainActor
final class CommandSnippetStore: ObservableObject {
    static let defaultsKey = "console.commandSnippets.v1"

    @Published private(set) var custom: [CustomCommandSnippet]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
            let decoded = try? JSONDecoder().decode(
                [CustomCommandSnippet].self, from: data
            )
        {
            custom = decoded
        } else {
            custom = []
        }
    }

    /// Adds a snippet, or replaces the one with the same identity.
    /// Returns false when the command is empty once trimmed.
    @discardableResult
    func upsert(_ snippet: CustomCommandSnippet) -> Bool {
        var snippet = snippet
        snippet.command = snippet.command.trimmingCharacters(
            in: .whitespacesAndNewlines)
        snippet.title = snippet.title.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !snippet.command.isEmpty else { return false }
        if snippet.title.isEmpty {
            snippet.title = snippet.command
        }
        if let index = custom.firstIndex(where: { $0.id == snippet.id }) {
            custom[index] = snippet
        } else {
            custom.append(snippet)
        }
        save()
        return true
    }

    func delete(id: UUID) {
        custom.removeAll { $0.id == id }
        save()
    }

    func move(fromOffsets: IndexSet, toOffset: Int) {
        custom.move(fromOffsets: fromOffsets, toOffset: toOffset)
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(custom) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

/// The snippets panel: built-in groups plus the user's own commands.
/// Tapping a row types it into the console without Enter, so arguments
/// can be added; the play button types it and runs it at once.
struct CommandSnippetsView: View {
    @ObservedObject var store: CommandSnippetStore
    /// Types `command` into the guest; `run` adds Enter.
    let insert: (String, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var editing: CustomCommandSnippet?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(
                        "Tap a command to type it without running, "
                            + "so you can add arguments. "
                            + "Tap play to run it immediately."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
                if !filteredCustom.isEmpty || searchText.isEmpty {
                    Section("Custom") {
                        ForEach(filteredCustom) { snippet in
                            row(snippet.snippet)
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        store.delete(id: snippet.id)
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                    Button {
                                        editing = snippet
                                    } label: {
                                        Label("Edit", systemImage: "pencil")
                                    }
                                }
                        }
                        .onMove { offsets, destination in
                            // Reordering applies to the unfiltered list.
                            guard searchText.isEmpty else { return }
                            store.move(
                                fromOffsets: offsets, toOffset: destination)
                        }
                        if store.custom.isEmpty {
                            Text("No custom commands yet. Tap + to add one.")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                ForEach(BuiltInCommandSnippets.groups) { group in
                    let snippets = filtered(group.snippets)
                    if !snippets.isEmpty {
                        Section(group.title) {
                            ForEach(snippets) { snippet in
                                row(snippet)
                            }
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: "Search commands")
            .navigationTitle("Command snippets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        editing = CustomCommandSnippet(
                            id: UUID(), title: "", command: "")
                    } label: {
                        Label("Add command", systemImage: "plus")
                    }
                    .accessibilityIdentifier("addSnippetButton")
                }
                ToolbarItem(placement: .primaryAction) {
                    EditButton()
                }
            }
            .sheet(item: $editing) { snippet in
                CommandSnippetEditor(
                    snippet: snippet,
                    isExisting: store.custom.contains { $0.id == snippet.id },
                    save: { store.upsert($0) },
                    delete: { store.delete(id: snippet.id) }
                )
            }
        }
    }

    private var filteredCustom: [CustomCommandSnippet] {
        store.custom.filter { matches($0.title, $0.command) }
    }

    private func filtered(
        _ snippets: [CommandSnippet]
    ) -> [CommandSnippet] {
        snippets.filter { matches($0.title, $0.command) }
    }

    private func matches(_ title: String, _ command: String) -> Bool {
        searchText.isEmpty
            || title.localizedCaseInsensitiveContains(searchText)
            || command.localizedCaseInsensitiveContains(searchText)
    }

    private func row(_ snippet: CommandSnippet) -> some View {
        HStack(spacing: 12) {
            Button {
                insert(snippet.command, false)
                dismiss()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(snippet.title)
                        .foregroundStyle(.primary)
                    if snippet.title != snippet.command {
                        Text(snippet.command)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button {
                insert(snippet.command, true)
                dismiss()
            } label: {
                Image(systemName: "play.circle.fill")
                    .font(.title2)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Run \(snippet.title)")
        }
    }
}

private struct CommandSnippetEditor: View {
    @State private var draft: CustomCommandSnippet
    let isExisting: Bool
    let save: (CustomCommandSnippet) -> Void
    let delete: () -> Void

    @Environment(\.dismiss) private var dismiss

    init(
        snippet: CustomCommandSnippet,
        isExisting: Bool,
        save: @escaping (CustomCommandSnippet) -> Void,
        delete: @escaping () -> Void
    ) {
        _draft = State(initialValue: snippet)
        self.isExisting = isExisting
        self.save = save
        self.delete = delete
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Title") {
                    TextField("Optional; defaults to the command", text: $draft.title)
                        .autocorrectionDisabled()
                }
                Section("Command") {
                    TextField("e.g. nmap -sV 10.0.2.2", text: $draft.command)
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                if isExisting {
                    Section {
                        Button("Delete command", role: .destructive) {
                            delete()
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle(isExisting ? "Edit command" : "Add command")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        save(draft)
                        dismiss()
                    }
                    .disabled(
                        draft.command.trimmingCharacters(
                            in: .whitespacesAndNewlines
                        ).isEmpty
                    )
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
