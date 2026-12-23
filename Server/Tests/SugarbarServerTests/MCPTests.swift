import Foundation
import HTTPTypes
import HummingbirdTesting
import NIOCore
import SugarbarCore
import Testing
@testable import SugarbarServer

private typealias JSON = SugarbarServer.JSONValue

@Suite struct MCPTests {
    @Test func mcpNeedsATokenAndRefusesBrowsers() async throws {
        let token = try await createAccount()
        try await withServer { client in
            let anonymous = try await client.mcp(token: nil, "tools/list")
            #expect(anonymous.status == .unauthorized)
            #expect(anonymous.headers[.wwwAuthenticate]?.hasPrefix("Bearer") == true)
            #expect(try await client.mcp(token: "sb_wrong", "tools/list").status == .unauthorized)

            let browser = try await client.execute(
                uri: "/mcp", method: .post,
                headers: [.contentType: "application/json", .authorization: "Bearer \(token)", .origin: "https://evil.example"],
                body: ByteBuffer(string: #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
            )
            #expect(browser.status == .forbidden)
            #expect(try await client.execute(uri: "/mcp", method: .get, headers: [.authorization: "Bearer \(token)"]).status == .methodNotAllowed)
        }
    }

    @Test func initializeThenListTools() async throws {
        let token = try await createAccount()
        try await withServer { client in
            let initialize = try await client.rpc(token: token, "initialize", ["protocolVersion": .string("2025-06-18"), "capabilities": .object([:])])
            #expect(initialize.result?["protocolVersion"] == .string("2025-06-18"))
            #expect(initialize.result?["serverInfo"]?.objectValue?["name"] == .string("sugarbar"))

            let initialized = try await client.mcp(token: token, body: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
            #expect(initialized.status == .accepted)

            guard case .array(let tools) = try await client.rpc(token: token, "tools/list").result?["tools"] else {
                Issue.record("no tools")
                return
            }
            let names = Set(tools.compactMap { $0.objectValue?["name"]?.stringValue })
            #expect(names == ["summary", "get_glucose", "get_doses", "get_meals", "get_state_at", "get_learned_therapy",
                              "log_meal", "edit_meal", "delete_meal", "log_dose", "delete_dose", "propose_therapy_settings",
                              "search_foods", "get_food", "save_food", "delete_food", "get_context", "save_context", "delete_context"])

            #expect(try await client.rpc(token: token, "resources/list").error == -32601)
            #expect(try await client.rpc(token: token, "tools/call", ["name": .string("nope")]).error == -32602)
        }
    }

    @Test func glucoseToolReturnsOnlyTheRequestedRange() async throws {
        let token = try await createAccount()
        let start = Int64(Date().timeIntervalSince1970 / 300) * 300 - 3 * 3600
        try await withServer { client in
            let readings = (0..<36).map { ["t": Double(start + Int64($0) * 300), "v": 4 + Double($0) / 10, "trend": 3] }
            _ = try await client.decode(Stored.self, .post, "/v1/readings", token: token, json: ["readings": readings])
            let utc = LocalClock(timeZone: TimeZone(identifier: "UTC")!)
            let from = utc.iso(Date(timeIntervalSince1970: TimeInterval(start + 10 * 300)))
            let to = utc.iso(Date(timeIntervalSince1970: TimeInterval(start + 12 * 300)))

            let text = try await client.tool(token: token, "get_glucose", ["from": .string(from), "to": .string(to), "resolution_minutes": .int(0), "time_zone": .string("UTC")])
            #expect(text.contains("3 Readings"))
            #expect(text.contains(" 5.0\n") && text.contains(" 5.1\n") && text.hasSuffix(" 5.2"))
            #expect(!text.contains(" 4.9") && !text.contains(" 5.3"))
        }
    }

    @Test func dateOnlyToCoversThatWholeDayAndAnEmptyRangeIsRefused() async throws {
        let token = try await createAccount()
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        let yesterday = utc.startOfDay(for: Date()).addingTimeInterval(-86400)
        let day = LocalClock(timeZone: .gmt).format(yesterday, "yyyy-MM-dd")
        try await withServer { client in
            let readings = [10 * 3600, 23.5 * 3600, 24.5 * 3600].map { ["t": yesterday.timeIntervalSince1970 + $0, "v": 6.0, "trend": 3] }
            _ = try await client.decode(Stored.self, .post, "/v1/readings", token: token, json: ["readings": readings])

            let oneDay = try await client.tool(token: token, "get_glucose", ["from": .string(day), "to": .string(day), "time_zone": .string("UTC")])
            #expect(oneDay.contains("2 Readings"))
            let empty = try await client.tool(token: token, "get_glucose", ["from": .string(day + "T10:00"), "to": .string(day + "T10:00"), "time_zone": .string("UTC")])
            #expect(empty == "from must be before to")
            let huge = try await client.tool(token: token, "get_glucose", ["from": .string(day), "to": .string(day), "resolution_minutes": .double(1e19)])
            #expect(huge == "resolution_minutes must be between 0 and 1440")
        }
    }

    @Test func mealWrittenOverMCPReachesOtherDevicesThroughSync() async throws {
        let token = try await createAccount()
        try await withServer { client in
            let logged = try await client.tool(token: token, "log_meal", ["carbs_g": .int(45), "fat_g": .int(12), "absorption": .string("slow"), "note": .string("Oatmeal")])
            let id = try #require(logged.firstMatch(of: /id ([0-9A-F-]{36})/)?.1).description

            var meal = try await syncedMeal(client, token: token, id: id)
            #expect(meal?.carbsGrams == 45 && meal?.fatGrams == 12 && meal?.carbAbsorption == .slow && meal?.summary == "Oatmeal" && meal?.isEaten == true)
            #expect(try await client.tool(token: token, "log_meal", ["carbs_g": .int(45)]).hasPrefix("Not logged"))

            _ = try await client.tool(token: token, "edit_meal", ["id": .string(id.lowercased()), "carbs_g": .int(50)])
            meal = try await syncedMeal(client, token: token, id: id)
            #expect(meal?.carbsGrams == 50 && meal?.fatGrams == 12 && meal?.summary == "Oatmeal")
            #expect(try await client.tool(token: token, "get_meals", [:]).contains("50 g carbs \"Oatmeal\""))

            _ = try await client.tool(token: token, "delete_meal", ["id": .string(id)])
            let deleted = try await client.syncAll(token: token).first { $0.kind == "meal" && $0.id == id }
            #expect(deleted?.deleted == true)
            #expect(try await client.tool(token: token, "get_meals", [:]).hasPrefix("No Meals"))
            #expect(try await client.tool(token: token, "delete_meal", ["id": .string(id)]).hasPrefix("No Meal with id"))
        }
    }

    @Test func manualDoseWrittenOverMCPReachesSyncAndYieldsToItsPenDose() async throws {
        let token = try await createAccount()
        let now = Date()
        try await withServer { client in
            let logged = try await client.tool(token: token, "log_dose", ["kind": .string("bolus"), "units": .int(4), "insulin_name": .string("NovoRapid"), "time": .string(LocalClock(timeZone: .gmt).iso(now.addingTimeInterval(-300)))])
            let id = try #require(logged.firstMatch(of: /id (manual-[0-9A-F-]{36})/)?.1).description

            let record = try #require(try await client.syncAll(token: token).first { $0.kind == "manualDose" && $0.id == id })
            let dose = try JSONDecoder().decode(InsulinDose.self, from: JSONEncoder().encode(record.payload))
            #expect(dose.isManual && dose.id == id && dose.units == 4 && dose.kind == .bolus && dose.insulinName == "NovoRapid")
            #expect(try await client.tool(token: token, "log_dose", ["kind": .string("bolus"), "units": .int(4)]).hasPrefix("Not logged"))
            #expect(try await client.tool(token: token, "get_doses", [:]).contains("bolus 4 u NovoRapid — manual, id \(id)\n"))

            let pen = InsulinDose(kind: .bolus, units: 4, timestamp: now.addingTimeInterval(-240).rounded, insulinName: "NovoRapid", deviceName: "NovoPen 6")
            let wire = ["doses": [["id": JSON.string(pen.id), "t": .int(Int64(pen.timestamp.timeIntervalSince1970)), "payload": try JSON(encoding: pen)]]]
            _ = try await client.decode(Stored.self, .post, "/v1/doses", token: token, json: wire)
            let listed = try await client.tool(token: token, "get_doses", [:])
            #expect(listed.contains("superseded by its pen Dose") && listed.contains("— pen") && listed.contains("Counted totals: bolus 4 u"))
            #expect(try await client.tool(token: token, "delete_dose", ["id": .string(pen.id)]).hasPrefix("Only manual Doses"))

            _ = try await client.tool(token: token, "delete_dose", ["id": .string(id)])
            #expect(try await client.syncAll(token: token).first { $0.id == id }?.deleted == true)
            #expect(!(try await client.tool(token: token, "get_doses", [:]).contains("manual")))
        }
    }

    @Test func summaryAndStateUseTheSyncedSettings() async throws {
        let token = try await createAccount()
        let now = Date()
        try await withServer { client in
            let readings = (0..<60).map { ["t": now.timeIntervalSince1970.rounded() - Double(59 - $0) * 60, "v": 8.0, "trend": 3] }
            _ = try await client.decode(Stored.self, .post, "/v1/readings", token: token, json: ["readings": readings])
            let therapy = try JSON(encoding: TherapySettings(insulinSensitivity: 2.5, carbRatio: 10))
            _ = try await client.sync(token: token, changes: [Change(kind: "therapy", id: "default", updatedAt: Timestamps.format(now), payload: therapy)])
            _ = try await client.tool(token: token, "log_dose", ["kind": .string("bolus"), "units": .int(3), "time": .string(LocalClock(timeZone: .gmt).iso(now.addingTimeInterval(-1800)))])

            let summary = try await client.tool(token: token, "summary", ["hours": .int(4)])
            #expect(summary.hasPrefix("# Sugarbar snapshot, last 4h"))
            #expect(summary.contains("Glucose 8.0") && summary.contains("bolus 3 u") && summary.contains("carb ratio 1 u per 10 g"))
            #expect(summary.contains("Insulin on Board"))

            let state = try await client.tool(token: token, "get_state_at", [:])
            #expect(state.contains("Forecast from the") && state.contains("insulin sensitivity 1 u lowers 2.5 mmol/L"))
        }
    }

    @Test func aTherapyProposalIsStoredForTheAppsAndChangesNoSettings() async throws {
        let token = try await createAccount()
        let now = Date()
        let reason = "Repeated lows after meal and correction doses, 8-13 Dec; learned carb ratio 12.9 from 6 meals."
        try await withServer { client in
            let therapy = TherapySettings(insulinSensitivity: 3, carbRatio: 12)
            _ = try await client.sync(token: token, changes: [Change(kind: "therapy", id: "default", updatedAt: Timestamps.format(now), payload: try JSON(encoding: therapy))])

            #expect(try await client.tool(token: token, "propose_therapy_settings", ["carb_ratio": .int(13), "reason": .string("  ")]).hasPrefix("Not proposed: A reason"))
            #expect(try await client.tool(token: token, "propose_therapy_settings", ["carb_ratio": .int(500), "reason": .string(reason)]).hasPrefix("Not proposed: Carb ratio must be"))
            #expect(try await client.tool(token: token, "propose_therapy_settings", ["carb_ratio": .int(12), "reason": .string(reason)]).hasPrefix("Not proposed: Those are already"))

            let first = try await client.tool(token: token, "propose_therapy_settings", ["carb_ratio": .int(14), "reason": .string("First")])
            #expect(first.hasPrefix("Proposed: Carb ratio"))
            let text = try await client.tool(token: token, "propose_therapy_settings", [
                "carb_ratio": .int(13), "insulin_sensitivity": .double(3.5), "reason": .string(reason),
            ])
            #expect(text.hasPrefix("Proposed: ") && text.contains("replaces the earlier proposal"))

            let records = try await client.syncAll(token: token)
            let record = try #require(records.first { $0.kind == "therapyProposal" && $0.id == "default" })
            let proposal = try #require(try JSONDecoder().decode(TherapyProposalRecord.self, from: JSONEncoder().encode(record.payload)).proposal)
            #expect(proposal.isPending && proposal.reason == reason && proposal.source == "Claude")
            #expect(proposal.changes == [.init(quantity: .carbRatio, current: 12, proposed: 13), .init(quantity: .insulinSensitivity, current: 3, proposed: 3.5)])
            let stored = try #require(records.first { $0.kind == "therapy" })
            #expect(try JSONDecoder().decode(TherapySettings.self, from: JSONEncoder().encode(stored.payload)) == therapy)

            let learned = try await client.tool(token: token, "get_learned_therapy", ["include_calibration": .bool(false)])
            #expect(learned.contains("## Therapy proposal\nWaiting for approval in the app; made "))
            #expect(try await client.tool(token: token, "summary", ["hours": .int(4)]).contains("Proposed by Claude, waiting for the user's approval"))

            // The app approves it: the proposal record comes back approved, with the new settings.
            let approved = Settings(thresholds: .standard, pollCadence: 60, selectedPatientId: nil, disclaimerAcknowledged: true, therapy: therapy, therapyProposal: proposal)
                .approvingTherapyProposal(proposal, at: now.addingTimeInterval(1))
            _ = try await client.sync(token: token, changes: [
                Change(kind: "therapy", id: "default", updatedAt: Timestamps.format(now.addingTimeInterval(1)), payload: try JSON(encoding: approved.therapy)),
                Change(kind: "therapyProposal", id: "default", updatedAt: Timestamps.format(now.addingTimeInterval(1)), payload: try JSON(encoding: TherapyProposalRecord(proposal: approved.therapyProposal))),
            ])
            let after = try await client.tool(token: token, "get_learned_therapy", ["include_calibration": .bool(false)])
            #expect(after.contains("## Therapy proposal\nApproved on "))
            #expect(after.contains("carb ratio 1 u per 13 g"))
        }
    }

    private func syncedMeal(_ client: some TestClientProtocol, token: String, id: String) async throws -> Meal? {
        guard let record = try await client.syncAll(token: token).first(where: { $0.kind == "meal" && $0.id == id }), !record.deleted else { return nil }
        return try JSONDecoder().decode(Meal.self, from: JSONEncoder().encode(record.payload))
    }
}

struct RPCReply {
    let result: [String: SugarbarServer.JSONValue]?
    let error: Int64?
}

extension TestClientProtocol {
    func mcp(token: String?, _ method: String) async throws -> TestResponse {
        try await mcp(token: token, body: #"{"jsonrpc":"2.0","id":1,"method":"\#(method)"}"#)
    }

    func mcp(token: String?, body: String) async throws -> TestResponse {
        var headers: HTTPFields = [.contentType: "application/json", .accept: "application/json, text/event-stream"]
        if let token { headers[.authorization] = "Bearer \(token)" }
        return try await execute(uri: "/mcp", method: .post, headers: headers, body: ByteBuffer(string: body))
    }

    func rpc(token: String, _ method: String, _ params: [String: SugarbarServer.JSONValue] = [:]) async throws -> RPCReply {
        let message = SugarbarServer.JSONValue.object(["jsonrpc": .string("2.0"), "id": .int(7), "method": .string(method), "params": .object(params)])
        let response = try await mcp(token: token, body: String(decoding: try JSONEncoder().encode(message), as: UTF8.self))
        guard response.status == .ok else { throw UnexpectedStatus(status: response.status, body: String(buffer: response.body)) }
        let reply = try JSONDecoder().decode(SugarbarServer.JSONValue.self, from: response.body).objectValue ?? [:]
        #expect(reply["id"] == .int(7))
        if case .int(let code)? = reply["error"]?.objectValue?["code"] { return RPCReply(result: nil, error: code) }
        return RPCReply(result: reply["result"]?.objectValue, error: nil)
    }

    /// The text a tool returns; a tool error's message is returned the same way.
    func tool(token: String, _ name: String, _ arguments: [String: SugarbarServer.JSONValue]) async throws -> String {
        let reply = try await rpc(token: token, "tools/call", ["name": .string(name), "arguments": .object(arguments)])
        guard case .array(let content)? = reply.result?["content"], let text = content.first?.objectValue?["text"]?.stringValue else {
            throw UnexpectedStatus(status: .ok, body: "no text from \(name)")
        }
        return text
    }
}

private extension Date {
    var rounded: Date { Date(timeIntervalSince1970: timeIntervalSince1970.rounded()) }
}
