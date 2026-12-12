//
//  MirrorController.swift
//  Mitame
//
//  Created by synchrium on 2026/11/08
//
//  Copyright (C) 2026  synchrium
//

import AppKit
import Observation
import ServiceManagement

/// つながっている画面（外部モニターか内蔵ディスプレイ）
struct ExternalDisplay: Hashable, Identifiable {
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32
    /// モニター本来の解像度（ピクセル）
    let nativeWidth: UInt32
    let nativeHeight: UInt32
    /// Mac の内蔵ディスプレイ
    let isBuiltin: Bool

    /// UserDefaults で使う見分け用の名前（内蔵は 1 つだけなので "builtin"）
    var id: String { isBuiltin ? Self.builtinID : "\(vendor)-\(model)-\(serial)" }
    static let builtinID = "builtin"

    /// 4K 以上なら macOS がもとから HiDPI にできる。
    /// 内蔵はもとから Retina だが、標準の設定より広くするために使うので対象にする
    var isAlreadyHiDPI: Bool { !isBuiltin && (nativeWidth >= 3840 || nativeHeight >= 2160) }

    /// 見た目の大きさの候補（縦横比はそのまま）。
    /// 外部モニター：本来の解像度の ×0.75〜×1.33。
    /// 内蔵：画面の点の数の ×0.7〜×1.0（macOS の「スペースを拡大」より広いところだけ。
    /// 13 インチの 2560×1600 なら 1800×1125〜2560×1600）
    var lookSizes: [LookSize] {
        guard nativeWidth > 0, nativeHeight > 0 else { return [] }
        let factors: [Double] = isBuiltin
            ? [0.7031, 0.75, 0.8, 0.875, 1.0]
            : [0.75, 0.8333, 1.0, 1.0667, 1.1333, 1.2, 1.3333]
        return factors.compactMap { f in
            // 幅は 8 の倍数、高さは縦横比から出して偶数にそろえる
            let w = UInt32((Double(nativeWidth) * f / 8).rounded()) * 8
            // 割り切れるならそのまま（2560×1600 の 1800 → 1125）、でなければ偶数にそろえる
            let exact = Double(w) * Double(nativeHeight) / Double(nativeWidth)
            let h = exact == exact.rounded() ? UInt32(exact) : UInt32((exact / 2).rounded()) * 2
            // 描画は 2 倍なので、8K（7680×4320）を超える大きさは出さない
            guard w * 2 <= 7680, h * 2 <= 4320 else { return nil }
            return LookSize(width: w, height: h, isNative: f == 1.0)
        }
    }

    /// 最初に選ぶ大きさ：外部は少し広い（×1.13）、内蔵は ×0.75（13 インチで 1920×1200）。
    /// なければ一番大きいもの
    var defaultLookSize: LookSize? {
        let sizes = lookSizes
        let index = isBuiltin ? 1 : 4
        return sizes.count > index ? sizes[index] : sizes.last
    }

    init?(_ info: [String: Any]) {
        guard let vendor = (info["vendor"] as? NSNumber)?.uint32Value,
              let model = (info["model"] as? NSNumber)?.uint32Value,
              let serial = (info["serial"] as? NSNumber)?.uint32Value,
              let w = (info["nativeWidth"] as? NSNumber)?.uint32Value,
              let h = (info["nativeHeight"] as? NSNumber)?.uint32Value
        else { return nil }
        self.vendor = vendor
        self.model = model
        self.serial = serial
        nativeWidth = w
        nativeHeight = h
        isBuiltin = (info["builtin"] as? NSNumber)?.boolValue ?? false
    }
}

/// 見た目の大きさ（ポイント）。実際の描画はこの 2 倍のピクセルで行い、モニターに縮めて映す。
/// isMac なら Mitame は使わず、内蔵ディスプレイを macOS 自身のモードにする（v0.4）
struct LookSize: Hashable, Identifiable {
    let width: UInt32
    let height: UInt32
    var isNative = false
    var isMac = false
    /// macOS のデフォルト（isMac のときだけ）
    var isDefault = false
    var id: String { (isMac ? "mac:" : "") + "\(width)x\(height)" }
    var label: String { "\(width) × \(height)" }

    init(width: UInt32, height: UInt32, isNative: Bool = false, isMac: Bool = false, isDefault: Bool = false) {
        self.width = width
        self.height = height
        self.isNative = isNative
        self.isMac = isMac
        self.isDefault = isDefault
    }

    init?(id: String) {
        let isMac = id.hasPrefix("mac:")
        let parts = id.dropFirst(isMac ? 4 : 0).split(separator: "x").compactMap { UInt32($0) }
        guard parts.count == 2 else { return nil }
        self.init(width: parts[0], height: parts[1], isMac: isMac)
    }

    /// 内蔵ディスプレイの macOS の大きさ（MitameListBuiltinModes の 1 つ）
    init?(macMode info: [String: NSNumber]) {
        guard let w = info["width"]?.uint32Value, let h = info["height"]?.uint32Value else { return nil }
        self.init(width: w, height: h, isMac: true, isDefault: info["default"]?.boolValue ?? false)
    }

    // isNative は見分けに使わない
    static func == (a: LookSize, b: LookSize) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

/// ミラーのオン／オフ・モニター・大きさ・ログイン時の起動を受け持つ
@Observable
final class MirrorController {
    static let shared = MirrorController()

    private(set) var isOn = false
    /// オンで、いまモニターがつながってミラーしている
    private(set) var isMirroring = false
    private(set) var displays: [ExternalDisplay] = []
    /// HiDPI にする画面。ふつうは選んだ画面で、それが無いあいだ（抜いた・ふたを閉じた）は代わりの画面。
    /// どちらも無ければ nil
    private(set) var display: ExternalDisplay?
    /// 選んだ画面が無いので、display を代わりに HiDPI にしている（v0.3）
    private(set) var isStandIn = false
    /// いま HiDPI を頼んでいる画面の id。画面がつながった・外れたときに、切り替えが要るかを見る
    private var engineTarget: String?
    private var switchPending = false
    private(set) var size: LookSize?
    private(set) var launchAtLogin = false
    /// いま選べる大きさ。内蔵ディスプレイなら macOS の大きさ（Mitame の大きさより小さいもの）が先に並ぶ
    private(set) var sizes: [LookSize] = []
    /// オンで、内蔵ディスプレイを macOS の大きさにしている（仮想ディスプレイは使っていない）
    private(set) var isMacSize = false
    private var macSizes: [LookSize] = []

    /// 出ている新しい版（メニューのいちばん上に出す）
    private(set) var update: UpdateInfo?
    /// 新しい版を確かめる（1 日 1 回）
    var checkUpdates: Bool = UserDefaults.standard.object(forKey: "checkUpdates") as? Bool ?? true {
        didSet { defaults.set(checkUpdates, forKey: "checkUpdates") }
    }
    private var updateTimer: Timer?

    private let defaults = UserDefaults.standard

    private init() {
        MitameSetChangeHandler { [weak self] in
            self?.refresh()
            self?.switchIfNeeded()
        }
        // システム設定で大きさを変えたときも、メニューの印を合わせる
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.refresh()
            // macOS の大きさのときはエンジンが止まっているので、つながった・外れたはここで見る
            self?.switchIfNeeded()
        }
        refresh()
    }

    // MARK: - 表示

    var statusText: String {
        guard let display else {
            if isOn {
                if defaults.string(forKey: "display") == ExternalDisplay.builtinID {
                    return String(localized: "Mac を開くと HiDPI になります")
                }
                return String(localized: "モニターをつなぐと HiDPI になります")
            }
            return String(localized: "外部モニターが見つかりません")
        }
        let name = name(of: display)
        if isStandIn, isOn, isMirroring, let size {
            return String(localized: "\(name)：\(size.label)（\(chosenName)の代わり）")
        }
        if display.isAlreadyHiDPI && !isOn {
            return String(localized: "\(name)：もとから HiDPI です")
        }
        if !isOn { return String(localized: "\(name)：オフ") }
        if isMacSize, let size { return String(localized: "\(name)：\(size.label)（macOS）") }
        guard isMirroring, let size else { return String(localized: "\(name)：準備中…") }
        return String(localized: "\(name)：\(size.label)")
    }

    var canTurnOn: Bool {
        isOn || (display != nil && display?.isAlreadyHiDPI == false)
    }

    /// 選んだ画面の名前（つながっていなくても、覚えている名前）
    private var chosenName: String {
        guard let saved = defaults.string(forKey: "display") else { return String(localized: "外部モニター") }
        if saved == ExternalDisplay.builtinID { return String(localized: "内蔵ディスプレイ") }
        return defaults.string(forKey: "name.\(saved)") ?? String(localized: "外部モニター")
    }

    func name(of display: ExternalDisplay) -> String {
        if display.isBuiltin { return String(localized: "内蔵ディスプレイ") }
        return defaults.string(forKey: "name.\(display.id)")
            ?? defaults.string(forKey: "displayName.\(display.vendor)") // bfdc507 までの覚え方
            ?? String(localized: "外部モニター")
    }

    // MARK: - 操作

    /// 起動したとき、前回オンだったら続きからオンにする
    func restoreOnLaunch() {
        if defaults.bool(forKey: "enabled") {
            start()
        }
    }

    func setOn(_ on: Bool) {
        defaults.set(on, forKey: "enabled")
        if on { start() } else { MitameStop(); engineTarget = nil; isMacSize = false }
        refresh()
    }

    func setSize(_ newSize: LookSize) {
        guard let display else { return }
        defaults.set(newSize.id, forKey: "size.\(display.id)")
        size = newSize
        // macOS の大きさは、オフのときに選んでもオンにして切り替える
        if newSize.isMac && !isOn {
            setOn(true)
        } else if isOn {
            start()
        }
    }

    func selectDisplay(_ newDisplay: ExternalDisplay) {
        defaults.set(newDisplay.id, forKey: "display")
        refresh()
        if isOn {
            if newDisplay.isAlreadyHiDPI { setOn(false) } else { start() }
        }
    }

    /// 内蔵ディスプレイを macOS の大きさにする。ミラーを外した直後は効かないことがあるので何度か試す
    private func applyMacSize(_ newSize: LookSize, tries: Int, delay: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            if MitameSetBuiltinMode(newSize.width, newSize.height) || tries <= 1 {
                refresh()
                return
            }
            applyMacSize(newSize, tries: tries - 1, delay: 0.7)
        }
    }

    // MARK: - 新しい版のお知らせ（Soroe・Hayami と同じ部品 UpdateCheck）

    /// 起動したときと、そのあと 1 時間おきに見て、前に確かめてから 1 日たっていれば GitHub に聞く
    /// （メニューバーのアプリは起動したままなので）
    func startUpdateChecks() {
        Task { await checkForUpdate() }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { await self?.checkForUpdate() }
        }
    }

    /// force は「新しい版を確かめる…」（1 日たっていなくても・知らせないにした版でも聞き、結果を知らせる）
    @MainActor
    func checkForUpdate(force: Bool = false) async {
        if let test = ProcessInfo.processInfo.environment["MITAME_UPDATE_TEST"], !test.isEmpty { // 見た目を確かめるとき
            update = UpdateInfo(version: test, url: URL(string: "https://github.com/synchrium/Mitame/releases")!)
            return
        }
        guard force || (checkUpdates && UpdateCheck.isDue(lastChecked: defaults.object(forKey: "updateCheckedAt") as? Date))
        else { return }
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let found = await UpdateCheck.fetch(owner: "synchrium", repo: "Mitame", appName: "Mitame", current: current)
        defaults.set(Date(), forKey: "updateCheckedAt")
        if let found, force || found.version != defaults.string(forKey: "skippedVersion") {
            update = found
            if force { showUpdateFound(found) }
        } else if force {
            NSApp.activate()
            let alert = NSAlert()
            alert.messageText = String(localized: "いまの版がいちばん新しい版です（または GitHub につながりませんでした）")
            alert.runModal()
        }
    }

    private func showUpdateFound(_ info: UpdateInfo) {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = String(localized: "新しい版 Mitame \(info.version) が出ています")
        alert.addButton(withTitle: String(localized: "見る"))
        alert.addButton(withTitle: String(localized: "あとで"))
        if alert.runModal() == .alertFirstButtonReturn { openUpdate() }
    }

    /// Release のページを開く
    func openUpdate() {
        if let url = update?.url { NSWorkspace.shared.open(url) }
    }

    /// 「この版は知らせない」
    func skipUpdate() {
        if let v = update?.version { defaults.set(v, forKey: "skippedVersion") }
        update = nil
    }

    func rebuild() {
        MitameRebuild()
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("launch at login: \(error)")
        }
        refresh()
    }

    // MARK: - 中身

    /// 選んだ画面が出てきた・無くなったなどで、HiDPI にする画面が変わったら切り替える。
    /// つながった直後は macOS の並べ直しが続くので、少し待ってから見直す
    private func switchIfNeeded() {
        guard isOn, !switchPending, engineTarget != nil, wantedTarget != engineTarget else { return }
        switchPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            switchPending = false
            refresh()
            guard isOn, wantedTarget != engineTarget else { return }
            NSLog("switch HiDPI target: \(engineTarget ?? "-") -> \(wantedTarget ?? "-")")
            start(switching: true)
        }
    }

    /// いま HiDPI にしたい画面の id（無ければ、選んだ画面が戻るのを待つのでその id）
    private var wantedTarget: String? {
        display?.id ?? defaults.string(forKey: "display")
    }

    private func start(switching: Bool = false) {
        refresh()
        let begin = switching ? MitameSwitch : MitameStart
        if let display, let size {
            // オフのときに代わりに選んでいた画面でオンにしたら、それを覚える
            // （オンのまま代わりに使っているときは、選んだ画面のほうを覚えたままにする）
            if !isStandIn { defaults.set(display.id, forKey: "display") }
            engineTarget = display.id
            if size.isMac {
                // 仮想ディスプレイは使わない。先に isMacSize を立てて、止めてもオンのままに見せる
                let wasMirroring = MitameIsMirroring()
                isMacSize = true
                MitameStop()
                applyMacSize(size, tries: 4, delay: wasMirroring ? 0.7 : 0)
                refresh()
                return
            }
            isMacSize = false
            _ = begin(size.width, size.height, display.isBuiltin,
                      display.vendor, display.model, display.serial)
            return
        }
        // 抜いているときは、前回のモニターがつながるのを待つ
        guard let saved = defaults.string(forKey: "display"),
              let sizeID = defaults.string(forKey: "size.\(saved)"),
              let savedSize = LookSize(id: sizeID) else {
            NSLog("no external display")
            return
        }
        // 内蔵を macOS の大きさにしていてふたを閉じているときは、開いたら macOS がその大きさに戻す
        if savedSize.isMac {
            engineTarget = saved
            isMacSize = true
            MitameStop()
            refresh()
            return
        }
        isMacSize = false
        // 内蔵を選んでいてふたを閉じているときは、開くのを待つ
        if saved == ExternalDisplay.builtinID {
            engineTarget = saved
            _ = begin(savedSize.width, savedSize.height, true, 0, 0, 0)
            return
        }
        let parts = saved.split(separator: "-").compactMap { UInt32($0) }
        guard parts.count == 3 else { return }
        engineTarget = saved
        _ = begin(savedSize.width, savedSize.height, false, parts[0], parts[1], parts[2])
    }

    private func refresh() {
        isOn = MitameIsRunning() || (isMacSize && defaults.bool(forKey: "enabled"))
        isMirroring = MitameIsMirroring()
        launchAtLogin = SMAppService.mainApp.status == .enabled

        let list = MitameListDisplays()
        displays = list.compactMap { ExternalDisplay($0) }
        // 名前は見えたときに覚える（ミラー中は macOS の画面一覧に出てこないため）
        for (info, d) in zip(list, list.map { ExternalDisplay($0) }) {
            if let d, !d.isBuiltin, let name = info["name"] as? String {
                defaults.set(name, forKey: "name.\(d.id)")
            }
        }

        // 内蔵の macOS の大きさ（Mitame の内蔵の一番小さい大きさより下だけ）
        let below = displays.first { $0.isBuiltin }?.lookSizes.first?.width ?? 0
        macSizes = MitameListBuiltinModes(below).compactMap { LookSize(macMode: $0) }

        // 選んでいた画面があればそれ。
        // なければ、オンのときはほかの画面を代わりに HiDPI にし（外部モニターが先。無ければその画面が戻るのを待つ）、
        // オフのときは外部モニター、次に内蔵
        let saved = defaults.string(forKey: "display")
        isStandIn = false
        if let found = displays.first(where: { $0.id == saved }) {
            display = found
        } else if (isOn || defaults.bool(forKey: "enabled")) && saved != nil {
            // 起動した直後はまだ isOn が false なので、保存した「オン」も見る
            let candidates = displays.filter { !$0.isAlreadyHiDPI }
            display = candidates.first { !$0.isBuiltin } ?? candidates.first
            isStandIn = display != nil
        } else {
            display = displays.first { !$0.isBuiltin } ?? displays.first
        }
        if let display {
            if saved == nil { defaults.set(display.id, forKey: "display") }
            sizes = (display.isBuiltin ? macSizes : []) + display.lookSizes
            let savedSize = defaults.string(forKey: "size.\(display.id)").flatMap { LookSize(id: $0) }
            size = sizes.first { $0 == savedSize } ?? display.defaultLookSize
        } else {
            sizes = []
            size = nil
        }
    }
}
