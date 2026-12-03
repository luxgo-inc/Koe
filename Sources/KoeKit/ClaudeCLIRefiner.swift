#if os(macOS)
import Foundation
import KoeCore

/// Claude Code の CLI を 1 本起動したままにして、AI整形の依頼を流す。
///
/// 毎回 `claude -p` を起動すると 1 回 10 秒前後かかる（ほとんどが CLI の起動時間）。
/// 起動したままのプロセスへ JSON 行で送れば 1〜2 秒で返る（2026-12-04 実測）。
/// - 1 プロセスが受ける依頼は 1 回だけ。同じプロセスに続けて送ると前の書き起こしが会話の
///   文脈に残り、別の文書・別の相手向けの整形に混ざり得るため、依頼が終わるたびに捨てて
///   次のプロセスを起動しておく（起動は次の録音の間に済む）。
/// - システムプロンプトは起動時に決まるので、変わったらプロセスを作り直す。
public actor ClaudeCLIRefiner {
    public static let shared = ClaudeCLIRefiner()

    public enum Failure: Error, Equatable, Sendable {
        /// `claude` コマンドが見つからない
        case notFound
        /// 起動できない・途中で終了した
        case unavailable
        /// 前の依頼がまだ終わっていない
        case busy
        case timeout
        /// CLI がエラーを返した（未ログイン・利用枠の上限など）
        case cliError

        public var reason: String {
            switch self {
            case .notFound: "claude_not_found"
            case .unavailable: "claude_unavailable"
            case .busy: "claude_busy"
            case .timeout: "timeout"
            case .cliError: "claude_error"
            }
        }
    }

    private struct Session {
        let id = UUID()
        let systemPrompt: String
        let model: String
        let process: Process
        let input: FileHandle
        /// 依頼を送ったか（送ったプロセスは使い回さない）
        var used = false
    }

    private struct Pending {
        let id: UUID
        let continuation: CheckedContinuation<Result<String, Failure>, Never>
    }

    private var session: Session?
    private var pending: Pending?
    private var executable: URL?
    public init() {
        // 終了済みのプロセスへ書いたとき、SIGPIPE でアプリごと落ちないようにする
        // （無視すると書き込みは EPIPE のエラーになり、呼び出し側で扱える）。
        signal(SIGPIPE, SIG_IGN)
    }

    /// 次の依頼が起動を待たずに済むよう、プロセスを用意しておく。
    public func prewarm(systemPrompt: String, model: String) {
        // 依頼の途中でプロセスを差し替えない
        guard pending == nil else { return }
        _ = try? ensureSession(systemPrompt: systemPrompt, model: model)
    }

    /// 起動中のプロセスを止める（経路を API に戻したとき用）。
    public func shutdown() {
        discardSession()
    }

    public func refine(
        systemPrompt: String, userMessage: String, model: String, timeout: Duration
    ) async -> Result<String, Failure> {
        guard pending == nil else { return .failure(.busy) }
        let input: FileHandle
        var line: Data
        do {
            input = try ensureSession(systemPrompt: systemPrompt, model: model).input
            line = try ClaudeCLIProtocol.inputLine(userMessage: userMessage)
            line.append(0x0A)
        } catch let failure as Failure {
            return .failure(failure)
        } catch {
            return .failure(.unavailable)
        }
        session?.used = true
        let requestID = UUID()
        let payload = line
        let result = await withCheckedContinuation { continuation in
            pending = Pending(id: requestID, continuation: continuation)
            // 時間切れの計時は送信より前に始める。長い入力（会議の全文）はパイプの容量を超え、
            // CLI が読まなければ書き込みが止まる。書き込みは actor の外で行い、時間切れで
            // プロセスを止めれば書き込みもエラーで抜ける。
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.expire(requestID)
            }
            Task.detached { [weak self] in
                do {
                    try input.write(contentsOf: payload)
                } catch {
                    await self?.sendFailed(requestID, error: error)
                }
            }
        }
        // 使ったプロセスは捨て、次の依頼のために新しいものを起動しておく
        discardSession()
        if result != .failure(.notFound) {
            _ = try? ensureSession(systemPrompt: systemPrompt, model: model)
        }
        return result
    }

    // MARK: - プロセス

    private func ensureSession(systemPrompt: String, model: String) throws -> Session {
        if let session, session.systemPrompt == systemPrompt, session.model == model, session.process.isRunning,
           !session.used {
            return session
        }
        discardSession()
        guard let executable = executable ?? Self.locateExecutable() else {
            throw Failure.notFound
        }
        self.executable = executable

        let process = Process()
        process.executableURL = executable
        process.arguments = ClaudeCLIProtocol.arguments(systemPrompt: systemPrompt, model: model)
        process.environment = Self.environment(for: executable)
        process.currentDirectoryURL = Self.workingDirectory()
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            KoeLog.error("Claude CLI を起動できません: \(error.localizedDescription)")
            // 場所が変わったかもしれないので、次回は探し直す
            self.executable = nil
            throw Failure.unavailable
        }
        let created = Session(systemPrompt: systemPrompt, model: model, process: process, input: input.fileHandleForWriting)
        session = created
        let sessionID = created.id
        let reader = output.fileHandleForReading
        Task.detached { [weak self] in
            do {
                for try await line in reader.bytes.lines {
                    await self?.receive(line, from: sessionID)
                }
            } catch {}
            await self?.sessionEnded(sessionID)
        }
        return created
    }

    private func discardSession() {
        guard let old = session else { return }
        session = nil
        try? old.input.close()
        if old.process.isRunning { old.process.terminate() }
        finish(.failure(.unavailable))
    }

    private func receive(_ line: String, from sessionID: UUID) {
        guard session?.id == sessionID,
              case .result(let text, let isError)? = ClaudeCLIProtocol.parseEvent(line: line) else { return }
        if isError {
            // text は CLI のエラー文（「ログインしてください」等）で、書き起こしは含まない
            KoeLog.error("Claude CLI がエラーを返しました: \(text.prefix(200))")
            finish(.failure(.cliError))
        } else {
            finish(.success(text))
        }
    }

    private func sendFailed(_ requestID: UUID, error: Error) {
        guard pending?.id == requestID else { return }
        KoeLog.error("Claude CLI への送信に失敗: \(error.localizedDescription)")
        finish(.failure(.unavailable))
    }

    private func sessionEnded(_ sessionID: UUID) {
        guard session?.id == sessionID else { return }
        session = nil
        finish(.failure(.unavailable))
    }

    private func expire(_ requestID: UUID) {
        guard pending?.id == requestID else { return }
        finish(.failure(.timeout))
        discardSession()
    }

    private func finish(_ result: Result<String, Failure>) {
        guard let waiting = pending else { return }
        pending = nil
        waiting.continuation.resume(returning: result)
    }

    // MARK: - 実行環境

    /// GUI アプリの PATH にはシェルの設定が反映されないため、よくある置き場所を見てから、
    /// ログインシェルに問い合わせる。
    static func locateExecutable() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".local/bin/claude"),
            home.appendingPathComponent(".claude/local/claude"),
            URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
            URL(fileURLWithPath: "/usr/local/bin/claude"),
        ]
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) {
            return found
        }
        guard let path = askLoginShell(interactive: false) ?? askLoginShell(interactive: true),
              FileManager.default.isExecutableFile(atPath: path) else { return nil }
        // バージョン管理ツールがシェルごとに作る一時的なリンク（シェルを閉じると消える）を
        // 掴まないよう、ディレクトリは実体へ解決する。ファイル名は解決しない
        // （Node 製の CLI は同じディレクトリの node を使うため、bin の場所を保つ）。
        let url = URL(fileURLWithPath: path)
        let directory = url.deletingLastPathComponent().resolvingSymlinksInPath()
        return directory.appendingPathComponent(url.lastPathComponent)
    }

    /// interactive: 対話シェル用の設定（.zshrc など）でだけ PATH を足している環境向け。
    /// ログインシェルで見つからなかったときに試す。
    private static func askLoginShell(interactive: Bool) -> String? {
        let shell = getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) } ?? "/bin/zsh"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = (interactive ? ["-l", "-i"] : ["-l"]) + ["-c", "command -v claude"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        // シェルの設定が固まっても待ち続けない
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline { usleep(50_000) }
        if process.isRunning {
            process.terminate()
            return nil
        }
        let data = (try? output.fileHandleForReading.readToEnd()) ?? nil
        return data.flatMap { String(data: $0, encoding: .utf8) }?
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .last { $0.hasPrefix("/") }
    }

    private static func environment(for executable: URL) -> [String: String] {
        // 親の環境は引き継がず、必要なものだけ渡す。この経路はサブスクリプションの利用枠を
        // 使うためのもので、API キーや別の提供元（Bedrock / Vertex 等）・接続先を指す変数が
        // 環境にあると、CLI がそちらへ書き起こしを送って従量課金になるため。
        let inherited = ProcessInfo.processInfo.environment
        var environment: [String: String] = [:]
        for name in ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE"] {
            environment[name] = inherited[name]
        }
        let directory = executable.deletingLastPathComponent().path
        environment["PATH"] = [directory, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
            .joined(separator: ":")
        // 整形に考え込む時間は要らない（応答が遅くなる）
        environment["MAX_THINKING_TOKENS"] = "0"
        return environment
    }

    /// 作業ディレクトリは空の専用フォルダにする（プロジェクトの CLAUDE.md 等を拾わせない）。
    private static func workingDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("koe-claude-cli", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
#endif
