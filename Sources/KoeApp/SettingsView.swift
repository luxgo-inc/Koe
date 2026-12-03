import AppKit
import KoeCore
import KoeKit
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @Bindable var controller: RecordingController
    @State private var apiKey: String = KeychainStore.loadAPIKey() ?? ""
    @State private var modelID: String = AppSettings().modelID
    @State private var claudeCLIModel: String = AppSettings().claudeCLIModel
    @State private var refinementBackend: AppSettings.RefinementBackend = AppSettings().refinementBackend
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var rules: [EditableRule] = ReplacementDictionary
        .load(from: RecordingController.replacementsURL).rules.map(EditableRule.init)
    @State private var selectedRuleID: UUID?
    @State private var presetStore: PromptPresetStore?
    @State private var selectedPresetID: UUID?
    /// プリセット編集の下書き。IME変換中に @State(presetStore) をキーストローク毎に
    /// 丸ごと差し替えると合成中の未確定文字がリセットされるため、確定タイミング
    /// （onSubmit / onDisappear / 選択切替 / 追加・削除）でのみ presetStore へ反映する。
    @State private var presetNameDraft: String = ""
    @State private var presetInstructionDraft: String = ""
    @State private var inputDevices: [AudioRecorder.InputDevice] = AudioRecorder.availableInputDevices()
    // AppSettings の nonmutating setter は Observation に変更を通知しないため、
    // 選択表示は UserDefaults の更新を監視する。
    @AppStorage("inputDeviceUID") private var inputDeviceUID = ""
    /// ヒント語の下書き（1行1語）。IME の未確定文字を壊さないよう、保存はタブを離れる時と
    /// 保存ボタンでのみ行う（プリセット編集と同じ理由）。
    @State private var hintsDraft: String = AppSettings().recognitionHints.joined(separator: "\n")

    var body: some View {
        TabView {
            generalTab.tabItem { Label("一般", systemImage: "gear") }
            aiTab.tabItem { Label("AI整形", systemImage: "wand.and.stars") }
            replacementTab.tabItem { Label("置換辞書", systemImage: "arrow.left.arrow.right") }
            hintsTab.tabItem { Label("用語リスト", systemImage: "text.badge.checkmark") }
        }
        .frame(width: 560, height: 500)
        .onAppear {
            presetStore = controller.loadPresetStore()
            selectedPresetID = presetStore?.selectedID
            loadPresetDrafts(for: selectedPresetID)
        }
    }

    // MARK: - 一般タブ

    private var generalTab: some View {
        Form {
            Section("ホットキー") {
                KeyCaptureField(
                    label: "素のまま録音",
                    keyCode: Binding(
                        get: { controller.settings.rawHotkeyCode },
                        set: { controller.settings.rawHotkeyCode = $0; controller.reloadHotkeys() }),
                    conflictCodes: [controller.settings.refinedHotkeyCode, controller.settings.referenceHotkeyCode])
                KeyCaptureField(
                    label: "AI整形録音",
                    keyCode: Binding(
                        get: { controller.settings.refinedHotkeyCode },
                        set: { controller.settings.refinedHotkeyCode = $0; controller.reloadHotkeys() }),
                    conflictCodes: [controller.settings.rawHotkeyCode, controller.settings.referenceHotkeyCode])
                KeyCaptureField(
                    label: "参考音声の録音",
                    keyCode: Binding(
                        get: { controller.settings.referenceHotkeyCode },
                        set: { controller.settings.referenceHotkeyCode = $0; controller.reloadHotkeys() }),
                    conflictCodes: [controller.settings.rawHotkeyCode, controller.settings.refinedHotkeyCode])
                Text("ボタンを押してキーを入力してください。Escで中止、他のホットキーと同じキーは無効です。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("入力マイク") {
                Picker("録音に使うマイク", selection: Binding(
                    get: { inputDeviceUID },
                    set: { controller.setInputDevice(uid: $0.isEmpty ? nil : $0) })) {
                    Text("システム設定に従う").tag("")
                    ForEach(inputDevices) { device in
                        Text(device.name).tag(device.uid)
                    }
                    // 固定したマイクが未接続でも選択状態を表示できるようにする
                    if !inputDeviceUID.isEmpty,
                       !inputDevices.contains(where: { $0.uid == inputDeviceUID }) {
                        Text("未接続のマイク").tag(inputDeviceUID)
                    }
                }
                Button("一覧を更新") { inputDevices = AudioRecorder.availableInputDevices() }
                Text("固定すると、Bluetooth イヤホンの接続などでシステムの入力が切り替わっても、選んだマイクで録音します。未接続のときはシステム設定のマイクを使い、通知でお知らせします。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("参考音声") {
                LabeledContent("保存先") {
                    HStack {
                        Text(controller.settings.referenceRecordingsDirectory.path(percentEncoded: false))
                            .font(.caption).lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        Button("選択…") { chooseReferenceDirectory() }
                        Button("開く") {
                            let dir = controller.settings.referenceRecordingsDirectory
                            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(dir)
                        }
                    }
                }
                Toggle("前後の無音を切る（0.3秒は残す）", isOn: Binding(
                    get: { controller.settings.referenceTrimSilence },
                    set: { controller.settings.referenceTrimSilence = $0 }))
                Picker("保存後", selection: Binding(
                    get: { controller.settings.referenceDelivery },
                    set: { controller.settings.referenceDelivery = $0 })) {
                    Text("WAV のパスを入力欄に挿入する").tag(AppSettings.ReferenceDelivery.insert)
                    Text("クリップボードにコピーするだけ").tag(AppSettings.ReferenceDelivery.clipboardOnly)
                }
                Text("参考音声の録音（既定 F11）は、1文を入力マイクのサンプルレートのままモノラル 24bit WAV で保存し、同名の .json に書き起こしを添えます。AI整形・置換辞書は通しません。上の「入力マイク」の固定はこのモードにも効きます。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("履歴") {
                Toggle("確定テキストをログに残す（平文保存に注意）", isOn: Binding(
                    get: { controller.settings.historyEnabled },
                    set: { controller.settings.historyEnabled = $0 }))
            }
            Section("会議録音") {
                Toggle("話者分離（相手を「話者1」「話者2」…に分ける）", isOn: Binding(
                    get: { controller.settings.diarizationEnabled },
                    set: { controller.settings.diarizationEnabled = $0 }))
                Text("Zoom / Google Meet などのリモート会議で、システム音声に含まれる複数の相手をオンデバイスで自動判別します。OFF時は従来どおり「相手」ラベルになります。初回のみ判別モデルのダウンロードが走ります。")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("音声も保存する", isOn: Binding(
                    get: { controller.settings.meetingAudioSaveEnabled },
                    set: { controller.settings.meetingAudioSaveEnabled = $0 }))
                Text("議事録の隣に、マイク（-mic.wav）とシステム音声（-system.wav）を無圧縮 WAV で保存します。外部には送りません。30分でおよそ 260MB（48kHz・1系統あたり）。会議の音声は議事録より機密性が高いので、相手の同意を得て、不要になったら削除してください。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("起動") {
                Toggle("ログイン時に起動", isOn: Binding(
                    get: { launchAtLogin },
                    set: { newValue in
                        launchAtLogin = newValue
                        if newValue {
                            try? SMAppService.mainApp.register()
                        } else {
                            try? SMAppService.mainApp.unregister()
                        }
                    }))
                Toggle("異常終了したら自動で再起動する", isOn: Binding(
                    get: { controller.settings.autoRestartEnabled },
                    set: { controller.settings.autoRestartEnabled = $0 }))
                Text("クラッシュやメモリ不足で落ちたときだけ再起動します（「Koe を終了」での終了では再起動しません）。次回起動から反映されます。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            inputDevices = AudioRecorder.availableInputDevices()
        }
    }

    private func chooseReferenceDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = controller.settings.referenceRecordingsDirectory
        panel.prompt = "この場所に保存"
        NSApp.activate()
        if panel.runModal() == .OK, let url = panel.url {
            controller.settings.referenceRecordingsDirectory = url
        }
    }

    // MARK: - AI整形タブ

    private var aiTab: some View {
        Form {
            Section("AI整形") {
                Toggle("AI整形を有効にする", isOn: Binding(
                    get: { controller.settings.aiRefinementEnabled },
                    set: {
                        controller.settings.aiRefinementEnabled = $0
                        controller.prewarmRefinement()
                    }))
                Picker("経路", selection: $refinementBackend) {
                    Text("Anthropic API（API キー・従量課金）").tag(AppSettings.RefinementBackend.api)
                    Text("Claude Code（サブスクリプションの利用枠）").tag(AppSettings.RefinementBackend.claudeCLI)
                }
                .onChange(of: refinementBackend) { _, newValue in
                    controller.settings.refinementBackend = newValue
                    if newValue == .api {
                        Task { await ClaudeCLIRefiner.shared.shutdown() }
                    }
                    controller.prewarmRefinement()
                }
                switch refinementBackend {
                case .api:
                    SecureField("Anthropic API キー", text: $apiKey)
                        .onSubmit { KeychainStore.saveAPIKey(apiKey) }
                    Button("APIキーを保存") { KeychainStore.saveAPIKey(apiKey) }
                    TextField("モデルID", text: $modelID)
                        .onSubmit {
                            controller.settings.modelID = modelID
                        }
                case .claudeCLI:
                    TextField("モデル（haiku / sonnet など）", text: $claudeCLIModel)
                        .onSubmit {
                            controller.settings.claudeCLIModel = claudeCLIModel
                            controller.prewarmRefinement()
                        }
                    Text("このMacにインストール済みでログイン済みの claude コマンドを使います。API キーは使いません。Koe の起動中は claude のプロセスが1つ常駐します。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Section("プリセット") {
                if let store = presetStore {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading) {
                            List(store.presets, selection: $selectedPresetID) { preset in
                                Text(preset.name).tag(preset.id)
                            }
                            .frame(width: 160, height: 200)
                            .onChange(of: selectedPresetID) { oldValue, newValue in
                                commitPresetDraft(for: oldValue)
                                loadPresetDrafts(for: newValue)
                            }
                            HStack {
                                Button("追加") { addPreset() }
                                Button("削除") { removeSelectedPreset() }
                                    .disabled(store.presets.count <= 1 || selectedPresetID == nil)
                            }
                        }
                        if let selectedID = selectedPresetID,
                           store.presets.contains(where: { $0.id == selectedID }) {
                            VStack(alignment: .leading, spacing: 6) {
                                TextField("名前", text: $presetNameDraft)
                                    .onSubmit { commitPresetDraft(for: selectedID) }
                                Text("本文")
                                    .font(.caption).foregroundStyle(.secondary)
                                TextEditor(text: $presetInstructionDraft)
                                    .frame(minHeight: 140)
                                    .border(Color.gray.opacity(0.3))
                            }
                        } else {
                            Text("プリセットを選択してください")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Picker("使用中プリセット", selection: Binding(
                        get: { controller.settings.selectedPresetID.flatMap(UUID.init(uuidString:)) ?? store.selectedID },
                        set: { newValue in
                            controller.settings.selectedPresetID = newValue.uuidString
                            presetStore?.selectedID = newValue
                        })) {
                        ForEach(store.presets) { preset in
                            Text(preset.name).tag(preset.id)
                        }
                    }
                } else {
                    ProgressView()
                }
            }
        }
        .formStyle(.grouped)
        .onDisappear { commitPresetDraft(for: selectedPresetID) }
    }

    private func addPreset() {
        guard var store = presetStore else { return }
        commitPresetDraft(for: selectedPresetID)
        let new = store.add(name: "新しいプリセット", instruction: "")
        presetStore = store
        selectedPresetID = new.id
        loadPresetDrafts(for: new.id)
        try? store.save(to: RecordingController.presetsURL)
    }

    private func removeSelectedPreset() {
        guard var store = presetStore, let id = selectedPresetID else { return }
        store.remove(id: id)
        presetStore = store
        selectedPresetID = store.selectedID
        controller.settings.selectedPresetID = store.selectedID.uuidString
        loadPresetDrafts(for: store.selectedID)
        try? store.save(to: RecordingController.presetsURL)
    }

    private func updatePreset(id: UUID, mutate: (inout PromptPreset) -> Void) {
        guard var store = presetStore,
              var preset = store.presets.first(where: { $0.id == id }) else { return }
        mutate(&preset)
        store.update(preset)
        presetStore = store
        try? store.save(to: RecordingController.presetsURL)
    }

    /// 選択中プリセットの下書き（presetNameDraft / presetInstructionDraft）を読み込む。
    /// キーストローク毎ではなく、選択変更・追加・削除・onAppear のタイミングでのみ呼ぶ。
    private func loadPresetDrafts(for id: UUID?) {
        guard let id, let preset = presetStore?.presets.first(where: { $0.id == id }) else {
            presetNameDraft = ""
            presetInstructionDraft = ""
            return
        }
        presetNameDraft = preset.name
        presetInstructionDraft = preset.instruction
    }

    /// 下書きを presetStore へ反映して保存する。onSubmit / 選択切替 / タブを離れる時に呼ぶ。
    /// IME変換中の per-keystroke 保存で presetStore を丸ごと差し替えると未確定文字が
    /// リセットされてしまうため、確定タイミングでのみ呼ぶこと。
    private func commitPresetDraft(for id: UUID?) {
        guard let id else { return }
        updatePreset(id: id) {
            $0.name = presetNameDraft
            $0.instruction = presetInstructionDraft
        }
    }

    // MARK: - 用語リストタブ

    private var hintsTab: some View {
        Form {
            Section("用語リスト") {
                Text("固有名詞・サービス名・専門用語の正しい表記を1行に1つ書いてください（例: E-Space、台東区）。AI整形がこの表記に直します（「eスペース」→「E-Space」など）。音声認識へのヒントとしても渡します。次の録音から反映されます。")
                    .font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $hintsDraft)
                    .frame(minHeight: 260)
                    .border(Color.gray.opacity(0.3))
                HStack {
                    Button("保存") { saveHints() }
                    Button("既定に戻す") {
                        hintsDraft = AppSettings.defaultRecognitionHints.joined(separator: "\n")
                        saveHints()
                    }
                }
                Text("AI整形OFF（素のまま）でも直したい語は「置換辞書」に登録してください。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onDisappear { saveHints() }
    }

    private func saveHints() {
        let words = hintsDraft
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        controller.setRecognitionHints(words)
    }

    // MARK: - 置換辞書タブ

    private var replacementTab: some View {
        Form {
            Section("置換辞書") {
                Text("from が空の行は無視されます")
                    .font(.caption).foregroundStyle(.secondary)
                List(selection: $selectedRuleID) {
                    ForEach($rules) { $item in
                        HStack {
                            TextField("置換前", text: $item.rule.from)
                                .onSubmit { saveRules() }
                            Image(systemName: "arrow.right")
                            TextField("置換後", text: $item.rule.to)
                                .onSubmit { saveRules() }
                            Button {
                                removeRule(id: item.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                        .tag(item.id)
                    }
                }
                .frame(minHeight: 220)
                HStack {
                    Button("追加") { addRule() }
                    Button("上へ") { moveSelected(offset: -1) }
                        .disabled(!canMoveSelected(offset: -1))
                    Button("下へ") { moveSelected(offset: 1) }
                        .disabled(!canMoveSelected(offset: 1))
                }
            }
        }
        .formStyle(.grouped)
        .onDisappear { saveRules() }
    }

    private func addRule() {
        let item = EditableRule(rule: ReplacementRule(from: "", to: ""))
        rules.append(item)
        selectedRuleID = item.id
        saveRules()
    }

    private func removeRule(id: UUID) {
        rules.removeAll { $0.id == id }
        if selectedRuleID == id { selectedRuleID = nil }
        saveRules()
    }

    private func canMoveSelected(offset: Int) -> Bool {
        guard let id = selectedRuleID,
              let index = rules.firstIndex(where: { $0.id == id }) else { return false }
        let target = index + offset
        return target >= 0 && target < rules.count
    }

    private func moveSelected(offset: Int) {
        guard let id = selectedRuleID,
              let index = rules.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard target >= 0 && target < rules.count else { return }
        rules.swapAt(index, target)
        saveRules()
    }

    private func saveRules() {
        try? ReplacementDictionary(rules: rules.map(\.rule)).save(to: RecordingController.replacementsURL)
    }
}

/// 置換辞書エディタの1行。安定した id を持ち、削除・並び替え後もバインディングが
/// 古いインデックスを指し続けることがないようにする。
struct EditableRule: Identifiable {
    let id = UUID()
    var rule: ReplacementRule
}

/// ホットキーのキャプチャUI。ボタンを押すとキー入力を待ち受け、押されたキーを反映する。
struct KeyCaptureField: View {
    let label: String
    @Binding var keyCode: Int64
    /// 他のホットキーに割り当て済みのキー。これらは拒否する。
    let conflictCodes: [Int64]
    @State private var capturing = false
    @State private var monitor: Any?

    var body: some View {
        HStack {
            Text(label)
            Spacer()
            Button(capturing ? "キーを押してください…（Escで中止）" : keyName(keyCode)) {
                startCapture()
            }
            .buttonStyle(.bordered)
        }
        .onDisappear { stopCapture() }
    }

    private func startCapture() {
        guard !capturing else { return }
        capturing = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            defer { stopCapture() }
            let code = Int64(event.keyCode)
            if code == 53 { return nil }           // Esc = キャンセル
            if conflictCodes.contains(code) {
                NSSound.beep()                      // 衝突は拒否
                return nil
            }
            keyCode = code
            return nil
        }
    }

    private func stopCapture() {
        capturing = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func keyName(_ code: Int64) -> String {
        let names: [Int64: String] = [
            96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10",
            103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15",
            49: "Space", 36: "Return", 48: "Tab",
        ]
        return names[code] ?? "key \(code)"
    }
}
