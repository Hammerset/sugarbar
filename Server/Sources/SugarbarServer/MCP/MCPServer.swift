import Foundation
import SugarbarCore

struct MCPServer {
    let data: AccountData
    var now: Date = Date()

    static let instructions = """
    Sugarbar holds one adult's type 1 diabetes data (pen therapy: rapid-acting bolus, long-acting basal): CGM glucose in mmol/L, \
    insulin Doses in units, Meals in grams of carbs. Start with `summary` for anything about dosing. Times are local to the \
    user's time zone unless a tool says otherwise; inputs take ISO 8601 (with or without an offset) or a date. \
    Pen Doses appear only after the pen is scanned in Sugarbar or synced to Glooko; a manual Dose stands in until then and is dropped once its pen Dose arrives. \
    Writing tools change the user's real records on every device and in Glooko: only log what the user asked to log. \
    Therapy settings and calibration proposals are read-only here: `propose_therapy_settings` only proposes a carb ratio or \
    insulin sensitivity, and the user approves or rejects it in the app. \
    Sugarbar also remembers the user's foods (`search_foods`, with nutrients and how glucose went after them) and context such as \
    illness or exercise (`get_context`). Look a food up before asking for its nutrients or estimating a dose for it. \
    \(personalTextNotice)
    """

    func handle(method: String, params: [String: JSONValue]) async throws -> JSONValue {
        switch method {
        case "initialize":
            let requested = params["protocolVersion"]?.stringValue ?? ""
            return .object([
                "protocolVersion": .string(MCPTransport.supportedVersions.contains(requested) ? requested : MCPTransport.supportedVersions[0]),
                "capabilities": .object(["tools": .object(["listChanged": .bool(false)])]),
                "serverInfo": .object(["name": .string("sugarbar"), "version": .string("1.0.0")]),
                "instructions": .string(Self.instructions),
            ])
        case "ping":
            return .object([:])
        case "tools/list":
            return .object(["tools": .array(MCPTools.all.map(\.definition))])
        case "tools/call":
            guard let name = params["name"]?.stringValue, let tool = MCPTools.all.first(where: { $0.name == name }) else {
                throw RPCError(code: -32602, message: "Unknown tool \(params["name"]?.stringValue ?? "")")
            }
            let arguments = ToolArguments(params["arguments"]?.objectValue ?? [:])
            do {
                let text = try await tool.run(ToolContext(data: data, now: now), arguments)
                return .object(["content": .array([.object(["type": .string("text"), "text": .string(text)])])])
            } catch let error as ToolError {
                return .object([
                    "content": .array([.object(["type": .string("text"), "text": .string(error.message)])]),
                    "isError": .bool(true),
                ])
            }
        default:
            throw RPCError(code: -32601, message: "Method not found: \(method)")
        }
    }
}

struct ToolError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

struct ToolContext: Sendable {
    let data: AccountData
    let now: Date
}

struct MCPTool: Sendable {
    let name: String
    let title: String
    let description: String
    let properties: [String: JSONValue]
    var required: [String] = []
    var readOnly = true
    var destructive = false
    let run: @Sendable (ToolContext, ToolArguments) async throws -> String

    var definition: JSONValue {
        .object([
            "name": .string(name),
            "title": .string(title),
            "description": .string(description),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object(properties),
                "required": .array(required.map(JSONValue.string)),
                "additionalProperties": .bool(false),
            ]),
            "annotations": .object([
                "title": .string(title),
                "readOnlyHint": .bool(readOnly),
                "destructiveHint": .bool(destructive),
                "idempotentHint": .bool(readOnly),
                "openWorldHint": .bool(false),
            ]),
        ])
    }
}

enum Schema {
    static func string(_ description: String, enum values: [String]? = nil) -> JSONValue {
        var schema: [String: JSONValue] = ["type": .string("string"), "description": .string(description)]
        if let values { schema["enum"] = .array(values.map(JSONValue.string)) }
        return .object(schema)
    }

    static func number(_ description: String) -> JSONValue {
        .object(["type": .string("number"), "description": .string(description)])
    }

    static func array(_ description: String, of items: JSONValue) -> JSONValue {
        .object(["type": .string("array"), "description": .string(description), "items": items])
    }

    static func object(_ properties: [String: JSONValue], required: [String]) -> JSONValue {
        .object([
            "type": .string("object"), "properties": .object(properties),
            "required": .array(required.map(JSONValue.string)), "additionalProperties": .bool(false),
        ])
    }

    static func boolean(_ description: String) -> JSONValue {
        .object(["type": .string("boolean"), "description": .string(description)])
    }
}
