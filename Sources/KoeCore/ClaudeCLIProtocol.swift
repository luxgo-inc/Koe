import Foundation

/// Claude Code の CLI（`claude -p`）を、標準入出力の JSON 行でやり取りする常駐プロセスとして
/// 使うための、引数・入力行・出力行の組み立てと解釈。プロセスの起動は KoeKit 側が行う。
public enum ClaudeCLIProtocol {
    /// 常駐プロセスの起動引数。
    /// - ツールと MCP を外し、設定ファイルと利用者のカスタマイズ（CLAUDE.md・フック・
    ///   プラグイン等）を読ませない:
    ///   整形には不要で、起動が遅くなり、利用者の作業用の指示が整形結果に混ざるため。
    /// - セッションは保存しない: 書き起こしを CLI の履歴に残さないため。
    public static func arguments(systemPrompt: String, model: String) -> [String] {
        [
            "-p",
            "--model", model,
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--system-prompt", systemPrompt,
            "--tools", "",
            "--strict-mcp-config",
            "--setting-sources", "",
            "--safe-mode",
            "--no-session-persistence",
        ]
    }

    /// 1 回分の入力（改行なしの JSON 1 行）。
    public static func inputLine(userMessage: String) throws -> Data {
        let object: [String: Any] = [
            "type": "user",
            "message": ["role": "user", "content": userMessage],
        ]
        return try JSONSerialization.data(withJSONObject: object)
    }

    /// `claude auth status` の出力（JSON）から、サブスクリプションでログインしているかを判定する。
    /// API 課金のログイン・別の提供元（Bedrock 等）・未ログイン・読めない出力は false。
    public static func isSubscriptionLogin(authStatus: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: authStatus) as? [String: Any] else { return false }
        return object["loggedIn"] as? Bool == true
            && object["authMethod"] as? String == "claude.ai"
            && object["apiProvider"] as? String == "firstParty"
    }

    public enum Event: Equatable, Sendable {
        /// 1 回分の応答が終わった。isError なら text はエラーの説明。
        case result(text: String, isError: Bool)
    }

    /// 出力 1 行を解釈する。応答の完了以外の行（初期化・途中経過）は nil。
    public static func parseEvent(line: String) -> Event? {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["type"] as? String == "result" else { return nil }
        let isError = (object["is_error"] as? Bool) ?? ((object["subtype"] as? String) != "success")
        return .result(text: (object["result"] as? String) ?? "", isError: isError)
    }
}
