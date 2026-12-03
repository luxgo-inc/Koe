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
        /// CLI のログインがサブスクリプションではない（未ログイン・API 課金・別の提供元）
        case notSubscription

        public var reason: String {
            switch self {
            case .notFound: "claude_not_found"
            case .unavailable: "claude_unavailable"
            case .busy: "claude_busy"
            case .timeout: "timeout"
            case .cliError: "claude_error"
            case .notSubscription: "claude_not_subscription"
            }
        }
    }

    private struct Session {
        let id = UUID()
        let systemPrompt: String
        let model: String
        let process: Process
        let input: FileHandle
        /// このプロセスに送った依頼（送ったプロセスは使い回さない）
        var requestID: UUID?
    }

    private struct Pending {
        let id: UUID
        let continuation: CheckedContinuation<Result<String, Failure>, Never>
    }

    private var session: Session?
    private var pending: Pending?
    private var executable: URL?
    private var resolution: Task<Result<URL, Failure>, Never>?
    private var failedResolution: (failure: Failure, until: ContinuousClock.Instant)?
    /// shutdown() された後か（依頼の後始末で勝手に起動し直さないため）
    private var stopped = false
    public init() {
        // 終了済みのプロセスへ書いたとき、SIGPIPE でアプリごと落ちないようにする
        // （無視すると書き込みは EPIPE のエラーになり、呼び出し側で扱える）。
        signal(SIGPIPE, SIG_IGN)
    }

    /// 次の依頼が起動を待たずに済むよう、プロセスを用意しておく。
    public func prewarm(systemPrompt: String, model: String) async {
        stopped = false
        guard case .success(let executable) = await resolveExecutable() else { return }
        // 依頼の途中でプロセスを差し替えない。探している間に止められていたら起動しない
        guard pending == nil, !stopped else { return }
        _ = try? ensureSession(executable: executable, systemPrompt: systemPrompt, model: model)
    }

    /// 起動中のプロセスを止める（経路を API に戻したとき用）。
    public func shutdown() {
        stopped = true
        discardSession()
    }

    public func refine(
        systemPrompt: String, userMessage: String, model: String, timeout: Duration
    ) async -> Result<String, Failure> {
        guard pending == nil else { return .failure(.busy) }
        stopped = false
        let requestID = UUID()
        let result = await withCheckedContinuation { continuation in
            pending = Pending(id: requestID, continuation: continuation)
            // 時間切れの計時は、claude の探索・起動・送信のどれよりも前に始める。
            // どこで止まっても、呼び出し側は時間内に原文へフォールバックできる。
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.expire(requestID)
            }
            Task { [weak self] in
                await self?.send(requestID, systemPrompt: systemPrompt, userMessage: userMessage, model: model)
            }
        }
        // 使ったプロセスは捨て、次の依頼のために新しいものを起動しておく。
        // ここへ戻るまでに別の依頼が始まっていたら、そのプロセスには触らない。
        if session?.requestID == requestID { discardSession() }
        if !stopped, pending == nil, let executable {
            _ = try? ensureSession(executable: executable, systemPrompt: systemPrompt, model: model)
        }
        return result
    }

    private func send(_ requestID: UUID, systemPrompt: String, userMessage: String, model: String) async {
        let resolved = await resolveExecutable()
        // 探している間に時間切れになっていたら何もしない
        guard pending?.id == requestID else { return }
        do {
            let input = try ensureSession(
                executable: resolved.get(), systemPrompt: systemPrompt, model: model).input
            session?.requestID = requestID
            var payload = try ClaudeCLIProtocol.inputLine(userMessage: userMessage)
            payload.append(0x0A)
            let line = payload
            // 長い入力（会議の全文）はパイプの容量を超え、CLI が読まなければ書き込みが止まる。
            // 書き込みは actor の外で行い、時間切れでプロセスを止めれば書き込みもエラーで抜ける。
            Task.detached { [weak self] in
                do {
                    try input.write(contentsOf: line)
                } catch {
                    await self?.sendFailed(requestID, error: error)
                }
            }
        } catch let failure as Failure {
            finish(.failure(failure))
        } catch {
            finish(.failure(.unavailable))
        }
    }

    // MARK: - claude コマンドの確認

    /// claude の場所とログイン方式の確認。シェルや CLI を起動して待つので actor の外で行い、
    /// 結果を覚えておく（見つからない・使えないときは、しばらく探し直さない）。
    private func resolveExecutable() async -> Result<URL, Failure> {
        if let executable { return .success(executable) }
        if let failed = failedResolution, ContinuousClock.now < failed.until {
            return .failure(failed.failure)
        }
        let task = resolution ?? Task.detached { Self.resolve() }
        resolution = task
        let result = await task.value
        resolution = nil
        switch result {
        case .success(let url):
            executable = url
            failedResolution = nil
        case .failure(let failure):
            KoeLog.error("Claude CLI を使えません: \(failure.reason)")
            failedResolution = (failure, ContinuousClock.now + .seconds(60))
        }
        return result
    }

    private static func resolve() -> Result<URL, Failure> {
        guard let url = locateExecutable() else { return .failure(.notFound) }
        // この経路はサブスクリプションの利用枠を使うためのもの。CLI が API 課金のログイン
        // （Console）や別の提供元になっていたら、書き起こしを送る前にやめる。
        let status = run(url, arguments: ["auth", "status"], environment: environment(for: url))
        guard let status, ClaudeCLIProtocol.isSubscriptionLogin(authStatus: status) else {
            return .failure(.notSubscription)
        }
        return .success(url)
    }

    // MARK: - プロセス

    private func ensureSession(executable: URL, systemPrompt: String, model: String) throws -> Session {
        if let session, session.systemPrompt == systemPrompt, session.model == model, session.process.isRunning,
           session.requestID == nil {
            return session
        }
        discardSession()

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
        guard let current = session, current.id == sessionID,
              let requestID = current.requestID, pending?.id == requestID,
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
        let arguments = (interactive ? ["-l", "-i"] : ["-l"]) + ["-c", "command -v claude"]
        let output = run(URL(fileURLWithPath: shell), arguments: arguments, environment: nil)
        return output.flatMap { String(data: $0, encoding: .utf8) }?
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .last { $0.hasPrefix("/") }
    }

    /// 短いコマンドを実行して標準出力を返す。5 秒で終わらなければ止めて nil
    /// （シェルの設定や CLI が固まっても待ち続けない）。
    private static func run(_ executable: URL, arguments: [String], environment: [String: String]?) -> Data? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline { usleep(50_000) }
        if process.isRunning {
            process.terminate()
            return nil
        }
        return (try? output.fileHandleForReading.readToEnd()) ?? nil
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
