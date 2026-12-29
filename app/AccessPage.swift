import SwiftUI

enum AccessServer: String, CaseIterable, Identifiable {
    case test = "Test", production = "Production"
    var id: String { rawValue }
    var instanceKey: String { "access.\(rawValue.lowercased()).instance" }
    var portsKey: String { "access.\(rawValue.lowercased()).ports" }
    static let regionKey = "access.region"

    var target: AccessTarget? {
        let store = UserDefaults.standard
        func text(_ key: String) -> String { (store.string(forKey: key) ?? "").trimmingCharacters(in: .whitespaces) }
        guard !text(instanceKey).isEmpty, let ports = AccessTarget.ports(text(portsKey).isEmpty ? "22" : text(portsKey)) else { return nil }
        return AccessTarget(instance: text(instanceKey), ports: ports, region: text(Self.regionKey).isEmpty ? "us-east-1" : text(Self.regionKey))
    }
}

struct AccessPage: View {
    var api = AccessAPI()
    let settings: () -> Void
    @State private var revision = 0
    @State private var cidr: String?
    @State private var problem = ""

    var body: some View {
        let servers = AccessServer.allCases.compactMap { server in server.target.map { (server, $0) } }
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Access").font(Theme.display(24)).accessibilityAddTraits(.isHeader)
                        CopyText(cidr.map { "This Mac · " + $0 } ?? (problem.isEmpty ? "Reading public IP…" : problem),
                                 size: 12, face: "GeistMono-Regular", muted: true)
                    }
                    Spacer()
                    if !servers.isEmpty { actionButton("Refresh") { revision += 1 } }
                }
                if servers.isEmpty {
                    Text("Name your EC2 servers to manage which addresses can reach them.")
                    actionButton("Set up servers", action: settings)
                }
                ForEach(servers, id: \.0) { server, target in
                    AccessServerSection(server: server, target: target, api: api, revision: revision, cidr: $cidr)
                }
            }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
         .task(id: revision) {
             do {
                 let value = try await api.address()
                 if !Task.isCancelled { cidr = value; problem = "" }
             } catch { if !Task.isCancelled { cidr = nil; problem = error.localizedDescription } }
         }
    }
}

private struct AccessServerSection: View {
    let server: AccessServer
    let target: AccessTarget
    let api: AccessAPI
    let revision: Int
    @Binding var cidr: String?
    @State private var snapshot: AccessSnapshot?
    @State private var name = ""
    @State private var feedback = ""
    @State private var working = ""
    @State private var reading: UUID?
    @State private var removed: [AccessRule] = []

    private var allowed: Bool { cidr.map { snapshot?.allows($0) == true } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Text(server.rawValue).font(Theme.display(19))
                if let snapshot {
                    Text(String(snapshot.named.count)).font(.custom("GeistMono-Medium", size: 11))
                        .padding(.horizontal, 6).padding(.vertical, 2).overlay(Rectangle().strokeBorder(Theme.rule))
                }
                Spacer()
                if snapshot != nil, cidr != nil {
                    (allowed ? WorkflowMark.tick : .block).icon(14)
                    Text(allowed ? "This Mac has access" : "This Mac is not listed")
                }
            }.font(.custom("GeistMono-Regular", size: 11)).foregroundColor(Theme.ink)
            CopyText(target.instance + " · " + (target.ports.count == 1 ? "port " : "ports ") + target.ports.map(String.init).joined(separator: ", "),
                     size: 11, face: "GeistMono-Regular", muted: true).padding(.top, 4)

            if snapshot != nil {
                HStack(spacing: 8) {
                    HermesField("Name for this address", text: $name).frame(maxWidth: 320)
                    actionButton("Add my IP", primary: !allowed) { add() }.disabled(allowed)
                        .accessibilityLabel("Add my IP to " + server.rawValue)
                }.padding(.vertical, 14)
            }
            if !working.isEmpty || reading != nil {
                LoadingMark(title: working.isEmpty ? "Reading rules…" : working).padding(.vertical, 8)
            }
            if !feedback.isEmpty {
                HStack(spacing: 10) {
                    Text(feedback).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if !removed.isEmpty { actionButton("Undo") { undo() } }
                }.padding(.bottom, 12)
            }
            if let snapshot {
                ForEach(snapshot.named) { row($0) }
                Hairline()
                if snapshot.otherCount > 0 {
                    Text("\(snapshot.otherCount) other inbound \(snapshot.otherCount == 1 ? "rule" : "rules") on this server \(snapshot.otherCount == 1 ? "is" : "are") not managed here.")
                        .font(.custom("Inter-Regular", size: 12)).foregroundColor(Theme.muted).padding(.top, 9)
                }
            }
        }.padding(16).background(Theme.surface).overlay(Rectangle().strokeBorder(Theme.rule).allowsHitTesting(false))
         .disabled(!working.isEmpty || reading != nil)
         .task(id: revision) { await load() }
    }

    private func row(_ group: AccessGroup) -> some View {
        let current = cidr.map(group.addresses.contains) == true
        return VStack(spacing: 0) {
            Hairline()
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    CopyText(group.name.isEmpty ? "No description" : group.name, size: 15, face: "Archivo-SemiBold", muted: group.name.isEmpty)
                    CopyText(group.addresses.joined(separator: ", ") + " · " + group.ports.map(String.init).joined(separator: ", "),
                             size: 11, face: "GeistMono-Regular", muted: true)
                }.frame(maxWidth: .infinity, alignment: .leading)
                if current { LabelText(text: "This Mac", bold: true) }
                // Removal is by name, so an unnamed rule has nothing to match.
                if !group.name.isEmpty {
                    Button { remove(group.name) } label: {
                        Path { p in
                            p.move(to: CGPoint(x: 1, y: 1)); p.addLine(to: CGPoint(x: 11, y: 11))
                            p.move(to: CGPoint(x: 11, y: 1)); p.addLine(to: CGPoint(x: 1, y: 11))
                        }.stroke(style: StrokeStyle(lineWidth: 1.5, lineCap: .round)).frame(width: 12, height: 12)
                         .frame(width: 32, height: 32).contentShape(Rectangle())
                    }.buttonStyle(.plain).modifier(ControlHover()).foregroundColor(Theme.muted)
                     .accessibilityLabel("Remove \(group.name) from \(server.rawValue)").help("Remove " + group.name)
                }
            }.padding(.vertical, 8)
        }
    }

    /// The date shows how old an address is when it is time to clean up.
    private func suggestName() {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX"); day.dateFormat = "yyyy-MM-dd"
        let base = NSUserName() + "-" + day.string(from: Date())
        let used = Set(snapshot?.named.map(\.name) ?? [])
        name = ([base] + (2...99).map { base + "-\($0)" }).first { !used.contains($0) } ?? base
    }

    private func load() async {
        guard working.isEmpty else { return }
        // A second refresh supersedes the first. Only the newest read clears the indicator.
        let current = UUID()
        reading = current
        defer { if reading == current { reading = nil } }
        do {
            let result = try await api.snapshot(target)
            guard !Task.isCancelled else { return }
            snapshot = result; feedback = ""; removed = []
            if name.isEmpty { suggestName() }
        } catch { if !Task.isCancelled { feedback = error.localizedDescription; removed = [] } }
    }

    // A change already sent to AWS finishes even if the tab closes.
    private func perform(_ title: String, _ work: @escaping @MainActor () async throws -> Void) {
        guard working.isEmpty else { return }
        working = title; feedback = ""; removed = []
        Task { @MainActor in
            defer { working = "" }
            do { try await work() } catch {
                feedback = error.localizedDescription
                // Part of a change may have been applied. Show what AWS has now.
                if let latest = try? await api.snapshot(target) { snapshot = latest }
            }
        }
    }

    private func add() {
        let label = name.trimmingCharacters(in: .whitespaces)
        perform("Adding this Mac…") {
            // The network may have changed since the page loaded.
            let address = try await api.address()
            cidr = address
            snapshot = try await api.add(target, name: label, cidr: address)
            feedback = "\(address) can reach \(server.rawValue) as “\(label)”."
            suggestName()
        }
    }

    private func remove(_ group: String) {
        perform("Removing \(group)…") {
            let result = try await api.remove(target, name: group)
            snapshot = result.snapshot
            removed = result.removed
            feedback = result.removed.isEmpty ? "“\(group)” was already removed." : "Removed “\(group)” from \(server.rawValue)."
        }
    }

    private func undo() {
        let rules = removed
        perform("Restoring…") {
            snapshot = try await api.restore(target, rules)
            feedback = "Restored “\(rules.first?.name ?? "")”."
        }
    }
}

struct AccessSettings: View {
    @AppStorage(AccessServer.regionKey) private var region = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("Access finds each server by its EC2 Name tag and uses this Mac’s AWS CLI credentials.").foregroundColor(Theme.muted)
            ForEach(AccessServer.allCases) { AccessServerPreference(server: $0) }
            VStack(alignment: .leading, spacing: 7) {
                Text("Region").font(Theme.display(17))
                HermesField("us-east-1", text: $region)
            }
        }
    }
}

private struct AccessServerPreference: View {
    let server: AccessServer
    @AppStorage private var instance: String
    @AppStorage private var ports: String
    init(server: AccessServer) {
        self.server = server
        _instance = AppStorage(wrappedValue: "", server.instanceKey)
        _ports = AppStorage(wrappedValue: "", server.portsKey)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(server.rawValue + " server").font(Theme.display(17))
            HermesField("EC2 Name tag", text: $instance)
            HermesField("TCP ports, separated by commas (22)", text: $ports)
            if !ports.isEmpty && AccessTarget.ports(ports) == nil { Text("Enter port numbers from 1 to 65535.") }
        }
    }
}
