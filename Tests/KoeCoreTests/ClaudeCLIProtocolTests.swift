import Foundation
import Testing
@testable import KoeCore

@Suite struct ClaudeCLIProtocolTests {
    @Test func 起動引数はツールと設定の読み込みを外す() {
        let args = ClaudeCLIProtocol.arguments(systemPrompt: "整形して", model: "haiku")
        #expect(args.first == "-p")
        #expect(pair(args, "--model") == "haiku")
        #expect(pair(args, "--system-prompt") == "整形して")
        #expect(pair(args, "--tools") == "")
        #expect(pair(args, "--setting-sources") == "")
        #expect(pair(args, "--input-format") == "stream-json")
        #expect(pair(args, "--output-format") == "stream-json")
        #expect(args.contains("--no-session-persistence"))
        #expect(args.contains("--strict-mcp-config"))
        #expect(args.contains("--safe-mode"))
    }

    @Test func 入力は改行を含まないJSON1行になる() throws {
        let data = try ClaudeCLIProtocol.inputLine(userMessage: "1行目\n2行目 \"引用\"")
        #expect(!data.contains(0x0A))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["type"] as? String == "user")
        let message = try #require(json["message"] as? [String: Any])
        #expect(message["role"] as? String == "user")
        #expect(message["content"] as? String == "1行目\n2行目 \"引用\"")
    }

    @Test func 完了行から結果を取り出す() {
        let line = #"{"type":"result","subtype":"success","is_error":false,"result":"整形後です。"}"#
        #expect(ClaudeCLIProtocol.parseEvent(line: line) == .result(text: "整形後です。", isError: false))
    }

    @Test func エラーの完了行はエラーとして返す() {
        let line = #"{"type":"result","subtype":"success","is_error":true,"result":"Please run /login"}"#
        #expect(ClaudeCLIProtocol.parseEvent(line: line) == .result(text: "Please run /login", isError: true))
        let noFlag = #"{"type":"result","subtype":"error_during_execution"}"#
        #expect(ClaudeCLIProtocol.parseEvent(line: noFlag) == .result(text: "", isError: true))
    }

    @Test func 完了以外の行は無視する() {
        #expect(ClaudeCLIProtocol.parseEvent(line: #"{"type":"system","subtype":"init"}"#) == nil)
        #expect(ClaudeCLIProtocol.parseEvent(line: #"{"type":"assistant","message":{}}"#) == nil)
        #expect(ClaudeCLIProtocol.parseEvent(line: "JSONではない行") == nil)
        #expect(ClaudeCLIProtocol.parseEvent(line: "") == nil)
    }

    @Test func サブスクリプションのログインだけを通す() {
        func status(_ json: String) -> Bool {
            ClaudeCLIProtocol.isSubscriptionLogin(authStatus: Data(json.utf8))
        }
        #expect(status(#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty"}"#))
        #expect(!status(#"{"loggedIn":true,"authMethod":"console","apiProvider":"firstParty"}"#))
        #expect(!status(#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"bedrock"}"#))
        #expect(!status(#"{"loggedIn":false}"#))
        #expect(!status("Not logged in"))
        #expect(!status(""))
    }

    private func pair(_ args: [String], _ flag: String) -> String? {
        guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
        return args[index + 1]
    }
}

@Suite struct RefinementValidationTests {
    @Test func 前後の空白を落として返す() {
        #expect(RefinementResponseParser.validate(text: "  整形後です。\n", original: "えーと整形後です")
            == .refined("整形後です。"))
    }

    @Test func 空と大幅改変はフォールバック() {
        #expect(RefinementResponseParser.validate(text: " \n", original: "テスト") == .fallback(reason: "empty"))
        let original = String(repeating: "あ", count: 30)
        #expect(RefinementResponseParser.validate(text: "短い", original: original)
            == .fallback(reason: "length_anomaly"))
    }
}

@Suite struct RefinementBackendSettingsTests {
    @Test func 経路は既定がAPIで保存して読み戻せる() throws {
        let suite = "koe-backend-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        #expect(settings.refinementBackend == .api)
        settings.refinementBackend = .claudeCLI
        #expect(AppSettings(defaults: defaults).refinementBackend == .claudeCLI)
        defaults.set("unknown", forKey: "refinementBackend")
        #expect(settings.refinementBackend == .api)
        #expect(settings.claudeCLIModel == "haiku")
        settings.claudeCLIModel = " sonnet "
        #expect(settings.claudeCLIModel == "sonnet")
        settings.claudeCLIModel = ""
        #expect(settings.claudeCLIModel == "haiku")
    }
}
