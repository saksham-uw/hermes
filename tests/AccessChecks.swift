import Foundation

/// Run on macOS: swiftc app/ConnectorAPI.swift app/ConnectionStore.swift app/OAuthCredentials.swift app/AccessAPI.swift tests/AccessChecks.swift -o /tmp/hermes-access-checks && /tmp/hermes-access-checks
private final class Cloud: @unchecked Sendable {
    var rules: [[String: Any]] = []
    var instances = 1
    var groups = ["sg-1"]
    var failGroup: String?
    var writes = 0
    private var next = 0

    func rule(_ name: String?, _ cidr: String?, _ port: Int, group: String = "sg-1", to: Int? = nil, proto: String = "tcp", egress: Bool = false) -> [String: Any] {
        next += 1
        var r: [String: Any] = ["SecurityGroupRuleId": "sgr-\(next)", "GroupId": group, "IsEgress": egress, "IpProtocol": proto, "FromPort": port, "ToPort": to ?? port]
        r["Description"] = name; r["CidrIpv4"] = cidr
        return r
    }

    func run(_ args: [String]) throws -> Data {
        func value(_ flag: String) -> String { args[args.firstIndex(of: flag)! + 1] }
        precondition(args[0] == "ec2" && value("--region") == "us-test-1")
        var reply: [String: Any]
        switch args[1] {
        case "describe-instances":
            precondition(value("--filters").contains("demo"))
            let one: [String: Any] = ["InstanceId": "i-1", "State": ["Name": "running"], "SecurityGroups": groups.map { ["GroupId": $0] }]
            let gone: [String: Any] = ["InstanceId": "i-0", "State": ["Name": "terminated"], "SecurityGroups": [[String: Any]]()]
            reply = ["Reservations": [["Instances": Array(repeating: one, count: instances) + [gone]]]]
        case "describe-security-group-rules": reply = ["SecurityGroupRules": rules]
        case "authorize-security-group-ingress":
            writes += 1
            let group = value("--group-id")
            if group == failGroup { throw ConnectorError("RulesPerSecurityGroupLimitExceeded.") }
            let list = try JSONSerialization.jsonObject(with: Data(value("--ip-permissions").utf8)) as! [[String: Any]]
            let added = list.map { p -> [String: Any] in
                let range = (p["IpRanges"] as! [[String: String]])[0]
                return rule(range["Description"], range["CidrIp"], p["FromPort"] as! Int, group: group)
            }
            rules += added
            reply = ["Return": true, "SecurityGroupRules": added]
        case "revoke-security-group-ingress":
            writes += 1
            let start = args.firstIndex(of: "--security-group-rule-ids")! + 1
            let ids = args[start...].prefix { !$0.hasPrefix("--") }
            rules.removeAll { ids.contains($0["SecurityGroupRuleId"] as! String) && $0["GroupId"] as! String == value("--group-id") }
            reply = ["Return": true]
        default: fatalError("Unexpected command")
        }
        return try JSONSerialization.data(withJSONObject: reply)
    }
}

@main enum AccessChecks {
    static func main() async throws {
        let cloud = Cloud()
        let api = AccessAPI(run: { try cloud.run($0) }, address: { "9.9.9.9/32" })
        let target = AccessTarget(instance: "demo", ports: [22, 3000], region: "us-test-1")
        func fails(_ text: String, _ work: () async throws -> Void) async {
            do { try await work(); fatalError("Expected: " + text) }
            catch { precondition(error.localizedDescription.contains(text), error.localizedDescription) }
        }
        precondition(AccessTarget.ports("3000, 22 22") == [22, 3000])
        for bad in ["", "ssh", "22,0", "70000", "22-80"] { precondition(AccessTarget.ports(bad) == nil) }
        precondition(AccessAPI.cidr("1.2.3.4\n") == "1.2.3.4/32")
        for bad in ["", "::1", "1.2.3", "<html>", "1.2.3.400"] { precondition(AccessAPI.cidr(bad) == nil) }

        // Same name elsewhere: another port, a range, UDP, IPv6 or security group source, and egress stay untouched.
        cloud.rules = [cloud.rule("home", "1.1.1.1/32", 22), cloud.rule("home", "2.2.2.2/32", 3000), cloud.rule("Home", "3.3.3.3/32", 22),
                       cloud.rule("home", "1.1.1.1/32", 443), cloud.rule("home", "1.1.1.1/32", 22, to: 80), cloud.rule("home", "1.1.1.1/32", 22, proto: "udp"),
                       cloud.rule("home", nil, 22), cloud.rule("home", "0.0.0.0/0", 22, egress: true), cloud.rule(nil, "4.4.4.4/32", 22)]
        let first = try await api.snapshot(target)
        precondition(first.named.count == 3 && first.otherCount == 4)
        precondition(first.named.first { $0.name == "home" }?.addresses == ["1.1.1.1/32", "2.2.2.2/32"])

        let added = try await api.add(target, name: "laptop", cidr: "9.9.9.9/32")
        precondition(added.allows("9.9.9.9/32") && !added.allows("1.1.1.1/32") && cloud.writes == 1)
        _ = try await api.add(target, name: "laptop", cidr: "9.9.9.9/32")
        precondition(cloud.writes == 1)
        await fails("already listed") { _ = try await api.add(target, name: "other", cidr: "9.9.9.9/32") }
        await fails("Enter a name") { _ = try await api.add(target, name: "  ", cidr: "9.9.9.9/32") }
        await fails("control") { _ = try await api.remove(target, name: "a\nb") }
        precondition(cloud.writes == 1)

        let before = cloud.rules.count
        let result = try await api.remove(target, name: "home")
        precondition(result.removed.count == 2 && cloud.rules.count == before - 2 && !result.snapshot.named.contains { $0.name == "home" })
        precondition(result.snapshot.named.contains { $0.name == "Home" })
        let restored = try await api.restore(target, result.removed)
        precondition(restored.named.first { $0.name == "home" }?.rules.count == 2 && cloud.rules.count == before)
        let writes = cloud.writes
        let absent = try await api.remove(target, name: "absent")
        precondition(absent.removed.isEmpty && cloud.writes == writes)

        cloud.groups = ["sg-1", "sg-2"]; cloud.failGroup = "sg-2"
        await fails("already added to sg-1") { _ = try await api.add(target, name: "cafe", cidr: "8.8.8.8/32") }
        cloud.instances = 2
        await fails("ambiguous") { _ = try await api.snapshot(target) }
        cloud.instances = 0
        await fails("No instance") { _ = try await api.snapshot(target) }
        print("Access rule matching, add, remove, restore and target guards passed.")
    }
}
