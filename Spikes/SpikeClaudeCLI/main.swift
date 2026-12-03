import Foundation
import KoeCore
import KoeKit

// Claude Code の CLI を常駐させた AI整形の所要時間を測る。
// usage: swift run SpikeClaudeCLI [予熱後に待つ秒数] < 1行1文のテキスト
let wait = CommandLine.arguments.dropFirst().first.flatMap(Double.init) ?? 6
let system = RefinementPromptBuilder.systemPrompt(
    instruction: RefinementPromptBuilder.defaultInstruction, glossary: AppSettings.defaultRecognitionHints)
let clock = ContinuousClock()

await ClaudeCLIRefiner.shared.prewarm(systemPrompt: system, model: AppSettings().claudeCLIModel)
try await Task.sleep(for: .seconds(wait))

var index = 0
while let line = readLine(), !line.isEmpty {
    index += 1
    let began = clock.now
    let (text, reason) = await RefinementService().refine(
        line, modelID: "", instruction: RefinementPromptBuilder.defaultInstruction,
        glossary: AppSettings.defaultRecognitionHints, backend: .claudeCLI)
    let elapsed = clock.now - began
    print("\(index): \(elapsed) \(reason.map { "fallback=\($0)" } ?? "ok")\n   → \(text)")
}
await ClaudeCLIRefiner.shared.shutdown()
