import Foundation

/// The `/conversation` wire types, shared by the server that encodes them and the iPhone app that
/// decodes them (docs/design/2026-12-25-ios-client.md, "One set of wire types"). They moved here
/// from the server verbatim — the server encodes `/conversation` with a sorted-keys encoder whose
/// bytes the chat's ETag is taken over, so the property names and types are load-bearing: renaming
/// one changes every ETag on the LAN. A field the app reads that an older server might not send
/// is Optional, so an older FleetView's answer still decodes.

/// One before/after pair from an edit tool — the client renders it as a diff.
public struct ConvEdit: Codable, Sendable, Equatable {
    public let old: String
    public let new: String
    public init(old: String, new: String) { self.old = old; self.new = new }
}

/// An image in a transcript line: the line's position and which image of that line it is, counted
/// the way the server's `Conversation.imageBlocks` counts them. Only where it is — the client
/// fetches each from `/conversation/image`, so the poll does not carry megabytes of base64.
public struct ConvImage: Codable, Sendable, Equatable {
    public let at: Double
    public let n: Int
    public let mime: String?
    public init(at: Double, n: Int, mime: String?) { self.at = at; self.n = n; self.mime = mime }
}

/// One normalized message in the conversation view. Both Claude and Codex transcripts are parsed
/// into this shape so the client renders a single, simple format.
public struct ConvMsg: Codable, Sendable, Equatable {
    public let role: String        // "user" | "assistant" | "tool" | "system"
    public let kind: String        // "text" | "thinking" | "tool"
    public var text: String        // message text, or a one-line tool summary
    public var tool: String?       // tool name (kind == "tool")
    public var cat: String?        // terminal | edit | read | search | web | task | other
    public var detail: String?     // tool input detail (when there's nothing better to show)
    public var output: String?     // tool result (truncated)
    public var ok: Bool?           // tool succeeded
    public var ts: String?         // ISO timestamp
    public var sub: Bool           // from a subagent / sidechain
    public var file: String?       // file an edit touched
    public var edits: [ConvEdit]?  // Edit / MultiEdit / Write → rendered as a diff
    public var patch: String?      // Codex apply_patch → already a patch, just colourised
    public var pending: Bool       // tool call with no result yet → still running, or awaiting approval
    public var queued: Bool        // typed mid-turn: a queued_command in the transcript, or else prompt history
    /// Where the message sits in the conversation: the byte offset of the transcript line it came
    /// from, plus a fraction for the second and later message of one line. Positions only grow as
    /// the file does, so a client can keep a message that slid out of the polled window and ask for
    /// the ones before its oldest (`before=`) without overlap or a gap.
    public var at: Double?
    /// Images the message carries — pasted into a prompt, or in a tool's result.
    public var images: [ConvImage]?
    public var trigger: String?    // kind == "compact": "auto" or "manual", when the transcript says
    public var tokens: Int?        // kind == "compact": how full the context was when it ran
    /// A tool call sent without its input and output (`slim=1`): the client fetches them when the
    /// message is expanded. `stat` is the +added/−removed its collapsed row shows for an edit or a patch.
    public var lazy: Bool?
    public var stat: [Int]?

    public init(role: String, kind: String, text: String, tool: String? = nil, cat: String? = nil,
                detail: String? = nil, output: String? = nil, ok: Bool? = nil, ts: String? = nil,
                sub: Bool = false, file: String? = nil, edits: [ConvEdit]? = nil, patch: String? = nil,
                pending: Bool = false, queued: Bool = false, at: Double? = nil, images: [ConvImage]? = nil,
                trigger: String? = nil, tokens: Int? = nil, lazy: Bool? = nil, stat: [Int]? = nil) {
        self.role = role; self.kind = kind; self.text = text; self.tool = tool; self.cat = cat
        self.detail = detail; self.output = output; self.ok = ok; self.ts = ts; self.sub = sub
        self.file = file; self.edits = edits; self.patch = patch; self.pending = pending
        self.queued = queued; self.at = at; self.images = images; self.trigger = trigger
        self.tokens = tokens; self.lazy = lazy; self.stat = stat
    }
}

/// One tappable choice parsed off the agent's on-screen prompt (e.g. "1. Yes"), so a permission
/// request can be answered from the phone with a button instead of guessing a digit.
public struct ConvOption: Codable, Sendable, Equatable {
    public let n: String
    public let label: String
    public init(n: String, label: String) { self.n = n; self.label = label }
}

/// Session-level facts shown around the conversation: which model, what permission mode, how full
/// the context window is, and what (if anything) the agent is blocked on.
public struct ConvInfo: Codable, Sendable, Equatable {
    public var model: String? = nil
    public var permissionMode: String? = nil
    public var contextTokens: Int = 0
    public var contextWindow: Int = 0
    public var status: String? = nil          // terminal status, so the composer can offer Stop while working
    public var shared: Int = 0                // terminals sharing this session (>1 ⇒ same chat by design)
    public var branches: Int = 0              // branch points in the session tree (abandoned attempts)
    public var session: String? = nil         // session id, so it's clear WHICH conversation this is
    public var shell: Bool = false            // no agent conversation — show the pane's scrollback instead
    public var pendingTool: String? = nil     // tool the agent is running or waiting on approval for
    public var pendingText: String? = nil
    public var question: String? = nil        // the prompt line shown on screen
    public var options: [ConvOption] = []     // choices parsed off the screen
    /// Whether anything comes before the first message — what the client asks for with `before=`.
    /// nil from an older FleetView, which has no paging.
    public var more: Bool? = nil
    /// Where the next poll should start (`after=`): the first message here that can still change.
    public var anchor: Double? = nil
    /// The client's anchor was not in the window: this is a fresh start, not more of what it has.
    public var reset: Bool? = nil

    public init(model: String? = nil, permissionMode: String? = nil, contextTokens: Int = 0,
                contextWindow: Int = 0, status: String? = nil, shared: Int = 0, branches: Int = 0,
                session: String? = nil, shell: Bool = false, pendingTool: String? = nil,
                pendingText: String? = nil, question: String? = nil, options: [ConvOption] = [],
                more: Bool? = nil, anchor: Double? = nil, reset: Bool? = nil) {
        self.model = model; self.permissionMode = permissionMode; self.contextTokens = contextTokens
        self.contextWindow = contextWindow; self.status = status; self.shared = shared
        self.branches = branches; self.session = session; self.shell = shell
        self.pendingTool = pendingTool; self.pendingText = pendingText; self.question = question
        self.options = options; self.more = more; self.anchor = anchor; self.reset = reset
    }
}

/// One `/conversation` answer: the window of messages and the session facts around them.
public struct ConvResult: Codable, Sendable, Equatable {
    public var messages: [ConvMsg]
    public var info: ConvInfo
    public init(messages: [ConvMsg], info: ConvInfo) { self.messages = messages; self.info = info }
}

/// One prompt in `GET /conversation?prompts=1` — the chat's prompt wheel, and what rewind picks
/// the `nth` of.
public struct ConvPrompt: Codable, Sendable, Equatable {
    public let at: Double
    public let text: String
    public let ts: String?
    public init(at: Double, text: String, ts: String?) { self.at = at; self.text = text; self.ts = ts }
}

/// The `?prompts=1` answer: every prompt of the conversation with its position, and the session.
public struct ConvPrompts: Codable, Sendable, Equatable {
    public let prompts: [ConvPrompt]
    public let session: String
    public init(prompts: [ConvPrompt], session: String) { self.prompts = prompts; self.session = session }
}

/// What happened to one `/type` — moved here from the server's `Submit.Outcome`, so the app decodes
/// the outcome with the same words the server typed. The raw values are the wire values.
public enum TypeOutcome: String, Codable, CaseIterable, Sendable {
    case typed        // enter=0: text only, by request
    case sent         // Enter pressed, not checked — short text, not an agent pane, or the text never showed up
    case submitted    // checked: the text reached the composer, then left it
    case stuck        // checked: still in the composer after every retry
    case superseded   // another write to this terminal arrived first; stopped checking
}

/// The `/type?wait=1` answer: `{"ok":true,"submit":"submitted"}` and, for a retried send (same
/// `nonce`), `repeat` on top. An older FleetView answers `{"ok":true}` at once — a missing `submit`
/// then means "unknown", not an error.
public struct TypeReply: Codable, Sendable, Equatable {
    public let ok: Bool
    public let submit: TypeOutcome?
    /// Set when this answer is for a retried send (same `nonce`) — the first try's outcome.
    public let `repeat`: Bool?
    public init(ok: Bool, submit: TypeOutcome? = nil, `repeat`: Bool? = nil) {
        self.ok = ok; self.submit = submit; self.`repeat` = `repeat`
    }
}
