import AVFoundation
import KoeObjC
#if os(macOS)
import CoreAudio
#endif

/// AVAudioEngine のマイクキャプチャ。バッファは onBuffer、音量レベル（0-1）は onLevel に流す。
/// デバイス切断は AVAudioEngineConfigurationChange 通知で検出し onDeviceChange を呼ぶ。
///
/// 注意: onBuffer / onLevel はリアルタイムオーディオスレッドから呼ばれるため
/// @Sendable の非 MainActor クロージャに限定している（MainActor 推論の閉包を
/// 誤って割り当てると dispatch_assert_queue_fail でクラッシュする。
/// docs/spike-results.md スパイクB 参照）。
public final class AudioRecorder: @unchecked Sendable {
    public init() {}

    public enum RecorderError: LocalizedError {
        /// 入力デバイスが無い・まだ準備できていない（サンプルレート/チャンネル数が0）。
        case inputUnavailable
        public var errorDescription: String? {
            switch self {
            case .inputUnavailable: "入力マイクが見つかりません"
            }
        }
    }

    /// デバイス変更後に古いフォーマットを抱えた engine は作り直すため var。
    /// MainActor（呼び出し側）からのみ触る。タップのクロージャは engine を参照しない。
    private var engine = AVAudioEngine()
    private var observer: NSObjectProtocol?
    /// タップは張ったまま「録音中だけ」バッファを配送するためのゲート。
    /// オーディオスレッドから読むためロックで保護する。
    private let deliveryLock = NSLock()
    private var _delivering = false
    private var isDelivering: Bool {
        deliveryLock.lock(); defer { deliveryLock.unlock() }
        return _delivering
    }
    private func setDelivering(_ value: Bool) {
        deliveryLock.lock(); defer { deliveryLock.unlock() }
        _delivering = value
    }

    public var onBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)?
    public var onLevel: (@Sendable (Float) -> Void)?
    public var onDeviceChange: (() -> Void)?   // .main キューで配送されるのでそのままで良い
    /// システムデフォルト入力デバイスの変更・デバイスの抜き差しの通知（.main キューで配送）。
    /// AVAudioEngineConfigurationChange と違い、engine が完全停止しているアイドル中でも届く。
    /// 自分の engine の生成・破棄でも届き得るので、受け取った側でそのまま engine を
    /// 作り直してはいけない（作り直しが次の通知を呼ぶ自己ループになる。2026-11-08 調査）。
    /// invalidateIfInputChanged() で「実際に使う入力が変わったか」を確かめること。
    public var onDefaultInputDeviceChange: (() -> Void)?

    /// タップに使う（＝ onBuffer に届く）フォーマット。
    public var inputFormat: AVAudioFormat {
        Self.tapFormat(for: inputNode)
    }

    /// 入力ノードの出力側フォーマットは engine 生成時のデバイスのものがキャッシュされ、
    /// 入力デバイスが替わる（固定マイクへの差し替え、デバイス変更）と実デバイスの
    /// レートとずれることがある。ずれたまま installTap すると、レートが合わない
    /// 例外（2026-10-16/18 のクラッシュ）になるか、例外にならなくてもバッファが1つも
    /// 届かない（Studio Display マイク 44.1kHz で実測）。ハードウェア側（入力側）の
    /// レートでタップを張れば正しく届くため、ずれているときはそちらに合わせる。
    private static func tapFormat(for node: AVAudioInputNode) -> AVAudioFormat {
        let output = node.outputFormat(forBus: 0)
        let hardware = node.inputFormat(forBus: 0)
        guard hardware.sampleRate > 0, abs(hardware.sampleRate - output.sampleRate) > 0.5,
              let adjusted = AVAudioFormat(
                standardFormatWithSampleRate: hardware.sampleRate,
                channels: max(output.channelCount, 1))
        else { return output }
        return adjusted
    }

    /// engine.inputNode の代わりに必ずこれを使う（固定マイクの適用を先に済ませるため）。
    private var inputNode: AVAudioInputNode {
        #if os(macOS)
        applyPreferredDeviceIfNeeded()
        #endif
        return engine.inputNode
    }

    #if os(macOS)
    public struct InputDevice: Identifiable, Hashable, Sendable {
        public let uid: String
        public let name: String
        public var id: String { uid }
    }

    /// 録音に使うマイクの UID（nil = システムのデフォルト入力に従う）。
    /// 変更は次に engine を作り直したとき（reset()）に反映される。アイドル中なら即座に作り直し、
    /// 録音中なら次の start() で作り直す（キープアライブの engine を使い回さない）。
    public private(set) var preferredInputDeviceUID: String?
    public func setPreferredInputDevice(uid: String?) {
        guard uid != preferredInputDeviceUID else { return }
        preferredInputDeviceUID = uid
        prewarmGeneration &+= 1
        if isDelivering {
            needsResetForDeviceChange = true
        } else {
            reset()
        }
    }

    /// engine の作り直しを次の start() / prewarm() まで持ち越しているか
    /// （録音中のマイク指定変更、アイドル中の入力デバイス変更）。
    private var needsResetForDeviceChange = false

    /// 入力デバイスの「指紋」。engine がどのデバイス・レートで組まれたかを覚えておき、
    /// デバイス変更通知のたびに作り直すのではなく、指紋が変わったときだけ作り直す。
    struct InputSignature: Equatable {
        var deviceID: AudioDeviceID?
        var sampleRate: Double?
        /// 固定マイクが接続されているか（固定マイク未設定なら常に false）
        var preferredPresent: Bool
    }
    /// いまの engine を組んだときの指紋（engine を作り直すたびに nil に戻る）。
    private var boundSignature: InputSignature?

    private func currentSignature(
        devices: [(deviceID: AudioDeviceID, uid: String, name: String)]? = nil
    ) -> InputSignature {
        Self.signature(preferredUID: preferredInputDeviceUID, devices: devices)
    }

    private static func signature(
        preferredUID: String?,
        devices: [(deviceID: AudioDeviceID, uid: String, name: String)]? = nil
    ) -> InputSignature {
        let pinned = preferredUID.flatMap { uid in
            (devices ?? inputDevices()).first { $0.uid == uid }
        }
        let deviceID = pinned?.deviceID ?? defaultInputDeviceID
        return InputSignature(
            deviceID: deviceID,
            sampleRate: deviceID.flatMap(nominalSampleRate),
            preferredPresent: pinned != nil)
    }

    private static func nominalSampleRate(_ id: AudioDeviceID) -> Double? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &rate) == noErr, rate > 0 else { return nil }
        return rate
    }

    /// アイドル中のデバイス変更通知を受けたときに呼ぶ。いまの engine を組んだときから
    /// 実際に使う入力（デバイス・レート・固定マイクの接続）が変わっていれば、engine を
    /// 止めて「次の start() / prewarm() で作り直す」印を付け、true を返す。
    /// ここでは新しい engine を作らず inputNode にも触らない（HAL の状態を変える処理を
    /// 通知の中で行うと、それが次の通知を呼んで自己ループになるため）。読むのは
    /// デバイスのプロパティだけ。録音中（配送中）は何もしない（onDeviceChange 側の担当）。
    @discardableResult
    public func invalidateIfInputChanged() -> Bool {
        guard !isDelivering, !needsResetForDeviceChange else { return false }
        // まだ inputNode に触っていない engine は、次に触ったときに最新のデバイスで組まれる
        guard let bound = boundSignature else { return false }
        guard currentSignature() != bound else { return false }
        discardEngine()
        return true
    }

    /// 録音中に構成変更通知が来たとき、engine を作り直すべきか。
    /// engine が止まっていれば（構成変更で AVAudioEngine は自分で止まる）必ず作り直す。
    /// 回り続けていて入力も変わっていないなら、自分の操作が呼んだ通知とみなして見送る。
    public var needsRestartForConfigurationChange: Bool {
        guard engine.isRunning, let bound = boundSignature else { return true }
        return currentSignature() != bound
    }

    /// いまの engine に固定マイクを適用済みか（engine を作り直すたびに false に戻る）。
    private var preferredDeviceApplied = false
    /// 固定マイクを実際に使えているか（未接続でデフォルトにフォールバック中なら false）。
    public private(set) var isUsingPreferredDevice = false

    /// AVAudioEngine の入力は既定でシステムのデフォルト入力に追従するため、
    /// 入力 AU の CurrentDevice を差し替えて固定マイクを使わせる。
    /// フォーマットを読む・タップを張る前（engine を作り直した直後）に1回だけ行う。
    private func applyPreferredDeviceIfNeeded() {
        guard !preferredDeviceApplied else { return }
        preferredDeviceApplied = true
        let binding = Self.bind(engine, preferredUID: preferredInputDeviceUID)
        boundSignature = binding.signature
        isUsingPreferredDevice = binding.usingPreferred
    }

    struct InputBinding {
        var signature: InputSignature
        var usingPreferred: Bool
    }

    /// engine の入力に固定マイクを適用し、組んだときの指紋を返す。self の状態には触らないので
    /// 予熱用のキューからも呼べる。
    private static func bind(_ engine: AVAudioEngine, preferredUID: String?) -> InputBinding {
        let devices = preferredUID == nil ? [] : inputDevices()
        var binding = InputBinding(
            signature: signature(preferredUID: preferredUID, devices: devices), usingPreferred: false)
        guard let uid = preferredUID else { return binding }
        guard let deviceID = devices.first(where: { $0.uid == uid })?.deviceID else {
            KoeLog.info("固定マイク(\(uid))が未接続のためデフォルト入力を使う")
            return binding
        }
        guard let unit = engine.inputNode.audioUnit else { return binding }
        var id = deviceID
        let status = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        binding.usingPreferred = status == noErr
        if status != noErr { KoeLog.error("固定マイクの適用に失敗: OSStatus \(status)") }
        return binding
    }

    /// 接続中の入力デバイス一覧（設定画面の選択肢用）。
    public static func availableInputDevices() -> [InputDevice] {
        inputDevices().map { InputDevice(uid: $0.uid, name: $0.name) }
    }

    private static func inputDevices() -> [(deviceID: AudioDeviceID, uid: String, name: String)] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            var streamsAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain)
            var streamsSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streamsAddr, 0, nil, &streamsSize) == noErr,
                  streamsSize > 0,
                  let uid = stringProperty(id, kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(id, kAudioObjectPropertyName) else { return nil }
            return (id, uid, name)
        }
    }

    private static func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr,
              let cf = value?.takeRetainedValue() else { return nil }
        return cf as String
    }

    private static var defaultInputDeviceID: AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID) == noErr,
            deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    /// 実際に録音へ使われる（使われる予定の）デバイス。固定マイクが接続中ならそれ、
    /// そうでなければシステムのデフォルト入力。
    private var effectiveInputDeviceID: AudioDeviceID? {
        if let uid = preferredInputDeviceUID,
           let pinned = Self.inputDevices().first(where: { $0.uid == uid }) {
            return pinned.deviceID
        }
        return Self.defaultInputDeviceID
    }

    /// 録音に使われる入力デバイス名。イヤホンを挿しただけで「外部マイク」（3.5mm ジャック）へ
    /// 静かに切り替わり認識精度が落ちる事故があるので、HUD 表示・変更通知の材料にする。
    public var inputDeviceName: String? {
        effectiveInputDeviceID.flatMap { Self.stringProperty($0, kAudioObjectPropertyName) }
    }

    /// 録音開始時に要る入力デバイスの情報を、デバイス一覧の列挙1回でまとめて読む。
    /// 列挙は coreaudiod への同期 IPC で、メインスレッドから呼ばれるため回数を減らす。
    public func inputDeviceStatus() -> (name: String?, preferredMissing: Bool) {
        guard let uid = preferredInputDeviceUID else {
            return (Self.defaultInputDeviceID.flatMap { Self.stringProperty($0, kAudioObjectPropertyName) }, false)
        }
        if let pinned = Self.inputDevices().first(where: { $0.uid == uid }) {
            return (pinned.name, false)
        }
        return (Self.defaultInputDeviceID.flatMap { Self.stringProperty($0, kAudioObjectPropertyName) }, true)
    }

    /// 固定マイクが設定されているのに未接続か（呼び出し側の通知用）。
    public var isPreferredDeviceMissing: Bool {
        guard let uid = preferredInputDeviceUID else { return false }
        return !Self.inputDevices().contains { $0.uid == uid }
    }

    /// デフォルト入力デバイスの変更と、デバイスの抜き差しの常時監視を開始する
    /// （アプリ生存中は解除しない）。どちらも onDefaultInputDeviceChange で通知する。
    /// engine 停止中のアイドル時にデバイスが替わると、engine は古いデバイス構成を抱えたまま
    /// になり、次の start() で壊れる。それを防ぐため、呼び出し側はこの通知で reset() して
    /// prewarm() し直すこと。抜き差しの監視は、固定マイク（有線マイク等）を後から
    /// 挿したときに掴み直すため。
    private var deviceListeners: [AudioObjectPropertyListenerBlock] = []
    public func startObservingDefaultInputDevice() {
        guard deviceListeners.isEmpty else { return }
        for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices] {
            var addr = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.onDefaultInputDeviceChange?()
            }
            let status = AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &addr, .main, block)
            if status == noErr { deviceListeners.append(block) }
        }
    }

    #endif

    /// 起動時に一度呼ぶ。inputNode の初回アクセス（HAL/デバイス初期化）と
    /// AVAudioEngine の内部リソース確保を前倒しし、start() の所要時間を短くする。
    /// IO は開始しないため、マイクインジケータは点灯しない。
    public func prewarm() {
        #if os(macOS)
        if needsResetForDeviceChange { reset() }
        #endif
        _ = inputNode.outputFormat(forBus: 0)
        do {
            try KoeObjCException.catching { self.engine.prepare() }
        } catch {
            KoeLog.error("AudioRecorder.prewarm: prepare が例外: \(error.localizedDescription)")
        }
    }

    /// prewarm() と同じことを、新しい engine を専用キューで組んで行い、終わったらメインで差し替える。
    /// inputNode の初回アクセスは coreaudiod への同期 IPC で、入力デバイスの切り替え直後などに
    /// CoreAudio 内部で戻ってこなくなることがある（2026-12-03、Studio Display マイクへの切り替え直後に
    /// メインスレッドが GetHWFormat で 1 時間以上固まり、メニューもホットキーも効かなくなった）。
    /// 予熱は速くするためだけの処理なので、メインスレッドを賭けない。
    /// 差し替えるのは、依頼後に録音開始・作り直し・マイク指定の変更が無く、engine が止まっているときだけ。
    /// 一定時間で終わらなければログに残す（その場合、次の録音開始時にメインで作り直す）。
    /// メイン（呼び出し側の MainActor）から呼ぶこと。
    public func prewarmInBackground() {
        prewarmGeneration &+= 1
        let generation = prewarmGeneration
        #if os(macOS)
        let preferredUID = preferredInputDeviceUID
        #endif
        Self.prewarmQueue.async { [weak self] in
            let candidate = AVAudioEngine()
            #if os(macOS)
            let binding = Self.bind(candidate, preferredUID: preferredUID)
            #endif
            _ = candidate.inputNode.outputFormat(forBus: 0)
            do {
                try KoeObjCException.catching { candidate.prepare() }
            } catch {
                KoeLog.error("AudioRecorder.prewarmInBackground: prepare が例外: \(error.localizedDescription)")
            }
            let box = UncheckedBox(candidate)
            DispatchQueue.main.async {
                guard let self else { return }
                self.prewarmCompletedGeneration = max(self.prewarmCompletedGeneration, generation)
                guard generation == self.prewarmGeneration, !self.isDelivering, self.observer == nil,
                      !self.engine.isRunning else { return }
                self.engine = box.value
                #if os(macOS)
                self.preferredDeviceApplied = true
                self.needsResetForDeviceChange = false
                self.boundSignature = binding.signature
                self.isUsingPreferredDevice = binding.usingPreferred
                #endif
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.prewarmStallTimeout) { [weak self] in
            guard let self, self.prewarmCompletedGeneration < generation else { return }
            KoeLog.error("入力デバイスの予熱が \(Int(Self.prewarmStallTimeout))秒以上終わりません（CoreAudio が応答しない）。入力デバイスの抜き差しか Koe の再起動で直ることがあります")
        }
    }

    private static let prewarmQueue = DispatchQueue(label: "jp.luxgo.koe.audio-prewarm", qos: .utility)
    private static let prewarmStallTimeout: TimeInterval = 10
    /// engine に触る操作（作り直し・録音開始・マイク指定の変更）のたびに進め、
    /// それより前に依頼された予熱の結果を捨てる。
    private var prewarmGeneration = 0
    private var prewarmCompletedGeneration = 0
    private struct UncheckedBox<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }

    /// engine を完全に停止して新しいインスタンスに作り直す。
    /// AVAudioEngine は inputNode のフォーマットをキャッシュするため、入力デバイスが
    /// 替わった後（とくにサンプルレートが違うデバイス: AirPods 等）も古い値を返し続け、
    /// そのまま installTap すると「format.sampleRate == inputHWFormat.sampleRate」の
    /// NSException になる（2026-10-16/18 のクラッシュ原因）。デバイス変更時はこれを呼ぶ。
    public func reset() {
        stop()
        prewarmGeneration &+= 1
        engine = AVAudioEngine()
        #if os(macOS)
        preferredDeviceApplied = false
        needsResetForDeviceChange = false
        boundSignature = nil
        #endif
    }

    #if os(macOS)
    /// engine を止め、作り直しは次の start() / prewarm() に持ち越す。
    /// reset() と違って新しい engine を作らない（デバイス変更通知の中から呼んでも
    /// HAL の状態を変えず、次の通知を呼び込まない）。
    public func discardEngine() {
        stop()
        prewarmGeneration &+= 1
        needsResetForDeviceChange = true
    }
    #endif

    /// 録音開始。キープアライブ中（pause() 後で engine がまだ回っている状態）なら
    /// デバイス起動を待たずに即座に再開する。
    /// 戻り値は実際にタップへ使ったフォーマット。engine を作り直した場合は事前に
    /// `inputFormat` で読んだ値と変わり得るので、呼び出し側は変換設定をこれに合わせること。
    @discardableResult
    public func start() throws -> AVAudioFormat {
        #if os(macOS)
        if needsResetForDeviceChange { reset() }
        #endif
        prewarmGeneration &+= 1
        setDelivering(true)
        if engine.isRunning, observer != nil { return inputFormat }
        // 中途半端な状態（tap や observer だけ残っている）なら畳んでから張り直す
        if observer != nil {
            stop()
            setDelivering(true)
        }
        do {
            return try installTapAndStart()
        } catch {
            // NSException（フォーマット不一致など）か engine.start() の失敗。
            // engine を作り直して1回だけ再試行する。
            KoeLog.error("AudioRecorder.start: 失敗→engineを作り直して再試行: \(error.localizedDescription)")
            reset()
            setDelivering(true)
            do {
                return try installTapAndStart()
            } catch {
                KoeLog.error("AudioRecorder.start: 再試行も失敗: \(error.localizedDescription)")
                setDelivering(false)
                throw error
            }
        }
    }

    private func installTapAndStart() throws -> AVAudioFormat {
        let input = inputNode
        let format = Self.tapFormat(for: input)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw RecorderError.inputUnavailable
        }
        // installTap / engine.start は条件違反を NSException で投げる。Swift では捕まえられず、
        // AppKit が握りつぶすと Swift Concurrency の状態が壊れて後で SIGSEGV になるため、
        // 必ず KoeObjCException 越しに呼ぶ。
        // belt-and-braces: このクロージャは nonisolated なメソッド内で生成されるため
        // MainActor 推論は本来発生しないが、docs/spike-results.md スパイクB の教訓を
        // コードで明示するため @Sendable を明記しておく。
        // bufferSize は「1コールバックあたりのフレーム数」。4096 だと 48kHz で 85ms 分
        // 溜まるまで最初のバッファが届かないため、1024（約21ms）にして初動を早める。
        try KoeObjCException.catching {
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable [weak self] buffer, _ in
                guard let self, self.isDelivering else { return }
                self.onBuffer?(buffer)
                self.onLevel?(Self.rmsLevel(buffer))
            }
        }
        tapInstalled = true
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.onDeviceChange?()
        }
        do {
            var startError: Error?
            try KoeObjCException.catching {
                do { try self.engine.start() } catch { startError = error }
            }
            if let startError { throw startError }
        } catch {
            try? KoeObjCException.catching { input.removeTap(onBus: 0) }
            tapInstalled = false
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            throw error
        }
        return format
    }

    /// 配送だけ止めて engine は回したままにする（キープアライブ）。
    /// 次の start() が CoreAudio のデバイス起動（実測 約100ms＋最初のバッファまで100-250ms）を
    /// 払わずに済む。マイクインジケータは点灯したままなので、呼び出し側が一定時間後に
    /// stop() まで落とすこと。
    public func pause() {
        setDelivering(false)
    }

    /// engine ごと完全に停止する。
    public func stop() {
        setDelivering(false)
        do {
            // タップを張っていない engine の inputNode に触ると、それだけで HAL の初期化
            // （coreaudiod への同期 IPC）が走るため、張ったときだけ外す。
            let removeTap = tapInstalled
            try KoeObjCException.catching {
                if removeTap { self.engine.inputNode.removeTap(onBus: 0) }
                self.engine.stop()
            }
        } catch {
            KoeLog.error("AudioRecorder.stop: 例外: \(error.localizedDescription)")
        }
        tapInstalled = false
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    /// いまの engine の inputNode にタップを張っているか。
    private var tapInstalled = false

    /// キープアライブ中かどうか（engine は回っているが配送は止まっている）。
    public var isKeptAlive: Bool { engine.isRunning && !isDelivering }

    private static func rmsLevel(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        let n = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0..<n { sum += data[i] * data[i] }
        let rms = (sum / Float(n)).squareRoot()
        // -50dB〜0dB を 0〜1 に正規化
        let db = 20 * log10(max(rms, 1e-6))
        return max(0, min(1, (db + 50) / 50))
    }
}
