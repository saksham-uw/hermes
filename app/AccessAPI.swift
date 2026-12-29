import Foundation

/// Named IP ingress rules on EC2 instances, managed through the local AWS CLI and its credentials.
struct AccessTarget: Equatable {
    let instance: String
    let ports: [Int]
    let region: String

    static func ports(_ text: String) -> [Int]? {
        let parts = text.split { $0 == "," || $0.isWhitespace }
        let values = parts.compactMap { Int($0) }.filter { (1...65535).contains($0) }
        return parts.isEmpty || values.count != parts.count ? nil : Set(values).sorted()
    }
}

struct AccessRule: Decodable, Equatable {
    let id: String
    let group: String
    let egress: Bool
    let proto: String
    let from: Int?
    let to: Int?
    let cidr: String?
    let name: String?

    enum CodingKeys: String, CodingKey {
        case id = "SecurityGroupRuleId", group = "GroupId", egress = "IsEgress", proto = "IpProtocol"
        case from = "FromPort", to = "ToPort", cidr = "CidrIpv4", name = "Description"
    }

    func isManaged(_ ports: [Int]) -> Bool {
        !egress && proto == "tcp" && from == to && cidr != nil && from.map(ports.contains) == true
    }
}

struct AccessGroup: Identifiable, Equatable {
    let name: String
    let rules: [AccessRule]
    var id: String { name }
    var addresses: [String] { Set(rules.compactMap(\.cidr)).sorted() }
    var ports: [Int] { Set(rules.compactMap(\.from)).sorted() }
}

struct AccessSnapshot {
    let instanceID: String
    let groups: [String]
    let ports: [Int]
    var rules: [AccessRule]

    var managed: [AccessRule] { rules.filter { $0.isManaged(ports) } }
    /// Inbound rules on other ports or sources. They are counted here and never changed.
    var otherCount: Int { rules.filter { !$0.egress }.count - managed.count }

    var named: [AccessGroup] {
        Dictionary(grouping: managed, by: { $0.name ?? "" }).map { AccessGroup(name: $0.key, rules: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Every managed port on every attached group accepts this address.
    func allows(_ cidr: String) -> Bool {
        groups.allSatisfy { group in
            ports.allSatisfy { port in managed.contains { $0.group == group && $0.from == port && $0.cidr == cidr } }
        }
    }

    /// Ports to open per group. An address already listed under another name is left alone.
    func plan(name: String, cidr: String) throws -> [(group: String, ports: [Int])] {
        var conflicts = [String]()
        let plan = groups.map { group in
            (group: group, ports: ports.filter { port in
                let matches = managed.filter { $0.group == group && $0.from == port && $0.cidr == cidr }
                if matches.isEmpty { return true }
                if !matches.contains(where: { $0.name == name }) {
                    conflicts.append("\(port) as “\(matches.compactMap(\.name).first ?? "no description")”")
                }
                return false
            })
        }
        guard conflicts.isEmpty else {
            throw ConnectorError("\(cidr) is already listed on port " + conflicts.joined(separator: ", ") + ". Use that name or remove it first.")
        }
        return plan.filter { !$0.ports.isEmpty }
    }
}

struct AccessAPI {
    typealias Runner = ([String]) async throws -> Data
    var run: Runner = AccessAPI.aws
    var address: () async throws -> String = AccessAPI.currentCIDR

    static func validate(_ name: String) throws {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { throw ConnectorError("Enter a name for this address.") }
        guard name.count <= 255, !name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw ConnectorError("Use a name of up to 255 characters without control characters.")
        }
    }

    private func ec2<T: Decodable>(_ region: String, _ args: [String]) async throws -> T {
        let data = try await run(["ec2"] + args + ["--region", region, "--output", "json"])
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw ConnectorError("The AWS CLI returned an unexpected response.") }
    }

    private func json(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    private struct RuleList: Decodable {
        let rules: [AccessRule]?
        enum CodingKeys: String, CodingKey { case rules = "SecurityGroupRules" }
    }

    func snapshot(_ target: AccessTarget) async throws -> AccessSnapshot {
        struct Reply: Decodable {
            struct Reservation: Decodable { let Instances: [Instance] }
            struct Instance: Decodable {
                struct State: Decodable { let Name: String }
                struct Group: Decodable { let GroupId: String }
                let InstanceId: String; let State: State; let SecurityGroups: [Group]
            }
            let Reservations: [Reservation]
        }
        let reply: Reply = try await ec2(target.region, ["describe-instances", "--filters",
                                                         try json([["Name": "tag:Name", "Values": [target.instance]] as [String: Any]])])
        let instances = reply.Reservations.flatMap(\.Instances).filter { !["terminated", "shutting-down"].contains($0.State.Name) }
        guard let instance = instances.first else { throw ConnectorError("No instance named “\(target.instance)” was found in \(target.region).") }
        guard instances.count == 1 else {
            throw ConnectorError("\(instances.count) instances are named “\(target.instance)”. HERMES won’t change an ambiguous target.")
        }
        var seen = Set<String>()
        let groups = instance.SecurityGroups.map(\.GroupId).filter { seen.insert($0).inserted }
        guard !groups.isEmpty else { throw ConnectorError("\(instance.InstanceId) has no security groups.") }
        let list: RuleList = try await ec2(target.region, ["describe-security-group-rules", "--filters",
                                                           try json([["Name": "group-id", "Values": groups] as [String: Any]])])
        guard let rules = list.rules else { throw ConnectorError("AWS did not return the security group rules.") }
        return AccessSnapshot(instanceID: instance.InstanceId, groups: groups, ports: target.ports, rules: rules)
    }

    private func authorize(_ region: String, group: String, _ entries: [(port: Int, cidr: String, name: String)]) async throws -> [AccessRule] {
        let permissions = entries.map { entry -> [String: Any] in
            ["IpProtocol": "tcp", "FromPort": entry.port, "ToPort": entry.port,
             "IpRanges": [["CidrIp": entry.cidr, "Description": entry.name]]]
        }
        let reply: RuleList = try await ec2(region, ["authorize-security-group-ingress", "--group-id", group,
                                                     "--ip-permissions", try json(permissions)])
        return reply.rules ?? []
    }

    /// Reads the rules again before writing, so a stale list cannot decide what changes.
    func add(_ target: AccessTarget, name: String, cidr: String) async throws -> AccessSnapshot {
        try Self.validate(name)
        var current = try await snapshot(target)
        var changed = [String]()
        for step in try current.plan(name: name, cidr: cidr) {
            do {
                current.rules += try await authorize(target.region, group: step.group, step.ports.map { ($0, cidr, name) })
            } catch {
                guard !changed.isEmpty else { throw error }
                throw ConnectorError(error.localizedDescription + " Rules were already added to " + changed.joined(separator: ", ") + ".")
            }
            changed.append(step.group)
        }
        return current
    }

    /// Removes every managed rule with this exact name, whatever its address.
    func remove(_ target: AccessTarget, name: String) async throws -> (snapshot: AccessSnapshot, removed: [AccessRule]) {
        try Self.validate(name)
        var current = try await snapshot(target)
        let matches = current.managed.filter { $0.name == name }
        struct Reply: Decodable { let Return: Bool? }
        var changed = [String]()
        for group in current.groups {
            let ids = matches.filter { $0.group == group }.map(\.id)
            guard !ids.isEmpty else { continue }
            do {
                let reply: Reply = try await ec2(target.region, ["revoke-security-group-ingress", "--group-id", group, "--security-group-rule-ids"] + ids)
                guard reply.Return != false else { throw ConnectorError("AWS did not remove the rules.") }
            } catch {
                guard !changed.isEmpty else { throw error }
                throw ConnectorError(error.localizedDescription + " Rules were already removed from " + changed.joined(separator: ", ") + ".")
            }
            changed.append(group)
            current.rules.removeAll { ids.contains($0.id) }
        }
        return (current, matches)
    }

    func restore(_ target: AccessTarget, _ removed: [AccessRule]) async throws -> AccessSnapshot {
        for (group, rules) in Dictionary(grouping: removed, by: \.group) {
            _ = try await authorize(target.region, group: group, rules.compactMap { rule in
                guard let port = rule.from, let cidr = rule.cidr, let name = rule.name else { return nil }
                return (port, cidr, name)
            })
        }
        return try await snapshot(target)
    }

    static func cidr(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var address = in_addr()
        return inet_pton(AF_INET, value, &address) == 1 ? value + "/32" : nil
    }

    static func currentCIDR() async throws -> String {
        var request = URLRequest(url: URL(string: "https://checkip.amazonaws.com")!)
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await ConnectorAPI.liveSession.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let value = cidr(String(decoding: data, as: UTF8.self)) else {
            throw ConnectorError("Could not read this Mac’s public IPv4 address.")
        }
        return value
    }

    static func aws(_ args: [String]) async throws -> Data {
        // The CLI blocks while it waits on AWS. Keep that off the Swift concurrency pool.
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try launch(args) }) }
        }
    }

    private static func launch(_ args: [String]) throws -> Data {
        let paths = ["/opt/homebrew/bin/aws", "/usr/local/bin/aws"]
        guard let aws = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw ConnectorError("Install and configure the AWS CLI to manage access.")
        }
        let process = Process(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: aws)
        process.arguments = args + ["--no-cli-pager", "--cli-connect-timeout", "10", "--cli-read-timeout", "20"]
        process.environment = ProcessInfo.processInfo.environment.merging(["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"]) { _, new in new }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { if process.isRunning { process.terminate() } }
        // Drain both pipes together. A full stderr pipe would otherwise stall the CLI.
        var detail = Data()
        let drained = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: drained) { detail = errors.fileHandleForReading.readDataToEndOfFile() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        drained.wait()
        process.waitUntilExit()
        guard process.terminationReason == .exit else { throw ConnectorError("AWS did not respond in time. Refresh to see the current rules.") }
        guard process.terminationStatus == 0 else {
            let message = String(decoding: detail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ConnectorError(message.isEmpty ? "The AWS CLI failed." : message)
        }
        return data
    }
}
