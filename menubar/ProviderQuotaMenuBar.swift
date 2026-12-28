import AppKit
import CryptoKit
import Foundation
import notify
import Security
import SQLite3

struct QuotaPayload: Decodable {
    let generatedAt: String
    let providers: [QuotaProvider]

    enum CodingKeys: String, CodingKey {
        case generatedAt = "generated_at"
        case providers
    }
}

struct QuotaProvider: Codable {
    let provider: String
    let label: String
    let status: String
    let plan: String?
    let windows: [QuotaWindow]
    let details: [String]
    let message: String?
    // The vendor behind a named per-account provider (e.g. "anthropic" for one row
    // per Claude subscription), so the row takes that vendor's colour.
    var family: String? = nil
}

struct QuotaWindow: Codable {
    private static let limitReachedRemainingPercent = 0.0

    let label: String
    let remainingPercent: Double?
    let remainingAmount: Double?
    let currency: String?
    let resetsAt: String?
    let detail: String?
    let warning: Bool
    var windowSeconds: Double? = nil
    var scope: String? = nil
    var windowId: String? = nil

    var limitReached: Bool {
        Self.reachesLimit(remainingPercent: remainingPercent, remainingAmount: remainingAmount)
    }

    static func reachesLimit(remainingPercent: Double?, remainingAmount: Double?) -> Bool {
        (remainingPercent.map { $0 <= limitReachedRemainingPercent } ?? false)
            || (remainingAmount.map { $0 <= 0 } ?? false)
    }

    enum CodingKeys: String, CodingKey {
        case label
        case remainingPercent = "remaining_percent"
        case remainingAmount = "remaining_amount"
        case currency
        case resetsAt = "resets_at"
        case detail
        case warning
        case windowSeconds = "window_seconds"
        case scope
        case windowId = "window_id"
    }
}

struct DesktopStatus {
    let running: Bool
    let mode: String
    let authMode: String
    let remoteURL: String?
    let signedIn: Bool
    let reachable: Bool
    let profile: String?
    let provider: String?
    let model: String?

    var connected: Bool {
        signedIn && reachable
    }
}

struct MenuSnapshot {
    let payload: QuotaPayload
    let desktop: DesktopStatus
}

struct ProviderActivityInstance: Decodable, Equatable {
    let completedAt: Double?
    let key: String
    let model: String
    let profile: String
    let provider: String
    let providerColor: String
    let providerLabel: String
    let sessionId: String
    let startedAt: Double
    let status: String?
    let title: String

    var completed: Bool {
        status == "completed"
    }

    var sleeping: Bool {
        status == "sleeping"
    }

    var failed: Bool {
        status == "error" || status == "failed"
    }

    var activityRank: Int {
        switch status {
        case "error", "failed", "waiting", "working": return 0
        case "completed": return 1
        default: return 2
        }
    }
}

extension NSColor {
    convenience init?(activityHex value: String) {
        let hex = value.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard hex.count == 6, let number = Int(hex, radix: 16) else { return nil }
        self.init(
            deviceRed: CGFloat((number >> 16) & 0xff) / 255,
            green: CGFloat((number >> 8) & 0xff) / 255,
            blue: CGFloat(number & 0xff) / 255,
            alpha: 1
        )
    }

    // Hermes brand palette (mirrors the Desktop app's --ui-* / --theme-* CSS
    // variables) so this menu reads as part of Hermes. Blue is the primary accent
    // — matching the Desktop theme (--theme-primary #0053fd); provider brand
    // colours are used only as small secondary identity tints.
    static let hermesBlue = NSColor(activityHex: "0053fd")!        // --theme-primary / --ui-blue (primary accent)
    static let hermesGreen = NSColor(activityHex: "1f8a65")!       // --ui-green (connected / healthy)
    static let hermesOrange = NSColor(activityHex: "db704b")!      // --ui-orange (low / waiting)
    static let hermesRed = NSColor(activityHex: "cf2d56")!         // --ui-red (disconnected / error)
    static let hermesYellow = NSColor(activityHex: "c08532")!      // --ui-yellow (warning)
}

final class HoverGlowButton: NSButton {
    var glowColor: NSColor = .controlAccentColor {
        didSet {
            updateGlow()
        }
    }
    // When set, the button's fill/border/glow is a full circle (cornerRadius =
    // half the height) instead of a rounded rectangle — used for the round GitHub
    // mark so its chip matches the icon.
    var circular = false {
        didSet { if circular != oldValue { needsLayout = true } }
    }
    private var hoverArea: NSTrackingArea?
    private var hovering = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.masksToBounds = false
        updateGlow()
    }

    override func updateTrackingAreas() {
        if let hoverArea {
            removeTrackingArea(hoverArea)
        }
        let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        hoverArea = area
        super.updateTrackingAreas()
    }

    override func layout() {
        super.layout()
        let radius = circular ? min(bounds.width, bounds.height) / 2 : 7
        layer?.cornerRadius = radius
        layer?.shadowPath = CGPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        updateGlow(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateGlow(animated: true)
    }

    private func updateGlow(animated: Bool = false) {
        guard let layer else { return }
        // Always-on glow (colored fill + border + soft shadow) that intensifies
        // on hover, so the buttons read as glowing Hermes chips at rest. On hover
        // the change is ANIMATED — the fill/border/shadow ramp up together and the
        // chip gives a small lift — so the glow blooms in rather than snapping.
        let bg = glowColor.withAlphaComponent(hovering ? 0.34 : 0.16).cgColor
        let border = glowColor.withAlphaComponent(hovering ? 1.0 : 0.6).cgColor
        let shadowOpacity: Float = hovering ? 1.0 : 0.55
        let shadowRadius: CGFloat = hovering ? 13 : 6
        let scale: CGFloat = hovering ? 1.05 : 1.0

        layer.shadowColor = glowColor.cgColor
        layer.borderWidth = 1
        layer.shadowOffset = .zero

        if animated {
            let duration = hovering ? 0.22 : 0.3
            let timing = CAMediaTimingFunction(name: hovering ? .easeOut : .easeInEaseOut)
            func ramp(_ keyPath: String, to value: Any?, from: Any?) {
                let anim = CABasicAnimation(keyPath: keyPath)
                anim.fromValue = from
                anim.toValue = value
                anim.duration = duration
                anim.timingFunction = timing
                layer.add(anim, forKey: keyPath)
            }
            ramp("backgroundColor", to: bg, from: layer.backgroundColor)
            ramp("borderColor", to: border, from: layer.borderColor)
            ramp("shadowOpacity", to: shadowOpacity, from: layer.shadowOpacity)
            ramp("shadowRadius", to: shadowRadius, from: layer.shadowRadius)
            ramp("transform.scale", to: scale, from: layer.value(forKeyPath: "transform.scale"))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = bg
        layer.borderColor = border
        layer.shadowOpacity = shadowOpacity
        layer.shadowRadius = shadowRadius
        layer.setValue(scale, forKeyPath: "transform.scale")
        CATransaction.commit()
    }
}

// A transparent menu-row container that, the moment it lands in the menu's window,
// forces that window's appearance to the app's chosen theme. That re-themes the
// NATIVE menu vibrancy (which otherwise always renders in the system appearance),
// so the dropdown keeps its translucent effect in BOTH Light and Dark — and the
// semantic text/label colours resolve for the theme automatically. nil = follow
// the system.
final class ThemedMenuContainer: NSView {
    var forcedAppearance: NSAppearance?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.appearance = forcedAppearance
    }
}

// A themed menu row with a rounded brand-colour border on hover (optionally a
// steady border when `persistent`, and a soft outer glow when `hoverGlow`). Set
// `drawsBorder = false` where the hover cue is carried elsewhere (e.g. a provider
// row recolours its expand chevron), and `hoverHandler` to react to hover.
final class HoverRowView: NSView {
    var forcedAppearance: NSAppearance?
    var tint: NSColor = .controlAccentColor
    // A row that shouldn't react to its own hover (e.g. an expanded-section container).
    var respondsToHover = true
    // Whether hover adds a soft outer glow (source chips) vs a plain border.
    var hoverGlow = false
    // When false, the row draws no border/glow at all.
    var drawsBorder = true
    // Called on hover enter/exit so the owner can react (e.g. tint the chevron).
    var hoverHandler: ((Bool) -> Void)?
    var persistent = false {
        didSet { if persistent != oldValue { refresh(animated: true) } }
    }
    // Picked up by a drag: solid, with a shadow, so it floats over the rows it passes.
    var lifted = false {
        didSet { if lifted != oldValue { refresh(animated: true) } }
    }
    private let strokeLayer = CAShapeLayer()
    private var hoverArea: NSTrackingArea?
    private var hovering = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        wantsLayer = true
        layer?.masksToBounds = false
        strokeLayer.fillColor = NSColor.clear.cgColor
        strokeLayer.lineWidth = 1
        strokeLayer.masksToBounds = false
        strokeLayer.shadowOffset = .zero
        strokeLayer.shadowOpacity = 0
        layer?.addSublayer(strokeLayer)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.appearance = forcedAppearance
    }

    override func layout() {
        super.layout()
        let path = CGPath(roundedRect: bounds.insetBy(dx: 6, dy: 2), cornerWidth: 8, cornerHeight: 8, transform: nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        strokeLayer.path = path
        strokeLayer.shadowPath = path
        CATransaction.commit()
        refresh()
    }

    override func updateTrackingAreas() {
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        hoverArea = area
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        guard respondsToHover else { return }
        hovering = true
        hoverHandler?(true)
        refresh(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        guard respondsToHover else { return }
        hovering = false
        hoverHandler?(false)
        refresh(animated: true)
    }

    func refresh(animated: Bool = false) {
        // A crisp brand-colour border (no fill — a fill washed out the row text).
        // The soft outer glow appears only on hover when `hoverGlow` is set.
        let border: CGColor
        let width: CGFloat
        if drawsBorder && hovering {
            border = tint.withAlphaComponent(1.0).cgColor
            width = 1.5
        } else if lifted || (drawsBorder && persistent) {
            border = tint.withAlphaComponent(0.7).cgColor
            width = 1.5
        } else {
            border = NSColor.clear.cgColor
            width = 1
        }
        var fill = NSColor.clear.cgColor
        if lifted {
            effectiveAppearance.performAsCurrentDrawingAppearance { fill = NSColor.windowBackgroundColor.cgColor }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        if animated { CATransaction.setAnimationDuration(0.16) }
        strokeLayer.fillColor = fill
        strokeLayer.strokeColor = border
        strokeLayer.lineWidth = width
        strokeLayer.shadowColor = lifted ? NSColor.black.cgColor : tint.cgColor
        strokeLayer.shadowOpacity = lifted ? 0.35 : (drawsBorder && hovering && hoverGlow) ? 0.8 : 0
        strokeLayer.shadowRadius = 4
        CATransaction.commit()
    }
}

// One source's provider rows as a single menu item. NSMenu clips a view to its own
// item, so rows that pass each other in a drag have to be siblings in here. The first
// `movable` rows (the shown providers) can be dragged; hidden ones stay tucked below.
// Each row's identifier is its provider; `dropped` gets them all in their new order.
final class ProviderListView: NSView {
    // Rebuilding the menu mid-drag would pull the row out from under the mouse.
    private(set) static var dragging = false
    private var rows: [HoverRowView]
    private let movable: Int
    private let dropped: ([String]) -> Void

    init(rows: [HoverRowView], movable: Int, dropped: @escaping ([String]) -> Void) {
        self.rows = rows
        self.movable = movable
        self.dropped = dropped
        super.init(frame: NSRect(x: 0, y: 0, width: 360, height: Self.height(rows)))
        wantsLayer = true
        rows.forEach(addSubview)
        stack { $0.setFrameOrigin($1) }
    }

    required init?(coder: NSCoder) { nil }

    private static func height(_ rows: some Sequence<HoverRowView>) -> CGFloat { rows.reduce(0) { $0 + $1.frame.height } }

    // Rows from the top down; `place` puts each one at its origin.
    private func stack(_ place: (HoverRowView, NSPoint) -> Void) {
        var y = Self.height(rows)
        for row in rows {
            y -= row.frame.height
            place(row, NSPoint(x: 0, y: y))
        }
    }

    func movableRow(containing view: NSView) -> HoverRowView? {
        guard movable > 1, !Self.dragging else { return nil }
        return rows[..<movable].first { view.isDescendant(of: $0) }
    }

    // Carry `row` with the mouse until it's let go, its neighbours making room.
    func drag(_ row: HoverRowView, from start: NSPoint) {
        Self.dragging = true
        row.lifted = true
        addSubview(row, positioned: .above, relativeTo: nil)
        let others = rows[..<movable].filter { $0 !== row }
        let hidden = rows[movable...]
        let top = Self.height(rows), lowest = Self.height(hidden)
        let hold = start.y - row.frame.minY
        while let event = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]), event.type == .leftMouseDragged {
            NSCursor.closedHand.set()
            row.setFrameOrigin(NSPoint(x: 0, y: min(max(event.locationInWindow.y - hold, lowest), top - row.frame.height)))
            // It takes the slot it is nearest to, whatever the heights of the others.
            var slot = 0, y = top
            for (index, other) in others.enumerated() {
                y -= other.frame.height
                if row.frame.maxY < y + other.frame.height / 2 { slot = index + 1 }
            }
            let order = others[..<slot] + [row] + others[slot...] + hidden
            guard rows != Array(order) else { continue }
            rows = Array(order)
            settle(except: row)
        }
        NSCursor.arrow.set()
        row.lifted = false
        settle()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleTime) { [rows, dropped] in
            Self.dragging = false
            dropped(rows.compactMap { $0.identifier?.rawValue })
        }
    }

    private static let settleTime = 0.15

    private func settle(except dragged: HoverRowView? = nil) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.settleTime
            stack { if $0 !== dragged { $0.animator().setFrameOrigin($1) } }
        }
    }
}

// A provider row's click target: a click works the row, a drag moves it.
final class ProviderRowButton: NSButton {
    override func mouseDown(with event: NSEvent) {
        // NSButton's own tracking swallows a drag, so follow the mouse here.
        let start = event.locationInWindow
        let list = sequence(first: self as NSView, next: \.superview).lazy.compactMap { $0 as? ProviderListView }.first
        let row = list?.movableRow(containing: self)
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                if bounds.contains(convert(next.locationInWindow, from: nil)) { sendAction(action, to: target) }
                return
            }
            if let list, let row, abs(next.locationInWindow.y - start.y) > 4 {
                NSApp.postEvent(next, atStart: true)   // the row follows this move too: a flick has only one
                return list.drag(row, from: start)
            }
        }
    }
}

final class HoverGlowSwitch: NSSwitch {
    private var hoverArea: NSTrackingArea?
    private var hovering = false
    var glowEnabled = false {
        didSet {
            updateGlow()
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.masksToBounds = false
        updateGlow()
    }

    override func updateTrackingAreas() {
        if let hoverArea {
            removeTrackingArea(hoverArea)
        }
        let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        hoverArea = area
        super.updateTrackingAreas()
    }

    override func layout() {
        super.layout()
        layer?.shadowPath = CGPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), cornerWidth: 11, cornerHeight: 11, transform: nil)
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        updateGlow()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateGlow()
    }

    private func updateGlow() {
        let color = glowEnabled ? NSColor.systemPurple : NSColor.secondaryLabelColor
        layer?.backgroundColor = color.withAlphaComponent(glowEnabled ? (hovering ? 0.22 : 0.11) : (hovering ? 0.055 : 0)).cgColor
        layer?.borderColor = color.withAlphaComponent(glowEnabled ? (hovering ? 0.82 : 0.48) : (hovering ? 0.2 : 0.08)).cgColor
        layer?.borderWidth = 1
        layer?.shadowColor = color.cgColor
        layer?.shadowOpacity = glowEnabled ? (hovering ? 0.9 : 0.48) : (hovering ? 0.12 : 0)
        layer?.shadowRadius = glowEnabled ? (hovering ? 10 : 6) : (hovering ? 3 : 0)
        layer?.shadowOffset = .zero
    }
}

final class TransparentMenuEffectView: NSVisualEffectView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.isOpaque = false
        window?.backgroundColor = .clear
        window?.alphaValue = 0.94
        window?.contentView?.wantsLayer = true
        window?.contentView?.layer?.backgroundColor = NSColor.clear.cgColor
    }
}

// A pet as Hermes ships it: discovered from ~/.hermes/pets/<id>/pet.json so the
// menu-bar adopts whatever pets Hermes has installed (not a hardcoded sprite).
struct PetInfo: Equatable {
    let id: String
    let displayName: String
    let spritesheetURL: URL
    let thumbnailURL: URL?
}

// One drawn companion: a synthesized provider "activity" plus the pet art chosen
// for that provider. Each tile carries its own pet, so every provider can have a
// different companion shown at once.
// One running session's mark in the pet UI: a provider-coloured dot. It's shown
// only while the session is running and removed the moment it finishes.
struct SessionMark: Equatable {
    let hex: String     // provider colour
    let busy: Bool      // actively processing (bright pulse) vs idle (dim)
    // The gateway flagged this session as WAITING FOR YOU. `needsInput` = a plain
    // input prompt; `needsPermission` = a permission / approval prompt. Either draws
    // an attention badge on the point and makes the pet WAVE — never the error
    // animation, since it isn't an error. Permission takes visual priority.
    var needsInput: Bool = false
    var needsPermission: Bool = false
}

// A live session on the connected Hermes gateway.
struct GatewaySession: Equatable {
    enum State { case running, needsInput, needsPermission }
    let provider: String   // the provider it runs on now; "" until the gateway knows
    let vendor: String     // its model's vendor, which stands in until then
    let state: State
}

struct PetTile: Equatable {
    let instance: ProviderActivityInstance
    let pet: PetInfo?
    // How many running sessions this one pet stands in for.
    var sessionCount: Int = 1
    // One mark per session — a graphic for every session, in its provider colour,
    // plus a check for any that just completed.
    var sessions: [SessionMark] = []
    // Which source this pet belongs to (GatewayKind rawValue), so a right-click
    // "Turn Off" can disable the right source's pet. Empty for placeholders.
    var sourceKey: String = ""
}

// What a pet does between the loops of its sheet, if a tricks.json sits beside it (Kotaro):
// things of its own, and games with the points of the running sessions. A frame every 0.1 s.
struct PetTricks {
    struct Trick: Decodable {
        let name: String
        let frames: [Int]
        let ball: [[Int]]?   // a game: the middle of the point in each frame, and a 1 while it's behind the pet
        let train: Int?      // the points of up to maxPoints sessions go that way, each so many frames after the one before it
        let idle: Bool?      // only while nothing runs

        // Where the point of a game is, and how far it has left its place in the row (0…1).
        func point(at tick: Int) -> (x: CGFloat, y: CGFloat, away: CGFloat, behind: Bool) {
            let way = ball ?? [[0, 0]], now = min(max(tick, 0), way.count - 1)
            let left = way.firstIndex { $0 != way[0] } ?? 0, back = way.lastIndex { $0 != way[0] } ?? 0
            let away = max(0, min(now - left + 1, back + 1 - now, 4))
            return (CGFloat(way[now][0]), CGFloat(way[now][1]), CGFloat(away) / 4, way[now].count > 2)
        }
    }
    let sheet: NSImage
    let frame: NSSize
    let tricks: [Trick]

    init?(of pet: PetInfo) {
        struct File: Decodable { let frame: [CGFloat]; let tricks: [Trick] }
        var folder = pet.spritesheetURL.deletingLastPathComponent()
        // A plain copy of one of the app's own pets, without its tricks, does the app's.
        if let own = PetCatalog.bundledDir?.appendingPathComponent(pet.id),
           !FileManager.default.fileExists(atPath: folder.appendingPathComponent("tricks.json").path),
           FileManager.default.contentsEqual(atPath: pet.spritesheetURL.path, andPath: own.appendingPathComponent(pet.spritesheetURL.lastPathComponent).path) {
            folder = own
        }
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("tricks.json")),
              let file = try? JSONDecoder().decode(File.self, from: data), file.frame.count == 2, file.frame.allSatisfy({ $0 >= 1 }),
              let sheet = ActivityPetsView.decodedSprite(at: folder.appendingPathComponent("tricks.webp")) else { return nil }
        self.sheet = sheet
        frame = NSSize(width: file.frame[0], height: file.frame[1])
        // A pet of your own can come with anything: leave out what the sheet doesn't hold.
        let count = Int(sheet.size.width / frame.width) * Int(sheet.size.height / frame.height)
        tricks = file.tricks.filter { trick in
            let way = trick.ball ?? trick.frames.map { _ in [0, 0] }
            return !trick.frames.isEmpty && trick.frames.allSatisfy((0..<count).contains)
                && way.count == trick.frames.count && way.allSatisfy { $0.count > 1 }
                && (0...trick.frames.count).contains(trick.train ?? 0)
        }
    }

    // Where a frame is in the sheet.
    func source(_ index: Int) -> NSRect {
        let across = Int(sheet.size.width / frame.width)
        return NSRect(x: CGFloat(index % across) * frame.width, y: sheet.size.height - CGFloat(index / across + 1) * frame.height,
                      width: frame.width, height: frame.height)
    }
}

enum PetCatalog {
    static var petsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hermes/pets")
    }
    // Pets downloaded via a REMOTE Hermes Desktop land on the gateway, not here;
    // the app syncs them into this cache so they show up locally.
    static var cacheDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hermes/pets-cache")
    }

    // Pets hidden from the picker: the Lulu capybaras and cats. Nukey (Hermes's
    // default) and the petdex pets (Boba, Capy, Scoop, …) are all offered.
    static func isHidden(_ id: String) -> Bool {
        let lower = id.lowercased()
        return lower.hasPrefix("lulu") || lower.hasSuffix("cat")
    }

    // The pets that come with the app (Kotaro).
    static var bundledDir: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("pets")
    }

    static func installed() -> [PetInfo] {
        let fm = FileManager.default
        var pets: [PetInfo] = []
        var seen = Set<String>()
        // Local pets dir wins over the app's own and the gateway cache (scanned first).
        let homePets = AppDelegate.location("hermes").url.appendingPathComponent("pets")
        let bases = (homePets.standardizedFileURL == petsDir.standardizedFileURL ? [] : [homePets]) + [petsDir, bundledDir, cacheDir].compactMap { $0 }
        for base in bases {
            guard let entries = try? fm.contentsOfDirectory(
                at: base, includingPropertiesForKeys: [.isDirectoryKey]
            ) else { continue }
            for dir in entries {
                let name = dir.lastPathComponent
                if name.hasPrefix(".") { continue }
                let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                guard isDir else { continue }
                guard let data = try? Data(contentsOf: dir.appendingPathComponent("pet.json")),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { continue }
                let id = (obj["id"] as? String) ?? name
                if seen.contains(id) || isHidden(id) { continue }
                let sheet = dir.appendingPathComponent((obj["spritesheetPath"] as? String) ?? "spritesheet.webp")
                guard fm.fileExists(atPath: sheet.path) else { continue }
                seen.insert(id)
                let display = (obj["displayName"] as? String) ?? id.capitalized
                // Thumbnails: the pet's own catalog first, then the local one, then a cached copy.
                let thumb = [base.appendingPathComponent(".thumbs/\(id).png"),
                             petsDir.appendingPathComponent(".thumbs/\(id).png"),
                             dir.appendingPathComponent("thumbnail.png")].first { fm.fileExists(atPath: $0.path) }
                pets.append(PetInfo(id: id, displayName: display, spritesheetURL: sheet, thumbnailURL: thumb))
            }
        }
        return pets.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    // The active pet: the user's saved choice if still installed, else the first
    // installed pet (Hermes ships "nukey" by default).
    static func selected() -> PetInfo? {
        let all = installed()
        if let saved = UserDefaults.standard.string(forKey: "selectedPet"),
           let match = all.first(where: { $0.id == saved }) {
            return match
        }
        return all.first
    }

    // The pet chosen for a given key (a source: "hermes" / "local"). Falls back
    // to the global selection when that key has no explicit choice yet, so a
    // fresh install still shows a companion for every source.
    static func selected(forKey key: String) -> PetInfo? {
        let all = installed()
        if let saved = UserDefaults.standard.string(forKey: "selectedPet.\(key)"),
           let match = all.first(where: { $0.id == saved }) {
            return match
        }
        return selected()
    }

    static func setSelected(_ id: String, forKey key: String) {
        UserDefaults.standard.set(id, forKey: "selectedPet.\(key)")
    }

    // A small still image of a pet — its thumbnail if one exists, otherwise the
    // idle frame cropped from its spritesheet — so the UI can always show the
    // ACTUAL pet (most installed pets ship only a spritesheet, no thumbnail).
    static func petImage(_ pet: PetInfo, size: CGFloat = 20) -> NSImage? {
        if let url = pet.thumbnailURL, let img = NSImage(contentsOf: url) {
            img.size = NSSize(width: size, height: size)
            return img
        }
        guard let sheet = NSImage(contentsOf: pet.spritesheetURL) else { return nil }
        let frameW: CGFloat = 192, frameH: CGFloat = 208   // idle frame = row 0, col 0
        let source = NSRect(x: 0, y: sheet.size.height - frameH, width: frameW, height: frameH)
        let out = NSImage(size: NSSize(width: size, height: size))
        out.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .none
        let scale = min(size / frameW, size / frameH)
        let w = frameW * scale, h = frameH * scale
        sheet.draw(in: NSRect(x: (size - w) / 2, y: (size - h) / 2, width: w, height: h),
                   from: source, operation: .sourceOver, fraction: 1)
        out.unlockFocus()
        return out
    }

    // Whether a key (source) shows a pet at all (defaults on). Lets you activate
    // a pet per source from the menu.
    static func petEnabled(forKey key: String) -> Bool {
        UserDefaults.standard.object(forKey: "petEnabled.\(key)") == nil
            || UserDefaults.standard.bool(forKey: "petEnabled.\(key)")
    }

    static func setPetEnabled(_ on: Bool, forKey key: String) {
        UserDefaults.standard.set(on, forKey: "petEnabled.\(key)")
    }
}

final class ActivityPetsView: NSView {
    static let tileWidth: CGFloat = 56
    static let tileHeight: CGFloat = 74   // extra room at the bottom for a session-dots row
    static let tileGap: CGFloat = 5
    static let maxPoints = 4              // points that fit side by side under a pet
    private var phase = 0
    private var animationTimer: Timer?
    private var dragDistance: CGFloat = 0
    private var lastDragLocation: NSPoint?
    private var toolTipTags: [NSView.ToolTipTag] = []
    // Hermes sprite frames are a fixed 192×208 (agent/pet/constants FRAME_W/H);
    // the column/row counts are derived from each sheet so any atlas shape fits
    // (8×9 Codex, 9×8 legacy, or the 8×11 sheets that add a sleep row 10).
    static let frameW: CGFloat = 192
    static let frameH: CGFloat = 208
    // One pet per tile. Sprite / thumbnail images are cached by pet id so the
    // per-frame redraw (every 0.16s) never re-reads them from disk.
    private var sheetCache: [String: NSImage] = [:]
    private var thumbCache: [String: NSImage] = [:]
    // How many frames each row actually uses, per pet. Sheets are left-packed and
    // rows vary in length (e.g. the "duck" packs 4 frames where Nukey packs 8), so
    // we loop each row's real frame count instead of a fixed guess — otherwise a
    // short row runs into blank cells and the pet flickers/vanishes. Derived once
    // per sheet by scanning alpha (see detectFramesPerRow) and cached by pet id.
    private var frameCounts: [String: [Int]] = [:]
    private var tricks: [String: PetTricks] = [:]
    // What a pet with tricks is up to.
    struct Play {
        var tick: Int?                       // how far into its trick it is; nil while it keeps to its sheet
        var trick = -1                       // the one it does now, or did last
        var wait = Int.random(in: 20...50)   // ticks until the next one
        var bag: [Int] = []                  // the ones still to come before any comes again
        var point = 0, hex = ""              // the point it picked for a game
    }
    private var plays: [String: Play] = [:]
    static var reducesMotion = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var onMove: ((CGFloat, CGFloat) -> Void)?
    var onSelect: ((ProviderActivityInstance) -> Void)?
    // Right-click actions: turn a source's pet off, or resize all the pets.
    var onTurnOff: ((PetTile) -> Void)?
    var onScaleChanged: (() -> Void)?
    // A user-chosen magnification for the whole pet strip (right-click → Pet Size).
    // Drawing stays in logical tile coordinates; the view just scales up, and
    // hit-testing / tooltips divide back down. Three fixed sizes.
    static let petSizes: [(name: String, value: CGFloat)] = [
        ("Small", 1.0), ("Medium", 1.5), ("Large", 2.0)
    ]
    var scale: CGFloat = {
        let saved = CGFloat(UserDefaults.standard.double(forKey: "petScale"))
        // Snap to the nearest known size (default Small) so a stale value is safe.
        return petSizes.min { abs($0.value - saved) < abs($1.value - saved) }
            .map { abs($0.value - saved) < 0.25 ? $0.value : 1 } ?? 1
    }()
    // The tile the context menu was opened over (so its menu items act on it).
    private var contextTile: PetTile?
    var tiles: [PetTile] = [] {
        didSet {
            loadArt()
            plays = plays.filter { play in tiles.contains { player($0) == play.key } }    // a pet that comes back starts afresh
            rebuildToolTips()
            needsDisplay = true
        }
    }

    static func decodedSprite(at url: URL) -> NSImage? {
        guard let image = NSImage(contentsOf: url),
              let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let bitmap = CGContext(data: nil, width: source.width, height: source.height,
                                     bitsPerComponent: 8, bytesPerRow: source.width * 4,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bitmap.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        guard let decoded = bitmap.makeImage() else { return nil }
        return NSImage(cgImage: decoded, size: image.size)
    }

    private func loadArt() {
        for tile in tiles {
            guard let pet = tile.pet else { continue }
            if sheetCache[pet.id] == nil, let img = Self.decodedSprite(at: pet.spritesheetURL) {
                sheetCache[pet.id] = img
                frameCounts[pet.id] = Self.detectFramesPerRow(img)
                tricks[pet.id] = PetTricks(of: pet)
            }
            if thumbCache[pet.id] == nil, let url = pet.thumbnailURL, let img = NSImage(contentsOf: url) {
                thumbCache[pet.id] = img
            }
        }
    }

    // Count the left-packed frames in each row of a sprite sheet by scanning the
    // alpha channel: a row's frame count is how many leading columns hold visible
    // pixels. Cheap (sampled, once per sheet) and lets any atlas shape animate
    // without a hard-coded frames-per-row. Returns [] if the bitmap is unreadable,
    // in which case drawNukey falls back to a sensible default.
    private static func detectFramesPerRow(_ image: NSImage) -> [Int] {
        guard let rep = NSBitmapImageRep(data: image.tiffRepresentation ?? Data()),
              let data = rep.bitmapData else { return [] }
        let fw = Int(frameW), fh = Int(frameH)
        let pw = rep.pixelsWide, ph = rep.pixelsHigh
        guard fw > 0, fh > 0, pw >= fw, ph >= fh else { return [] }
        let cols = pw / fw, rows = ph / fh
        let bpr = rep.bytesPerRow, bpp = rep.bitsPerPixel / 8, spp = rep.samplesPerPixel
        let hasAlpha = rep.hasAlpha && spp >= 4
        let alphaOffset = rep.bitmapFormat.contains(.alphaFirst) ? 0 : spp - 1
        // No alpha channel ⇒ can't tell blanks apart; treat every column as used.
        guard hasAlpha else { return Array(repeating: cols, count: rows) }
        func occupied(colX: Int, rowY: Int) -> Bool {
            var y = rowY
            while y < rowY + fh {
                var x = colX
                while x < colX + fw {
                    if Int(data[y * bpr + x * bpp + alphaOffset]) > 16 { return true }
                    x += 4   // sparse sample — plenty to spot a non-empty frame
                }
                y += 4
            }
            return false
        }
        var out: [Int] = []
        out.reserveCapacity(rows)
        for r in 0..<rows {
            var count = 0
            for c in 0..<cols {
                if occupied(colX: c * fw, rowY: r * fh) { count += 1 } else { break }
            }
            out.append(max(count, 1))
        }
        return out
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // 10 fps redraw drives the smooth bob/pulse; the sprite frame advances
        // every 2 ticks (→ a calm 5 fps, see drawNukey), so each frame is held for
        // exactly the same time — even, not staggered. The 1680 wrap is a multiple
        // of every frame count (1…8) and of the sin periods, so nothing jumps when
        // the counter rolls over.
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            phase = (phase + 1) % 1680
            tiles.forEach(step)
            needsDisplay = true
        }
        // Run in .common modes so the pet keeps animating while the status-bar
        // menu is open (menu tracking switches the run loop to event-tracking
        // mode, where a default-mode timer would be paused).
        RunLoop.current.add(timer, forMode: .common)
        animationTimer = timer
    }

    required init?(coder: NSCoder) {
        nil
    }

    deinit {
        animationTimer?.invalidate()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        dragDistance = 0
        lastDragLocation = NSEvent.mouseLocation
    }

    override func mouseDragged(with event: NSEvent) {
        let current = NSEvent.mouseLocation
        guard let previous = lastDragLocation else { return }
        let deltaX = current.x - previous.x
        let deltaY = current.y - previous.y
        dragDistance += hypot(deltaX, deltaY)
        lastDragLocation = current
        onMove?(deltaX, deltaY)
    }

    override func mouseUp(with event: NSEvent) {
        lastDragLocation = nil
        guard dragDistance < 4, let instance = instance(at: convert(event.locationInWindow, from: nil)) else { return }
        onSelect?(instance)
    }

    // Right-click: a small menu to resize the pets (three sizes) or turn one off.
    override func rightMouseDown(with event: NSEvent) {
        contextTile = tile(at: convert(event.locationInWindow, from: nil))
        let menu = NSMenu()

        let sizeMenu = NSMenu()
        for (index, option) in Self.petSizes.enumerated() {
            let item = NSMenuItem(title: option.name, action: #selector(setSize(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.state = abs(scale - option.value) < 0.01 ? .on : .off
            sizeMenu.addItem(item)
        }
        let sizeItem = NSMenuItem(title: "Pet Size", action: nil, keyEquivalent: "")
        sizeItem.submenu = sizeMenu
        menu.addItem(sizeItem)

        if let tile = contextTile, !tile.sourceKey.isEmpty {
            menu.addItem(.separator())
            let off = NSMenuItem(title: "Turn Off \(tile.instance.profile) Pet",
                                 action: #selector(turnOffPet), keyEquivalent: "")
            off.target = self
            menu.addItem(off)
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func setSize(_ sender: NSMenuItem) {
        guard Self.petSizes.indices.contains(sender.tag) else { return }
        scale = Self.petSizes[sender.tag].value
        UserDefaults.standard.set(Double(scale), forKey: "petScale")
        rebuildToolTips()
        needsDisplay = true
        onScaleChanged?()   // let the panel resize to fit
    }

    @objc private func turnOffPet() {
        guard let tile = contextTile else { return }
        onTurnOff?(tile)
    }

    private func tile(at point: NSPoint) -> PetTile? {
        // Points arrive in (scaled-up) view space; map back to logical tile space.
        let logical = NSPoint(x: point.x / scale, y: point.y / scale)
        let step = Self.tileWidth + Self.tileGap
        let index = Int(logical.x / step)
        guard tiles.indices.contains(index) else { return nil }
        let rect = NSRect(x: CGFloat(index) * step, y: 0, width: Self.tileWidth, height: Self.tileHeight)
        return rect.contains(logical) ? tiles[index] : nil
    }

    private func instance(at point: NSPoint) -> ProviderActivityInstance? {
        tile(at: point)?.instance
    }

    private func rebuildToolTips() {
        // No hover tooltips on the closed-menu pet points — the points speak for
        // themselves; a tooltip popping up on hover while the menu is closed was
        // noise. Clear any previously-installed tags.
        toolTipTags.forEach(removeToolTip)
        toolTipTags = []
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        guard let tile = tile(at: point) else { return "Provider quotas" }
        let instance = tile.instance
        if instance.key == "needs-login" {
            return instance.profile == "No source"
                ? "Nothing enabled — enable Hermes or Local"
                : "\(instance.profile) disconnected — sign in to see quotas"
        }
        let state: String
        switch instance.status {
        case "error", "failed": state = "Not working"
        case "waiting":         state = "Needs attention"
        case "recovered":       state = "Quota back"
        case "completed":       state = "Done"
        case "sleeping":        state = "Idle"
        default:                state = "Working"
        }
        // With several sessions, one pet stands in for all of them — name the count
        // and the provider they use; otherwise show the single session's detail.
        if tile.sessionCount > 1 {
            let provider = instance.providerLabel.isEmpty ? "" : "\(instance.providerLabel) "
            return "\(instance.profile) · \(tile.sessionCount) \(provider)sessions · \(state)"
        }
        let detail = instance.title.isEmpty ? "" : " · \(instance.title)"
        return "\(instance.profile)\(detail) · \(state)"
    }

    private func profileColor(_ profile: String) -> NSColor {
        var hash: UInt32 = 0
        for scalar in profile.unicodeScalars {
            hash = hash &* 31 &+ UInt32(scalar.value)
        }
        return NSColor(calibratedHue: CGFloat(hash % 360) / 360, saturation: 0.62, brightness: 0.94, alpha: 1)
    }

    private func drawNukey(_ instance: ProviderActivityInstance, image: NSImage?, thumbnail: NSImage?, rowFrames: [Int], in destination: NSRect) {
        // No artificial per-frame position offset in ANY state — the pet moves
        // purely through its own sprite frames, so it animates smoothly and never
        // shakes/jitters. (The error/failed state used to add a ±1.8px left-right
        // wobble every frame — that was the "shaking"; the waiting/working states
        // added sine bobs — all removed so every state just "moves properly".)
        let target = destination
        if let image {
            let frameWidth = Self.frameW
            let frameHeight = Self.frameH
            let now = Date().timeIntervalSince1970 * 1000
            // Canonical Hermes/petdex row taxonomy (agent/pet/constants
            // CODEX_STATE_ROWS): every pet's sheet lays its rows out the same
            // way, so this mapping animates ANY pet correctly — nukey, cosmo, …
            //   0 idle · 1 running-right · 2 running-left · 3 waving
            //   4 jumping · 5 failed · 6 waiting · 7 running · 8 review
            let row: Int
            switch instance.status {
            case "working":            row = 7   // running → actively working
            case "waiting":            row = 3   // needs your input → WAVE for attention
            case "recovered":          row = 3   // quota just reset → WAVE to celebrate
            case "error", "failed":    row = 5   // failed → in trouble
            case "completed":
                // celebrate (jump) briefly, then settle back to idle
                row = (now - (instance.completedAt ?? now) < 1_800) ? 4 : 0
            case "sleeping":           row = 0   // dormant/idle → the pet's own idle
            default:                   row = 0   // idle
            }
            // Step across only the frames this row actually holds (left-packed),
            // so a short row (e.g. the duck's 4-frame idle) loops cleanly instead
            // of stepping into blank cells. Fall back to 6 if we couldn't measure.
            let rowFrameCount = max(rowFrames.indices.contains(row) ? rowFrames[row] : 6, 1)
            // Advance one frame every 2 redraw ticks — a steady ~5 fps where every
            // frame is held for exactly the same time, so the walk/idle cycle reads
            // as lively but even, not staggered or rushed. (1680/2 = 840 is a
            // multiple of every frame count, so the loop stays even across the wrap.)
            let frame = (phase / 2) % rowFrameCount
            let source = NSRect(
                x: CGFloat(frame) * frameWidth,
                y: image.size.height - CGFloat(row + 1) * frameHeight,
                width: frameWidth,
                height: frameHeight
            )
            drawFrame(source, of: image, in: target)
            return
        }
        thumbnail?.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1)
    }

    private func drawFrame(_ source: NSRect, of sheet: NSImage, in target: NSRect) {
        let previousInterpolation = NSGraphicsContext.current?.imageInterpolation
        NSGraphicsContext.current?.imageInterpolation = .none
        sheet.draw(in: target, from: source, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
        if let previousInterpolation {
            NSGraphicsContext.current?.imageInterpolation = previousInterpolation
        }
    }

    // What the row under a pet shows: a point for each session while they fit side by
    // side; more than that, a point for each provider colour with how many sessions it
    // stands for. The ones waiting for you are kept apart, unless that makes too many
    // points as well: then their badge goes on the colour's one point.
    static func points(_ marks: [SessionMark]) -> [(mark: SessionMark, count: Int)] {
        guard marks.count > maxPoints else { return marks.map { ($0, 1) } }
        func gathered(_ together: (SessionMark, SessionMark) -> Bool) -> [(mark: SessionMark, count: Int)] {
            var points: [(mark: SessionMark, count: Int)] = []
            for mark in marks {
                guard let index = points.firstIndex(where: { together($0.mark, mark) }) else {
                    points.append((mark, 1))
                    continue
                }
                let (shown, count) = points[index]
                points[index] = (SessionMark(hex: mark.hex, busy: shown.busy || mark.busy, needsInput: shown.needsInput || mark.needsInput,
                                             needsPermission: shown.needsPermission || mark.needsPermission), count + 1)
            }
            return points
        }
        let points = gathered(==)
        return points.count > maxPoints ? gathered { $0.hex == $1.hex } : points
    }

    // The number on a point: white, or dark on a light colour (opencode's sky blue).
    static func ink(on color: NSColor) -> NSColor {
        (color.usingColorSpace(.genericGamma22Gray)?.whiteComponent ?? 0) > 0.63 ? NSColor(white: 0.08, alpha: 1) : .white
    }

    private func player(_ tile: PetTile) -> String { "\(tile.sourceKey)/\(tile.pet?.id ?? "")" }

    // The points in a game: the one the pet picked, or another of that colour once it's gone, and in a train
    // the running ones after it, as many as make it home before the trick is over.
    private func inPlay(_ play: Play, train: Bool, _ marks: [SessionMark]) -> [Int] {
        let running = marks.indices.filter { marks[$0].busy }, same = running.filter { marks[$0].hex == play.hex }
        guard let first = same.contains(play.point) ? play.point : same.first else { return [] }
        return train ? Array((running.filter { $0 >= first } + running.filter { $0 < first }).prefix(Self.maxPoints)) : [first]
    }

    // One tick of what a pet with tricks is up to. It keeps to its sheet for a while, then does a trick: each one
    // once before any comes again. It drops everything for a session that waits for you or a source that fails.
    private func step(_ tile: PetTile) {
        guard let tricks = tile.pet.flatMap({ self.tricks[$0.id] })?.tricks else { return }
        let marks = Self.points(tile.sessions).map { $0.mark }, running = marks.contains(where: \.busy)
        let free = (tile.instance.status == "working" || tile.instance.sleeping) && !Self.reducesMotion()
        func fits(_ trick: PetTricks.Trick) -> Bool { free && (running ? trick.idle != true : trick.ball == nil) }

        var play = plays[player(tile)] ?? Play()
        defer { plays[player(tile)] = play }
        if let tick = play.tick {
            let trick = tricks[play.trick]
            if tick + 1 < trick.frames.count, fits(trick), trick.ball == nil || !inPlay(play, train: false, marks).isEmpty {
                play.tick = tick + 1
                return
            }
            play.tick = nil
            play.wait = running ? .random(in: 40...90) : .random(in: 80...200)
        }
        play.wait = min(play.wait - 1, running ? 90 : 200)
        guard play.wait <= 0, free else { return }
        if !play.bag.contains(where: { fits(tricks[$0]) }) {
            play.bag = tricks.indices.filter { $0 != play.trick }.shuffled() + tricks.indices.filter { $0 == play.trick }
        }
        guard let next = play.bag.firstIndex(where: { fits(tricks[$0]) }) else { return }
        play.trick = play.bag.remove(at: next)
        play.tick = 0
        if let point = marks.indices.filter({ marks[$0].busy }).randomElement() {
            play.point = point
            play.hex = marks[point].hex
        }
    }

    private static let pointFont = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .bold)
    private static let disc: CGFloat = 2      // hugs its point
    private typealias Point = (mark: SessionMark, number: NSAttributedString?, rect: NSRect)

    private static func pill(_ rect: NSRect) -> NSBezierPath {
        NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
    }

    // The row under a pet, around its middle, and how much it shrinks to fit the tile.
    private static func row(_ marks: [SessionMark]) -> (points: [Point], scale: CGFloat) {
        guard !marks.isEmpty else { return ([], 1) }
        let points = Self.points(marks).map { mark, count -> (mark: SessionMark, number: NSAttributedString?, size: NSSize) in
            guard count > 1 else { return (mark, nil, NSSize(width: 6, height: 6)) }
            let number = NSAttributedString(string: "\(count)", attributes: [.font: pointFont, .foregroundColor: ink(on: NSColor(activityHex: mark.hex) ?? .hermesBlue)])
            return (mark, number, NSSize(width: max(11, ceil(number.size().width) + 6), height: 11))
        }
        let gap: CGFloat = 3    // keeps the glows apart
        let width = points.reduce(0) { $0 + $1.size.width + 2 * disc } + gap * CGFloat(points.count - 1)
        // A badge on the last point reaches past its disc.
        let badge: CGFloat = points.last.map { $0.mark.needsInput || $0.mark.needsPermission } == true ? 3.6 : 0
        // Centred under the pet, clear of the bottom edge so the glow isn't clipped, and
        // moved over or shrunk when it must be to fit the FIXED tile width — points never overlap.
        let room = tileWidth - 2, scale = min(1, room / (width + badge))
        var x = min(-width / 2, room / scale / 2 - badge - width)
        return (points.map { point in
            defer { x += point.size.width + 2 * disc + gap }
            return (point.mark, point.number, NSRect(x: x + disc, y: -point.size.height / 2, width: point.size.width, height: point.size.height))
        }, scale)
    }

    // One point, in the colour of the provider its session runs on — glowing while busy, plain while it waits for you.
    private func drawPoint(_ mark: SessionMark, _ number: NSAttributedString?, in rect: NSRect, beat: Int) {
        // Small orange "input" badge at a point's top-right (waiting for you) —
        // sits mostly OUTSIDE the point so its own colour still shows.
        // A "needs you" ICON at the point's TOP-RIGHT (no ring) — same amber chip
        // across ALL providers so it reads consistently, with a thin dark rim so
        // it pops on any point colour. Shape says which kind: a caret for input.
        func drawInputBadge(_ dotRect: NSRect) {
            let bd: CGFloat = 7
            let br = NSRect(x: dotRect.maxX - 2.4, y: dotRect.maxY - 2.4, width: bd, height: bd)
            NSColor.black.withAlphaComponent(0.35).setStroke()
            let rim = NSBezierPath(ovalIn: br.insetBy(dx: -0.5, dy: -0.5)); rim.lineWidth = 1; rim.stroke()
            NSColor.hermesYellow.setFill()
            NSBezierPath(ovalIn: br).fill()
            NSColor.white.withAlphaComponent(0.95).setStroke()
            let outline = NSBezierPath(ovalIn: br); outline.lineWidth = 0.7; outline.stroke()
            // white input caret (text cursor) — "your turn".
            NSColor.white.setFill()
            NSBezierPath(roundedRect: NSRect(x: br.midX - 0.65, y: br.midY - 2, width: 1.3, height: 4),
                         xRadius: 0.65, yRadius: 0.65).fill()
        }
        // Permission / approval prompt — the SAME amber chip, but a white LOCK.
        func drawPermissionBadge(_ dotRect: NSRect) {
            let bd: CGFloat = 7
            let br = NSRect(x: dotRect.maxX - 2.4, y: dotRect.maxY - 2.4, width: bd, height: bd)
            NSColor.black.withAlphaComponent(0.35).setStroke()
            let rim = NSBezierPath(ovalIn: br.insetBy(dx: -0.5, dy: -0.5)); rim.lineWidth = 1; rim.stroke()
            NSColor.hermesYellow.setFill()
            NSBezierPath(ovalIn: br).fill()
            NSColor.white.withAlphaComponent(0.95).setStroke()
            let outline = NSBezierPath(ovalIn: br); outline.lineWidth = 0.7; outline.stroke()
            // mini lock: a white body + a thin white shackle arc on top.
            NSColor.white.setFill()
            let body = NSRect(x: br.midX - 1.5, y: br.minY + 1.7, width: 3, height: 2.2)
            NSBezierPath(roundedRect: body, xRadius: 0.6, yRadius: 0.6).fill()
            NSColor.white.setStroke()
            let shackle = NSBezierPath()
            shackle.appendArc(withCenter: NSPoint(x: br.midX, y: body.maxY), radius: 0.95, startAngle: 0, endAngle: 180)
            shackle.lineWidth = 0.6
            shackle.stroke()
        }
        let color = NSColor(activityHex: mark.hex) ?? .hermesBlue
        if mark.busy {
            // A running session glows in its colour, matching the menu-bar dots: a
            // soft wash + a shadow-glow that pulses and enlarges on a ~1s beat.
            let g = CGFloat((sin(Double(phase) * .pi / 5 + Double(beat)) + 1) * 0.5)
            color.withAlphaComponent(0.22).setFill()
            Self.pill(rect.insetBy(dx: -2.5 - g, dy: -2.5 - g)).fill()
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = color.withAlphaComponent(0.95)
            shadow.shadowBlurRadius = 2.5 + 2.5 * g
            shadow.shadowOffset = .zero
            shadow.set()
            color.setFill()
            Self.pill(rect).fill()
            Self.pill(rect).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        color.setFill()
        Self.pill(rect).fill()
        let outline = Self.pill(rect)
        NSColor.white.withAlphaComponent(0.85).setStroke()
        outline.lineWidth = 0.75
        outline.stroke()
        if let number {
            number.draw(at: NSPoint(x: rect.midX - number.size().width / 2, y: rect.midY - Self.pointFont.capHeight / 2 + Self.pointFont.descender))
        }
        if mark.needsPermission { drawPermissionBadge(rect) }
        else if mark.needsInput { drawInputBadge(rect) }
    }

    private func drawPet(_ tile: PetTile, rect tileRect: NSRect) {
        let instance = tile.instance
        let sheet = tile.pet.flatMap { sheetCache[$0.id] }
        let thumb = tile.pet.flatMap { thumbCache[$0.id] }
        let rowFrames = tile.pet.flatMap { frameCounts[$0.id] } ?? []
        let working = instance.status == "working"
        let failed = instance.failed
        let recovered = instance.status == "recovered"
        // Pet sits in the upper part; the bottom ~14pt is a dedicated dots row.
        // One with tricks is pixel art, 48 x 52 squares a frame: a whole point for each, or some come out wider than others.
        let squares = tile.pet.flatMap { tricks[$0.id] } != nil
        let petRect = squares ? NSRect(x: tileRect.minX + 4, y: tileRect.minY + 16, width: 48, height: 52)
            : NSRect(x: tileRect.minX + 2, y: tileRect.minY + 16, width: 52, height: 56.3)
        let halo = NSBezierPath(ovalIn: NSRect(x: tileRect.minX + 6, y: tileRect.minY + 21, width: 44, height: 46.3))
        // Hermes blue is the primary halo accent; status recolours it.
        // "waiting" (needs-your-input) deliberately keeps the NORMAL halo — the pet
        // signals input only by WAVING (drawNukey row 3), never with a pet badge/tint;
        // the input badge lives on the session point instead.
        let haloColor: NSColor = failed ? .hermesRed : (instance.completed || recovered) ? .hermesGreen : .hermesBlue
        let haloPulse = CGFloat((sin(Double(phase) * .pi / 6) + 1) * 0.035)
        haloColor.withAlphaComponent((working || failed || recovered ? 0.17 : 0.09) + haloPulse).setFill()
        halo.fill()

        // The trick it does now, and the points it plays with.
        let row = Self.row(tile.sessions)
        var trick: (sheet: PetTricks, frame: Int)?, balls: [Int: (x: CGFloat, y: CGFloat, away: CGFloat, behind: Bool)] = [:]
        if let sheet = tile.pet.flatMap({ tricks[$0.id] }), let play = plays[player(tile)], let tick = play.tick {
            let now = sheet.tricks[play.trick]
            trick = (sheet, now.frames[tick])
            if now.ball != nil {
                for (turn, index) in inPlay(play, train: now.train != nil, row.points.map { $0.mark }).enumerated() {
                    balls[index] = now.point(at: tick - turn * (now.train ?? 0))
                }
            }
        }
        // A point in its place in the row or, in a game, on its way. One alone grows as large as a numbered one, several
        // stay smaller so they don't hide each other, and the glow stays inside the tile.
        func drawSession(_ index: Int) {
            let point = row.points[index]
            var middle = NSPoint(x: tileRect.midX + point.rect.midX * row.scale, y: tileRect.minY + 9.5), size = point.rect.size, scale = row.scale
            if let ball = balls[index], let frame = trick?.sheet.frame {
                func mix(_ place: CGFloat, _ game: CGFloat) -> CGFloat { place + (game - place) * ball.away }
                let least: CGFloat = balls.count > 1 ? 8 : 11
                let out = NSSize(width: max(size.width, least), height: max(size.height, least)), reach = out.width / 2 + 3.5
                let x = petRect.minX + ball.x * petRect.width / frame.width, y = petRect.maxY - ball.y * petRect.height / frame.height
                middle = NSPoint(x: mix(middle.x, min(max(x, tileRect.minX + reach), tileRect.maxX - reach)), y: mix(middle.y, y))
                size = NSSize(width: mix(size.width, out.width), height: mix(size.height, out.height))
                scale = mix(scale, 1)
            }
            NSGraphicsContext.saveGraphicsState()
            let place = NSAffineTransform()
            place.translateX(by: middle.x, yBy: middle.y)
            place.scale(by: scale)
            place.concat()
            drawPoint(point.mark, point.number, in: NSRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height), beat: index)
            NSGraphicsContext.restoreGraphicsState()
        }

        row.points.indices.filter { balls[$0]?.behind == true }.forEach(drawSession)
        if let trick {
            drawFrame(trick.sheet.source(trick.frame), of: trick.sheet.sheet, in: petRect)
        } else {
            drawNukey(instance, image: sheet, thumbnail: thumb, rowFrames: rowFrames, in: petRect)
        }

        // The sessions, in a dedicated row ALONG THE BOTTOM (below the pet, on dark
        // backing discs so they stand out against the pet's own colour).
        NSGraphicsContext.saveGraphicsState()
        let place = NSAffineTransform()
        place.translateX(by: tileRect.midX, yBy: tileRect.minY + 9.5)
        place.scale(by: row.scale)
        place.concat()
        for point in row.points {
            NSColor.black.withAlphaComponent(point.mark.busy ? 0.42 : 0.3).setFill()
            Self.pill(point.rect.insetBy(dx: -Self.disc, dy: -Self.disc)).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        row.points.indices.filter { balls[$0] == nil }.forEach(drawSession)
        row.points.indices.filter { balls[$0]?.behind == false }.forEach(drawSession)

        // Status badge, top-right (kept clear of the bottom dots row). ONLY the error
        // ("!") state badges the pet — "needs your input" is shown by the pet WAVING
        // plus the input badge on the session point, never a pet badge.
        if failed {
            let pulse = CGFloat((sin(Double(phase) * .pi / 4) + 1) * 1.2)
            let badge = NSBezierPath(ovalIn: NSRect(x: tileRect.maxX - 16 - pulse / 2, y: tileRect.maxY - 16 - pulse / 2, width: 14 + pulse, height: 14 + pulse))
            NSColor.hermesRed.setFill()
            badge.fill()
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 9, weight: .bold),
                .foregroundColor: NSColor.white
            ]
            NSAttributedString(string: "!", attributes: attributes).draw(at: NSPoint(x: tileRect.maxX - 10.6, y: tileRect.maxY - 14.6))
        } else if instance.completed {
            let badge = NSBezierPath(ovalIn: NSRect(x: tileRect.maxX - 16, y: tileRect.maxY - 16, width: 14, height: 14))
            NSColor.hermesGreen.setFill()
            badge.fill()
            let check = NSBezierPath()
            check.move(to: NSPoint(x: tileRect.maxX - 12.5, y: tileRect.maxY - 9))
            check.line(to: NSPoint(x: tileRect.maxX - 9.7, y: tileRect.maxY - 12))
            check.line(to: NSPoint(x: tileRect.maxX - 5, y: tileRect.maxY - 6.5))
            NSColor.white.setStroke()
            check.lineWidth = 1.8
            check.lineCapStyle = .round
            check.lineJoinStyle = .round
            check.stroke()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSGraphicsContext.saveGraphicsState()
        if scale != 1 {
            let transform = NSAffineTransform()
            transform.scale(by: scale)
            transform.concat()
        }
        for (index, tile) in tiles.enumerated() {
            let x = CGFloat(index) * (Self.tileWidth + Self.tileGap)
            drawPet(tile, rect: NSRect(x: x, y: 0, width: Self.tileWidth, height: Self.tileHeight))
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

final class ActivityPetsPanel: NSPanel {
    private let petsView = ActivityPetsView(frame: .zero)
    private var placed = false
    var onSelect: ((ProviderActivityInstance) -> Void)? {
        didSet {
            petsView.onSelect = onSelect
        }
    }
    var onTurnOff: ((PetTile) -> Void)? {
        didSet {
            petsView.onTurnOff = onTurnOff
        }
    }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: ActivityPetsView.tileWidth, height: ActivityPetsView.tileHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        acceptsMouseMovedEvents = true
        contentView = petsView
        petsView.onMove = { [weak self] deltaX, deltaY in
            guard let self else { return }
            setFrameOrigin(NSPoint(x: frame.origin.x + deltaX, y: frame.origin.y + deltaY))
            UserDefaults.standard.set(frame.origin.x, forKey: "activityPetsX")
            UserDefaults.standard.set(frame.origin.y, forKey: "activityPetsY")
        }
        petsView.onScaleChanged = { [weak self] in self?.relayout() }
    }

    // Re-fit the panel to the current tiles at the current scale (after Enlarge).
    func relayout() {
        guard !petsView.tiles.isEmpty else { return }
        show(petsView.tiles)
    }

    private func constrainedOrigin(_ origin: NSPoint, size: NSSize) -> NSPoint {
        let screen = NSScreen.screens.first { $0.frame.contains(origin) } ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return origin }
        return NSPoint(
            x: min(max(origin.x, visible.minX), max(visible.minX, visible.maxX - size.width)),
            y: min(max(origin.y, visible.minY), max(visible.minY, visible.maxY - size.height))
        )
    }

    func show(_ tiles: [PetTile]) {
        let visible = Array(tiles.prefix(8))
        guard !visible.isEmpty else {
            orderOut(nil)
            return
        }
        let logicalWidth = CGFloat(visible.count) * ActivityPetsView.tileWidth + CGFloat(max(0, visible.count - 1)) * ActivityPetsView.tileGap
        let scale = petsView.scale
        let size = NSSize(width: logicalWidth * scale, height: ActivityPetsView.tileHeight * scale)
        let previousOrigin = frame.origin
        petsView.frame = NSRect(origin: .zero, size: size)
        petsView.tiles = visible
        setContentSize(size)
        let origin: NSPoint
        if placed {
            origin = previousOrigin
        } else if UserDefaults.standard.object(forKey: "activityPetsX") != nil {
            origin = NSPoint(
                x: UserDefaults.standard.double(forKey: "activityPetsX"),
                y: UserDefaults.standard.double(forKey: "activityPetsY")
            )
        } else if let frame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            origin = NSPoint(x: frame.maxX - size.width - 18, y: frame.minY + 18)
        } else {
            origin = previousOrigin
        }
        let constrained = constrainedOrigin(origin, size: size)
        setFrameOrigin(constrained)
        UserDefaults.standard.set(constrained.x, forKey: "activityPetsX")
        UserDefaults.standard.set(constrained.y, forKey: "activityPetsY")
        placed = true
        orderFrontRegardless()
    }
}

struct SourceFailurePolicy {
    enum State { case healthy, stale, unavailable, authenticationRequired }
    private(set) var state: State = .unavailable
    private(set) var lastSuccess: TimeInterval?
    static let grace: TimeInterval = 120

    var message: String? {
        switch state {
        case .healthy: return nil
        case .stale: return "Updating… · showing last reading"
        case .unavailable: return "Gateway unavailable — retrying"
        case .authenticationRequired: return "Not signed in — sign in to see quotas"
        }
    }

    mutating func succeeded(at now: TimeInterval) {
        lastSuccess = now
        state = .healthy
    }

    mutating func failed(_ error: Error, isHermes: Bool, at now: TimeInterval) {
        let error = error as NSError
        if !isHermes || (error.domain == "ProviderQuotaMenuBar" && error.code == 2) {
            lastSuccess = nil
            state = .authenticationRequired
        } else if state != .authenticationRequired {
            state = lastSuccess.map { now >= $0 && now - $0 < Self.grace } == true ? .stale : .unavailable
        }
    }

    mutating func expire(at now: TimeInterval) {
        if state == .stale, let lastSuccess, now - lastSuccess >= Self.grace {
            state = .unavailable
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    // Sources: `.hermes` = the Hermes Desktop app's gateway session (via
    // hermes-desktop-quotas); `.local` = the locally-authenticated providers on
    // this Mac (via hermes-local-quotas). The user enables one or BOTH; when both
    // are enabled the menu shows each source's providers together (the same
    // provider, e.g. Claude, can appear once per source). No fallback.
    private enum GatewayKind: String { case hermes, local }
    // One entry per enabled source with the providers it returned (or synthetic
    // "Disconnected" rows if that source is down).
    private struct SourceQuota {
        let kind: GatewayKind
        var providers: [QuotaProvider]
        let connected: Bool
        let generatedAt: String?
        var failureState: SourceFailurePolicy.State = .healthy
    }
    private var sourcePolicies: [GatewayKind: SourceFailurePolicy] = [:]
    private var staleExpiryTimer: Timer?
    private var sources: [SourceQuota] = []
    // Sources just switched on and awaiting their first fetch — shown with a
    // spinner ("Activating …") until the fetch that follows completes.
    private var activating: Set<GatewayKind> = []
    // Sources being re-checked via a provider row's Refresh — that row shows a
    // spinner in place of its refresh icon until the fetch returns.
    private var refreshingKinds: Set<GatewayKind> = []
    private var desktopStatus = DesktopStatus(running: false, mode: "unknown", authMode: "unknown", remoteURL: nil, signedIn: false, reachable: false, profile: nil, provider: nil, model: nil)
    private var refreshing = false
    private var timer: Timer?
    private var authRefreshTimers: [Timer] = []
    private var settingsWindow: SettingsWindowController?
    private var settingsNotifyToken: Int32 = 0
    private var appliedGateways: Set<GatewayKind> = []
    private var signalSource: DispatchSourceSignal?
    // Providers whose detail is expanded (collapsed by default → brief row with a
    // bar; click to expand for per-window info). Session-scoped.
    private var expandedProviders = Set<String>()
    // The provider key just toggled OPEN (via a click), so only IT animates its
    // expand — a menu rebuild/reopen shouldn't re-animate already-open sections.
    private var justExpandedProvider: String?
    // Provider keys observed OUT OF QUOTA on the latest connected reading — so a
    // later reading that has quota again is recognised as a RESET (its window
    // rolled over), not a first sighting. Only connected+ok readings mutate this.
    private var exhaustedProviderKeys = Set<String>()
    // When a provider's quota last came BACK (exhausted → has quota). Drives the
    // brief "quota back" celebration: a green reset icon on its row + the source's
    // pet WAVING. Cleared implicitly once older than `quotaRecoveryCelebration`.
    private var quotaRecoveredAt: [String: Date] = [:]
    private static let quotaRecoveryCelebration: TimeInterval = 8
    // Whether the Sources selector is expanded to show its per-source checkboxes.
    private var sourcesExpanded = false
    // Whether a newer version is available on the repo. nil = not checked yet /
    // unknown; false = up to date (Update button disabled); true = behind. Drives
    // the action-bar Update button's icon + enabled state. Refreshed in the
    // background when the menu opens.
    private var updateAvailable: Bool?
    private var checkingUpdate = false
    // Last provider slug→label from a successful fetch, PER source, so a
    // disconnected (or freshly-switched) source lists only its own providers, and
    // disabling a source can drop its providers entirely.
    private var lastProvidersByKind: [String: [(slug: String, label: String)]] = {
        var out: [String: [(slug: String, label: String)]] = [:]
        for kind in ["hermes", "local"] {
            let slugs = UserDefaults.standard.stringArray(forKey: "lastProviderSlugs.\(kind)") ?? []
            let labels = UserDefaults.standard.stringArray(forKey: "lastProviderLabels.\(kind)") ?? []
            if !slugs.isEmpty { out[kind] = zip(slugs, labels).map { ($0, $1) } }
        }
        return out
    }()
    private let activityPanel = ActivityPetsPanel()
    private var activityTimer: Timer?
    // The connected gateway's live sessions, polled on their own timer: they light the
    // Hermes pet and the glow of the provider dots.
    private var hermesSessions: [GatewaySession] = []
    // Last local session scan, cached so an eye toggle can rebuild the pet
    // synchronously (immediately) without waiting for the next 1s scan.
    private var lastLocalSessions: [LocalSession] = []
    private var hermesActivityTimer: Timer?
    private var hermesPollInFlight = false

    private func sourceName(_ kind: GatewayKind) -> String {
        kind == .local ? "Local" : "Hermes"
    }

    // Any enabled source returned data.
    private var anyConnected: Bool {
        sources.contains { $0.connected }
    }

    // Every enabled source is down (or none is enabled) — drives the "not
    // working" pet + a sign-in prompt.
    private var needsLogin: Bool {
        sources.contains { $0.failureState == .authenticationRequired }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyAppearance()   // restore the saved app theme before building any views
        menu.delegate = self
        statusItem.menu = menu
        activityPanel.onSelect = { [weak self] instance in
            self?.openHermesSession(instance)
        }
        // Right-click "Turn Off" on a pet disables that source's pet and refreshes
        // both the floating pets and the menu's paw toggle so they stay in sync.
        activityPanel.onTurnOff = { [weak self] tile in
            guard let self, !tile.sourceKey.isEmpty else { return }
            PetCatalog.setPetEnabled(false, forKey: tile.sourceKey)
            self.updateActivityPets()
            self.rebuildMenu()
        }
        syncPetsFromGateway()
        updateStatusItem()
        rebuildMenu()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.refresh()
            self?.syncPetsFromGateway()  // pick up newly-installed gateway pets
        }
        updateActivityPets()
        // Poll local usage every 1s so the Local pet turns active as soon as a
        // `claude` session is busy.
        activityTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.updateActivityPets()
        }
        // Poll the Hermes gateway often (the helper's --activity round-trip is
        // ~0.3s), so a short turn's dot APPEARS and CLEARS promptly instead of
        // being missed between sparse polls (the "OpenRouter point never showed"
        // symptom — a fast turn can start and finish inside a 2s gap once poll
        // phase and a slow round-trip line up).
        pollHermesActivity()
        hermesActivityTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.pollHermesActivity()
        }
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { [weak self] in
            self?.statusItem.button?.performClick(nil)
        }
        source.resume()
        signalSource = source
        appliedGateways = Set(enabledGateways())
        notify_register_dispatch(Self.settingsChangedNotification, &settingsNotifyToken, .main) { [weak self] _ in
            self?.settingsChangedExternally()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        activityTimer?.invalidate()
        hermesActivityTimer?.invalidate()
        activityPanel.orderOut(nil)
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu()
        applyMenuWindowAppearance()   // theme the dropdown to match the forced mode
        refreshDesktopStatus()
        syncPetsFromGateway()  // reflect a pet installed since the last open
        checkUpdateStatus()    // refresh the Update button's available/up-to-date state
    }

    func menuDidClose(_ menu: NSMenu) {
        // Reset the menu's disclosure state so it reopens in its default, collapsed
        // shape: no provider expanded, and the "Sources" settings section closed.
        expandedProviders.removeAll()
        sourcesExpanded = false
        justExpandedProvider = nil
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        button.image = statusDotsImage()
        button.imagePosition = .imageOnly
        button.title = ""
        // No hover tooltip on the menu-bar icon — clicking opens the menu, which
        // carries the detail; the closed-state hover popup was noise.
        button.toolTip = nil
        button.setAccessibilityLabel("Provider quota status")
    }

    // `color: nil` → the theme-aware PRIMARY colour (explicit dark grey in a light
    // theme, so text never renders light-on-light regardless of appearance cascade).
    private func label(_ text: String, frame: NSRect, font: NSFont, color: NSColor? = nil, alignment: NSTextAlignment = .left) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.frame = frame
        field.font = font
        field.textColor = color ?? menuPrimaryColor()
        field.alignment = alignment
        field.lineBreakMode = .byTruncatingTail
        return field
    }

    private func menuMaterialView(_ frame: NSRect) -> NSView {
        // ONE glass for every mode: the native NSMenu vibrancy the menu already has.
        // Rows stay transparent (no extra NSVisualEffectView layered on top — that
        // second layer was the "frost panel in front"). A forced theme just RE-COLOURS
        // that native glass by overriding the menu window's appearance
        // (ThemedMenuContainer), so Light and Dark share the exact same glass and only
        // the colour switches; System follows the OS. Text uses the fixed theme-aware
        // colours so it stays readable on either.
        let view = ThemedMenuContainer(frame: frame)
        view.forcedAppearance = themedAppearance()
        view.appearance = themedAppearance()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
        return view
    }

    private func addView(_ view: NSView) {
        let item = NSMenuItem()
        item.view = view
        menu.addItem(item)
    }

    // A menu row that highlights on hover (and stays lit while `persistent`),
    // themed like menuMaterialView. Used for the clickable/expandable rows so the
    // hover cue lives on the row itself.
    private func hoverRow(_ frame: NSRect, tint: NSColor, persistent: Bool = false) -> HoverRowView {
        let view = HoverRowView(frame: frame)
        view.forcedAppearance = themedAppearance()
        view.appearance = themedAppearance()
        view.tint = tint
        view.persistent = persistent
        view.refresh()
        return view
    }

    private func titleView() -> NSView {
        // Only surface the source-connection line when it's ACTIONABLE — a source is
        // down, needs sign-in, or nothing is enabled. When everything's connected the
        // "Hermes connected · Local connected" line was just noise, so drop it and
        // tighten the header. (Per-source headers below still carry each source's state.)
        let allConnected = !enabledGateways().isEmpty
            && enabledGateways().allSatisfy { kind in sources.first { $0.kind == kind }?.connected ?? false }
        let showConnection = !allConnected
        let height: CGFloat = showConnection ? 68 : 50
        let view = menuMaterialView(NSRect(x: 0, y: 0, width: 360, height: height))
        view.addSubview(label("Provider Quotas", frame: NSRect(x: 16, y: showConnection ? 39 : 26, width: 230, height: 20), font: .systemFont(ofSize: 15, weight: .semibold), color: menuPrimaryColor()))
        if showConnection {
            view.addSubview(label(connectionSummary(), frame: NSRect(x: 16, y: 20, width: 300, height: 17), font: .systemFont(ofSize: 11, weight: .medium), color: anyConnected ? .hermesGreen : .hermesRed))
        }
        let generatedAt = sources.compactMap { $0.generatedAt }.first
        let updated = formattedRelativeDate(generatedAt).map { "Updated \($0)" } ?? "Provider quotas"
        view.addSubview(label(updated, frame: NSRect(x: 16, y: showConnection ? 4 : 6, width: 300, height: 16), font: .systemFont(ofSize: 10.5), color: menuSecondaryColor()))
        let image = NSImageView(frame: NSRect(x: 320, y: showConnection ? 28 : 16, width: 22, height: 22))
        image.image = NSImage(systemSymbolName: "gauge.with.dots.needle.50percent", accessibilityDescription: "Quotas")
        image.contentTintColor = .hermesBlue
        view.addSubview(image)
        // Small GitHub link (the real GitHub mark) tucked in the top-right, sized to
        // match the gauge icon, just left of it.
        let repo = iconActionButton(githubIcon(size: 15),
                                    label: "Open the project on GitHub",
                                    action: #selector(openRepo), glowColor: .hermesBlue)
        repo.circular = true   // round chip to match the round GitHub mark
        repo.frame = NSRect(x: 294, y: showConnection ? 31 : 19, width: 18, height: 18)
        view.addSubview(repo)
        return view
    }

    // Stable per-(source,provider) key so the same provider from two sources
    // expands independently.
    private func providerKey(_ kind: GatewayKind, _ slug: String) -> String { "\(kind.rawValue):\(slug)" }

    // Whether a provider is running a session RIGHT NOW (the same feed that lights the
    // pet), which glows its menu-bar dot. A gateway session glows the one provider it's
    // on — never a second account that merely shares its colour.
    private func providerActive(_ kind: GatewayKind, _ slug: String) -> Bool {
        guard kind == .hermes else {
            return lastLocalSessions.contains { $0.busy && $0.hex == Self.providerHex(slug) }
        }
        let rows = sources.first { $0.kind == kind }?.providers ?? []
        return hermesSessions.contains {
            $0.state == .running && Self.linkedProviders($0, in: rows).map(\.provider) == [slug]
        }
    }

    // Collapsed provider row: brief summary + a provider-coloured bar (overall
    // remaining). Click toggles the expanded per-window detail; with `movable`, a drag
    // moves the provider. `connected` is the provider's SOURCE state (so a provider
    // from a down source reads red even if the other source is up).
    private func providerView(_ provider: QuotaProvider, kind: GatewayKind, connected: Bool, movable: Bool = false) -> HoverRowView {
        let key = providerKey(kind, provider.provider)

        // Hidden via the eye → a minimal row that sits UNDER the shown providers
        // (rebuildMenu orders hidden ones last per source). It keeps only the
        // essentials — the provider's colour point, its NAME, and a dimmed
        // eye.slash — dropping all quota info; it isn't expandable, and the WHOLE
        // row is clickable to reveal the provider again (not only the eye). Kept
        // short so a stack of hidden providers takes little room.
        if !providerShownInMenuBar(kind, provider.provider) {
            let row = hoverRow(NSRect(x: 0, y: 0, width: 360, height: 22), tint: providerBrandColor(provider))
            row.identifier = NSUserInterfaceItemIdentifier(provider.provider)
            // Eye on the LEFT (matching the shown rows), then the colour dot + name.
            let eyeIcon = NSImageView(frame: NSRect(x: 27, y: 3, width: 16, height: 16))
            eyeIcon.image = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: "Hidden — click the row to show")
            eyeIcon.imageScaling = .scaleProportionallyDown
            eyeIcon.contentTintColor = menuTertiaryColor()
            row.addSubview(eyeIcon)
            let dot = NSImageView(frame: NSRect(x: 52, y: 7, width: 8, height: 8))
            dot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
            dot.imageScaling = .scaleProportionallyDown
            dot.contentTintColor = providerBrandColor(provider)
            row.addSubview(dot)
            row.addSubview(label(provider.label, frame: NSRect(x: 66, y: 4, width: 230, height: 14),
                                 font: .systemFont(ofSize: 11, weight: .medium), color: menuTertiaryColor()))
            // Whole-row reveal button on top: click anywhere to show the provider.
            let reveal = NSButton(frame: row.bounds)
            reveal.isBordered = false
            reveal.title = ""
            reveal.identifier = NSUserInterfaceItemIdentifier(key)
            reveal.target = self
            reveal.action = #selector(toggleProviderMenuBar(_:))
            reveal.setAccessibilityLabel("Show \(provider.label) again")
            row.addSubview(reveal)
            return row
        }

        let expanded = expandedProviders.contains(key)
        // No row border and no underline on the collapsed row — the expand CHEVRON
        // just recolours to the provider's colour on hover (and stays coloured while
        // expanded). The expanded state's vertical accent line is drawn by the
        // section container, not here.
        // When EXPANDED the header drops its second (summary) line — that info now
        // lives in the window rows below — so the header shrinks to a single centred
        // line (26px vs 50px).
        let rowH: CGFloat = expanded ? 26 : 50
        let view = hoverRow(NSRect(x: 0, y: 0, width: 360, height: rowH), tint: providerBrandColor(provider), persistent: false)
        view.identifier = NSUserInterfaceItemIdentifier(provider.provider)
        view.drawsBorder = false
        // One chevron that ROTATES between collapsed (▶) and expanded (▼) so the
        // icon change is a smooth spin, not a symbol swap. Layer-anchored at its
        // centre for the rotation.
        let chevronY: CGFloat = expanded ? 7 : 19
        let chevron = NSImageView(frame: NSRect(x: 13, y: chevronY, width: 12, height: 12))
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: expanded ? "Collapse" : "Expand")
        chevron.contentTintColor = expanded ? providerBrandColor(provider) : menuTertiaryColor()
        chevron.wantsLayer = true
        chevron.layer?.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        chevron.frame = NSRect(x: 13, y: chevronY, width: 12, height: 12)   // re-apply after anchorPoint
        let targetAngle: CGFloat = expanded ? -.pi / 2 : 0            // ▶ → ▼
        chevron.layer?.setValue(targetAngle, forKeyPath: "transform.rotation.z")
        view.addSubview(chevron)
        // Animate the spin only when this provider was just toggled open.
        if justExpandedProvider == key {
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = targetAngle
            spin.duration = 0.24
            spin.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.61, 0.36, 1)
            chevron.layer?.add(spin, forKey: "spin")
        }
        // Colour the chevron on hover; restore on exit (stays coloured if expanded).
        let brand = providerBrandColor(provider)
        let idle = menuTertiaryColor()
        let grip = NSImageView(frame: NSRect(x: 342, y: 19, width: 11, height: 12))
        grip.image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: "Drag to move")
        grip.imageScaling = .scaleProportionallyDown
        grip.contentTintColor = idle
        grip.isHidden = true
        view.addSubview(grip)
        view.hoverHandler = { [weak chevron, weak grip] hovering in
            chevron?.contentTintColor = (hovering || expanded) ? brand : idle
            grip?.isHidden = !(hovering && movable)
        }
        view.addSubview(label(provider.label, frame: NSRect(x: 70, y: expanded ? 5 : 31, width: 130, height: 16), font: .systemFont(ofSize: 12, weight: .semibold), color: providerBrandColor(provider)))
        if let plan = displayPlan(provider) {
            view.addSubview(label(plan.uppercased(), frame: NSRect(x: 196, y: expanded ? 6 : 32, width: 94, height: 14), font: .systemFont(ofSize: 8.5, weight: .medium), color: menuTertiaryColor(), alignment: .right))
        }
        // A provider that just RESET swaps its status dot for a green reset icon and
        // leads its summary with "Quota back" for a few seconds (the pet waves too).
        let recovered = providerRecentlyRecovered(key)
        let statusImage = NSImageView(frame: NSRect(x: recovered ? 322 : 323, y: expanded ? 7 : (recovered ? 31 : 32), width: recovered ? 15 : 12, height: recovered ? 15 : 12))
        if recovered {
            statusImage.image = NSImage(systemSymbolName: "arrow.clockwise.circle.fill", accessibilityDescription: "Quota reset — available again")
            statusImage.contentTintColor = .hermesGreen
            statusImage.imageScaling = .scaleProportionallyDown
        } else {
            statusImage.image = providerDotImage(provider, size: 14, connected: connected)
        }
        view.addSubview(statusImage)
        // Period and used/left percentages get their own full-width line. The
        // selected allowance's reset sits below, beside its remaining-quota bar.
        // Recovery is conveyed by the icon and colour, not an extra text prefix.
        let summaryText = providerSummary(provider, connected: connected, includeReset: false)
        // Bar shows only for a connected, in-quota provider with a collapsed % — an
        // out-of-quota row draws NO bar (a 0%-full bar is just noise). When
        // EXPANDED, the per-window rows below already show the bar + numbers, so the
        // header drops its own summary line AND bar to avoid a doubled usage graph —
        // it keeps only the single name line.
        let barWillShow = !expanded && connected && provider.status == "ok" && !providerIsExhausted(provider)
            && collapsedRemainingPercent(provider) != nil
        let summaryWidth: CGFloat = 266
        if !expanded {
            view.addSubview(label(summaryText, frame: NSRect(x: 70, y: 17, width: summaryWidth, height: 14), font: .systemFont(ofSize: 9.5), color: recovered ? .hermesGreen : menuSecondaryColor()))
        }
        if !expanded && connected && provider.status == "ok", let window = collapsedWindow(provider) {
            let reset = preciseCountdown(window.resetsAt).map { "Resets in \($0)" }
                ?? (window.remainingAmount != nil ? window.detail : nil)
                ?? "No reset time reported"
            view.addSubview(label(reset, frame: NSRect(x: 70, y: 2, width: barWillShow ? 156 : 266, height: 14), font: .systemFont(ofSize: 9.5), color: menuSecondaryColor()))
        }
        if barWillShow, let minimum = collapsedRemainingPercent(provider) {
            let track = NSView(frame: NSRect(x: 232, y: 6, width: 104, height: 5))
            track.wantsLayer = true
            track.layer?.cornerRadius = 2.5
            track.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.28).cgColor
            let fillWidth = 104 * max(0, min(100, minimum)) / 100
            let fill = NSView(frame: NSRect(x: 0, y: 0, width: fillWidth, height: 5))
            fill.wantsLayer = true
            fill.layer?.cornerRadius = 2.5
            fill.layer?.backgroundColor = barColor(for: provider, remainingPercent: minimum).cgColor
            track.addSubview(fill)
            view.addSubview(track)
        }
        let button = ProviderRowButton(frame: view.bounds)
        button.isBordered = false
        button.title = ""
        button.identifier = NSUserInterfaceItemIdentifier(key)
        button.target = self
        button.action = #selector(toggleProviderExpanded)
        button.setAccessibilityLabel(expanded ? "Collapse \(provider.label)" : "Expand \(provider.label)")
        view.addSubview(button)
        // Eye toggle: whether this provider's dot shows in the closed menu bar.
        // Sits in the slot the provider icon used to occupy, vertically centred
        // against the title + subtitle block. Added AFTER the full-row expand button
        // so it stays independently clickable on top of it.
        let shown = providerShownInMenuBar(kind, provider.provider)
        let eye = NSButton(frame: NSRect(x: 46, y: expanded ? 4 : 16, width: 18, height: 18))
        eye.isBordered = false
        eye.title = ""
        eye.image = NSImage(systemSymbolName: shown ? "eye" : "eye.slash",
                            accessibilityDescription: shown ? "Shown in menu bar" : "Hidden from menu bar")
        eye.imagePosition = .imageOnly
        eye.imageScaling = .scaleProportionallyDown
        eye.contentTintColor = shown ? .hermesBlue : .tertiaryLabelColor
        eye.identifier = NSUserInterfaceItemIdentifier(key)
        eye.target = self
        eye.action = #selector(toggleProviderMenuBar(_:))
        eye.setAccessibilityLabel(shown ? "Hide \(provider.label) from the menu bar" : "Show \(provider.label) in the menu bar")
        view.addSubview(eye)
        return view
    }

    // Per-source header: the source's identity (name + connected/disconnected) on
    // the left, and a compact right-aligned cluster of that source's OWN controls
    // — its pet (paw toggles on/off, thumbnail cycles) plus, for Hermes, a shortcut
    // that opens the Hermes app (login/logout/settings are controlled in Hermes, not
    // here). One header per enabled source, so a source's controls sit right where
    // its connection state shows. Kept tight with small icon buttons.
    private func sourceHeaderView(_ source: SourceQuota) -> NSView {
        let view = menuMaterialView(NSRect(x: 0, y: 0, width: 360, height: 28))
        let kind = source.kind
        let name = sourceName(kind)
        let dot = NSImageView(frame: NSRect(x: 16, y: 10, width: 9, height: 9))
        dot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
        dot.contentTintColor = source.connected ? .hermesGreen : .hermesRed
        view.addSubview(dot)
        view.addSubview(label(name.uppercased(), frame: NSRect(x: 30, y: 8, width: 66, height: 14),
                              font: .systemFont(ofSize: 10, weight: .semibold), color: menuSecondaryColor()))
        // The dot's colour already conveys the connection state, so the header
        // carries no hover tooltip — the width goes to clearly-labelled controls
        // instead.

        // Right-aligned cluster of this source's own controls — plain, uniform icon
        // buttons: a per-SOURCE Refresh, the pet (paw toggle + its picture to
        // switch), then — Hermes only — a shortcut that opens the Hermes app.
        let key = kind.rawValue
        let on = PetCatalog.petEnabled(forKey: key)
        let pet = PetCatalog.selected(forKey: key)
        var controls: [NSButton] = []

        if !PetCatalog.installed().isEmpty {
            // Pet picture (the switcher) sits to the LEFT of the paw on/off toggle.
            // `controls` is laid out left→right, so append the switcher first.
            if on, let pet, PetCatalog.installed().count > 1 {
                // The switcher IS the pet's picture, so you see what you'll get.
                controls.append(iconButton(image: PetCatalog.petImage(pet, size: 20), tint: nil,
                                           action: #selector(cycleSourcePet(_:)), key: key,
                                           tooltip: "Switch \(name)'s pet — now \(pet.displayName)"))
            }
            controls.append(iconButton(image: NSImage(systemSymbolName: on ? "pawprint.fill" : "pawprint", accessibilityDescription: nil),
                                       tint: on ? .hermesBlue : .tertiaryLabelColor, dim: !on,
                                       action: #selector(toggleSourcePet(_:)), key: key,
                                       tooltip: on ? "Turn off \(name)'s pet" : "Turn on \(name)'s pet"))
        }

        if kind == .hermes {
            // The menu does NOT control the gateway's login / logout / settings —
            // those live in Hermes itself. So instead of sign-in/out + setup
            // buttons, offer a single Hermes icon that just opens the Hermes app.
            let appURL = gatewayAppURL()
            let hermesIcon = appURL.map { NSWorkspace.shared.icon(forFile: $0.path) }
                ?? NSImage(systemSymbolName: "arrow.up.forward.app", accessibilityDescription: nil)
            hermesIcon?.size = NSSize(width: 20, height: 20)
            controls.append(iconButton(image: hermesIcon, tint: appURL == nil ? .hermesBlue : nil,
                                       action: #selector(openHermes), key: nil,
                                       tooltip: "Open Hermes"))
        }

        // Rightmost slot: the per-SOURCE Refresh (re-checks this whole source) —
        // a spinner while it's fetching. Then the other controls lay out to its
        // left, right-aligned, uniform 22pt with even gaps.
        var x: CGFloat = 344
        if refreshingKinds.contains(kind) {
            let spinner = NSProgressIndicator(frame: NSRect(x: x - 19, y: 5, width: 15, height: 15))
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.isIndeterminate = true
            spinner.usesThreadedAnimation = true
            spinner.startAnimation(nil)
            view.addSubview(spinner)
        } else {
            let refresh = iconButton(image: NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil),
                                     tint: .hermesBlue, action: #selector(refreshSourceAction(_:)),
                                     key: key, tooltip: "Refresh \(name)")
            refresh.frame = NSRect(x: x - 22, y: 3, width: 22, height: 22)
            view.addSubview(refresh)
        }
        x -= 26

        for button in controls.reversed() {
            x -= 22
            button.frame = NSRect(x: x, y: 3, width: 22, height: 22)
            view.addSubview(button)
            x -= 4
        }
        return view
    }

    // A plain, reliably-rendering icon button used across the header and provider
    // clusters. `tint` nil leaves a full-colour image (e.g. a pet picture) untinted.
    private func iconButton(image: NSImage?, tint: NSColor?, dim: Bool = false, action: Selector, key: String?, tooltip: String) -> NSButton {
        let button = NSButton()
        button.isBordered = false
        button.title = ""
        button.image = image
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyDown
        if let tint { button.contentTintColor = tint }
        button.alphaValue = dim ? 0.55 : 1.0
        button.target = self
        button.action = action
        if let key { button.identifier = NSUserInterfaceItemIdentifier(key) }
        button.setAccessibilityLabel(tooltip)
        return button
    }

    // Bar colour = the provider's brand colour, turning red only when exhausted.
    private func barColor(for provider: QuotaProvider, remainingPercent: Double?) -> NSColor {
        if QuotaWindow.reachesLimit(remainingPercent: remainingPercent, remainingAmount: nil) {
            return .hermesRed
        }
        return providerBrandColor(provider)
    }

    // Synthetic provider rows for a disconnected source — from that source's
    // last-known provider list (or the default set if never connected).
    private func disconnectedProviders(for kind: GatewayKind) -> [QuotaProvider] {
        let cached = lastProvidersByKind[kind.rawValue] ?? []
        let base = cached.isEmpty
            ? [("openrouter", "OpenRouter"), ("anthropic", "Claude"), ("openai-codex", "Codex")]
            : cached.map { ($0.slug, $0.label) }
        return base.map { QuotaProvider(provider: $0.0, label: $0.1, status: "disconnected", plan: nil, windows: [], details: [], message: "Disconnected") }
    }

    // Smooth over TRANSIENT provider errors (e.g. Claude's usage API returning
    // HTTP 429 while Claude itself works fine locally): cache each provider's last
    // "ok" reading and, if a later fetch comes back not-ok, keep showing the cached
    // one for a while instead of flashing a red "issue". Persisted so it survives
    // relaunches. Returns the providers to actually display for this source.
    private static let lastGoodTTL: TimeInterval = 15 * 60

    private func applyLastGood(_ providers: [QuotaProvider], kind: GatewayKind) -> [QuotaProvider] {
        providers.map { provider in
            let dataKey = "goodQuota.\(providerKey(kind, provider.provider))"
            let atKey = "goodQuotaAt.\(providerKey(kind, provider.provider))"
            if provider.status == "ok" {
                if let data = try? JSONEncoder().encode(provider) {
                    UserDefaults.standard.set(data, forKey: dataKey)
                    UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: atKey)
                }
                return provider
            }
            // Non-ok fetch → show the last good reading if it's recent enough.
            let at = UserDefaults.standard.double(forKey: atKey)
            if at > 0, Date().timeIntervalSince1970 - at < Self.lastGoodTTL,
               let data = UserDefaults.standard.data(forKey: dataKey),
               let cached = try? JSONDecoder().decode(QuotaProvider.self, from: data) {
                return cached
            }
            return provider
        }
    }


    private func displayWindows(_ provider: QuotaProvider) -> [QuotaWindow] {
        provider.windows
    }

    private func windowShowsBar(_ window: QuotaWindow, provider: QuotaProvider) -> Bool {
        guard window.remainingPercent != nil else { return false }
        if Self.normalizedProvider(provider.provider) == "openai-codex",
           let scope = window.scope, !scope.isEmpty, !["account", "api-key"].contains(scope),
           !applicableWindows(provider).isEmpty {
            return false
        }
        return true
    }

    private func collapsedWindow(_ provider: QuotaProvider) -> QuotaWindow? {
        let account = applicableWindows(provider)
        let candidates = account.isEmpty ? provider.windows : account
        if let exhausted = candidates.first(where: \.limitReached) { return exhausted }
        if let primary = candidates.first(where: { $0.windowId == "primary" }) { return primary }
        if let shortest = candidates.filter({ ($0.windowSeconds ?? 0) > 0 }).min(by: { $0.windowSeconds! < $1.windowSeconds! }) {
            return shortest
        }
        return candidates.first(where: { ["session", "current session"].contains($0.label.lowercased()) }) ?? candidates.first
    }

    private func collapsedRemainingPercent(_ provider: QuotaProvider) -> Double? {
        guard let window = collapsedWindow(provider) else { return nil }
        return window.remainingPercent
    }

    private func quotaPercentText(_ percent: Double) -> String {
        guard percent.isFinite else { return "Usage unavailable" }
        let remaining = max(0, min(100, percent))
        func part(_ value: Double) -> String {
            if value > 0 && value < 1 { return "<1%" }
            if value > 99 && value < 100 { return ">99%" }
            return "\(Int(value.rounded()))%"
        }
        return "\(part(100 - remaining)) used · \(part(remaining)) left"
    }

    private func windowLabel(_ window: QuotaWindow, provider: QuotaProvider) -> String {
        let generic = ["session", "current session", "weekly", "current week", "week", "monthly", "current month", "calendar month", "primary", "secondary"]
        var label = window.label
        var bucket: String?
        if !generic.contains(label.lowercased()), (window.windowSeconds ?? 0) > 0 || Self.normalizedProvider(provider.provider) == "openai-codex" {
            for suffix in ["current session", "current week", "current month", "calendar month", "session", "weekly", "week", "monthly", "primary", "secondary"] {
                if label.lowercased().hasSuffix(" " + suffix) {
                    bucket = String(label.dropLast(suffix.count)).trimmingCharacters(in: CharacterSet(charactersIn: " ·"))
                    label = String(label.suffix(suffix.count))
                    break
                }
            }
        }
        let raw = label.lowercased()
        if let seconds = window.windowSeconds, seconds.isFinite, seconds > 0 {
            let duration: String
            if seconds == 604800 {
                duration = "Weekly"
            } else if seconds.truncatingRemainder(dividingBy: 86400) == 0 {
                duration = String(format: "%gd", seconds / 86400)
            } else if seconds.truncatingRemainder(dividingBy: 3600) == 0 {
                duration = String(format: "%gh", seconds / 3600)
            } else if seconds.truncatingRemainder(dividingBy: 60) == 0 {
                duration = String(format: "%gm", seconds / 60)
            } else {
                duration = String(format: "%gs", seconds)
            }
            let durationOnly = raw.range(of: #"^\d+(\.\d+)?[dhms]( quota)?$"#, options: .regularExpression) != nil
            label = generic.contains(raw) || generic.contains(raw.replacingOccurrences(of: " quota", with: "")) || durationOnly
                ? duration : "\(label) (\(duration))"
        } else if ["monthly", "current month"].contains(raw) {
            label = "Monthly"
        } else if Self.normalizedProvider(provider.provider) == "openai-codex" {
            for (suffix, neutral) in [("current session", "Primary"), ("session", "Primary"), ("current week", "Secondary"), ("weekly", "Secondary")] {
                if raw == suffix {
                    label = neutral
                    break
                }
                if raw.hasSuffix(" " + suffix) {
                    let prefix = String(label.dropLast(suffix.count)).trimmingCharacters(in: CharacterSet(charactersIn: " ·"))
                    label = "\(prefix) · \(neutral)"
                    break
                }
            }
        }
        if let bucket, !bucket.isEmpty {
            label = "\(bucket) · \(label)"
        } else if generic.contains(raw) || generic.contains(raw.replacingOccurrences(of: " quota", with: "")),
                  let scope = window.scope, scope != "account", !scope.isEmpty {
            label = "\(scope) · \(label)"
        }
        return label
    }

    private func applicableWindows(_ provider: QuotaProvider) -> [QuotaWindow] {
        provider.windows.filter { window in
            if let scope = window.scope { return ["account", "api-key"].contains(scope) }
            return ["session", "current session", "weekly", "current week", "monthly", "current month", "calendar month", "account credits", "api key limit", "api key quota"].contains(window.label.lowercased())
        }
    }

    private func providerIsExhausted(_ provider: QuotaProvider) -> Bool {
        guard provider.status == "ok", !provider.windows.isEmpty else { return false }
        let account = applicableWindows(provider)
        return account.isEmpty ? provider.windows.allSatisfy(\.limitReached) : account.contains(where: \.limitReached)
    }

    // The "Extra usage: 242.00 / 200.00 USD" overflow-spend line. It's noisy and
    // easy to misread as a hard cap, so it's hidden from the expanded detail rows.
    private func isExtraUsageDetail(_ detail: String) -> Bool {
        detail.lowercased().hasPrefix("extra usage")
    }

    // The plan/tier badge shown at the right of a provider row. Prefer whatever the
    // reader supplied; for Claude, fall back to the local Claude subscription
    // (organizationType / rate-limit tier from ~/.claude.json) so a Team/Max/Pro
    // subscription shows even when the gateway payload carries no plan.
    private func displayPlan(_ provider: QuotaProvider) -> String? {
        if let plan = provider.plan, !plan.isEmpty {
            if Self.normalizedProvider(provider.provider) == "openai-codex" {
                switch plan.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "prolite": return "Pro"
                case "pro": return "Pro (More)"
                case "promax": return "Pro (Max)"
                default: break
                }
            }
            return plan
        }
        if Self.normalizedProvider(provider.provider) == "anthropic" {
            return Self.claudeSubscriptionLabel
        }
        return nil
    }

    // Claude's subscription from the Claude Code global config's oauthAccount
    // (~/.claude.json, or .claude.json inside a custom Claude folder). Maps the
    // organizationType / seatTier / rate-limit tier to a short badge (Team, Max, Pro).
    private static var claudeSubscriptionCache: (path: String, label: String?)?

    static var claudeSubscriptionLabel: String? {
        let folder = location("claude").url
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let file = folder.path == home.appendingPathComponent(".claude").path
            ? home.appendingPathComponent(".claude.json") : folder.appendingPathComponent(".claude.json")
        if let cached = claudeSubscriptionCache, cached.path == file.path {
            return cached.label
        }
        let label = claudeSubscription(at: file)
        claudeSubscriptionCache = (file.path, label)
        return label
    }

    private static func claudeSubscription(at path: URL) -> String? {
        guard let data = try? Data(contentsOf: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = root["oauthAccount"] as? [String: Any] else { return nil }
        let orgType = (account["organizationType"] as? String ?? "").lowercased()
        let seat = (account["seatTier"] as? String ?? "").lowercased()
        let tier = (account["userRateLimitTier"] as? String ?? "").lowercased()
        if orgType.contains("team") || seat.contains("team") { return "Team" }
        if orgType.contains("enterprise") { return "Enterprise" }
        if tier.contains("max") { return "Max" }
        if tier.contains("pro") { return "Pro" }
        return nil
    }

    // After each fetch, diff every connected+ok provider's exhaustion against the
    // last reading. A provider that WAS out of quota and now has some again just
    // reset — stamp it so its row and pet briefly celebrate. Disconnected / non-ok
    // readings are ignored (a source dropping offline isn't a reset), so a reset
    // that happens while a source is briefly down is still caught on reconnect.
    private func noteQuotaTransitions() {
        for source in sources where source.connected {
            for provider in source.providers where provider.status == "ok" {
                let key = providerKey(source.kind, provider.provider)
                if providerIsExhausted(provider) {
                    exhaustedProviderKeys.insert(key)
                } else if exhaustedProviderKeys.remove(key) != nil {
                    quotaRecoveredAt[key] = Date()
                }
            }
        }
    }

    // True while a provider is inside its post-reset celebration window.
    private func providerRecentlyRecovered(_ key: String) -> Bool {
        guard let at = quotaRecoveredAt[key] else { return false }
        return Date().timeIntervalSince(at) < Self.quotaRecoveryCelebration
    }

    // Labels of a source's providers still inside their celebration window — the
    // pet waves and names them while any is present.
    private func recoveredProviderLabels(_ kind: GatewayKind) -> [String] {
        (sources.first { $0.kind == kind }?.providers ?? []).compactMap { p in
            providerRecentlyRecovered(providerKey(kind, p.provider)) ? p.label : nil
        }
    }

    private func formattedAmount(_ amount: Double, currency: String?) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = currency ?? "USD"
        formatter.maximumFractionDigits = 2
        formatter.minimumFractionDigits = 2
        return formatter.string(from: NSNumber(value: amount)) ?? String(format: "$%.2f", amount)
    }

    // Canonical provider identity — one source of truth so a provider looks the
    // SAME across sources (Local vs Hermes) and in the pet. Aliases collapse to a
    // canonical slug, then colour/label/symbol are derived from that.
    static func normalizedProvider(_ slug: String) -> String {
        switch slug.lowercased() {
        case "anthropic", "claude", "claude-sub":          return "anthropic"
        case "openai-codex", "codex", "openai", "chatgpt": return "openai-codex"
        case "openrouter":                                 return "openrouter"
        case "opencode":                                   return "opencode"
        case "copilot", "copilot-acp", "github-copilot":   return "copilot"
        case "antigravity", "agy":                          return "antigravity"
        default:                                           return slug.lowercased()
        }
    }

    // Named per-account providers keep their own slug (their own row, dot and hide
    // state) but take their vendor's colour: from the gateway's `family`, else a
    // "claude-*" slug is a Claude account.
    static var providerFamilies: [String: String] = [:]

    static func providerFamily(_ slug: String) -> String {
        let normalized = normalizedProvider(slug)
        if let family = providerFamilies[normalized] { return family }
        if normalized.hasPrefix("claude-") { return "anthropic" }
        return normalized
    }

    static func providerHex(_ slug: String) -> String {
        switch providerFamily(slug) {
        case "openrouter":   return "#8e1afe"   // purple
        case "opencode":     return "#38bdf8"   // sky blue (opencode's own OpenRouter key)
        case "anthropic":    return "#d97757"   // orange
        case "openai-codex": return "#10a37f"   // green
        case "copilot":      return "#6e7681"   // grey
        case "antigravity":  return "#4285f4"
        default:             return "#8e8e93"   // unknown → neutral grey
        }
    }

    static func providerLabel(_ slug: String) -> String {
        switch normalizedProvider(slug) {
        case "openrouter":   return "OpenRouter"
        case "opencode":     return "opencode"
        case "anthropic":    return "Claude"
        case "openai-codex": return "Codex"
        case "antigravity":  return "Antigravity"
        default:             return slug.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    // The gateway's provider rows a session belongs to: the provider it runs on. When
    // only its vendor is known it could be on any of that vendor's accounts. Empty when
    // the connected gateway doesn't list its provider: another account of the same vendor
    // isn't it, unless the gateway has just the one row for all of them.
    static func linkedProviders(_ session: GatewaySession, in rows: [QuotaProvider]) -> [QuotaProvider] {
        let slug = normalizedProvider(session.provider)
        let own = rows.filter { normalizedProvider($0.provider) == slug }
        guard own.isEmpty else { return own }
        let vendor = providerFamily(slug.isEmpty ? session.vendor : slug)
        let accounts = rows.filter { providerFamily($0.provider) == vendor }
        let vendorOnly = accounts.map { normalizedProvider($0.provider) } == [vendor]
        return slug.isEmpty || slug == vendor || vendorOnly ? accounts : []
    }

    private func providerBrandColor(_ provider: QuotaProvider) -> NSColor {
        providerBrandColor(provider.provider)
    }

    private func providerBrandColor(_ provider: String) -> NSColor {
        NSColor(activityHex: Self.providerHex(provider))
            ?? NSColor(deviceRed: 16 / 255, green: 163 / 255, blue: 127 / 255, alpha: 1)
    }

    // Draws a provider status dot into the current context: the dot in the
    // provider's own colour, an optional GLOW (in that colour) while it's running a
    // session right now, and — when it's out of quota or not connected — a single
    // RED "buffer" ring outside it (replacing the healthy dot's white outline), so
    // the problem reads at a glance.
    private func drawProviderDot(in rect: NSRect, color: NSColor, ringColor: NSColor?, active: Bool = false, whiteOutline: Bool = true) {
        let s = rect.width
        let fillInset = ringColor != nil ? s * 0.26 : s * 0.12
        let dotRect = rect.insetBy(dx: fillInset, dy: fillInset)
        // A provider running a session RIGHT NOW glows its menu-bar dot in its own
        // colour — as prominent as the pet's per-point session glow.
        if active {
            // Soft colour wash so the glow reads clearly IN the provider's colour.
            color.withAlphaComponent(0.22).setFill()
            NSBezierPath(ovalIn: dotRect.insetBy(dx: -4, dy: -4)).fill()
            NSGraphicsContext.current?.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = color.withAlphaComponent(0.95)
            shadow.shadowBlurRadius = 4.2
            shadow.shadowOffset = .zero
            shadow.set()
            color.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            NSBezierPath(ovalIn: dotRect).fill()   // second pass strengthens the glow
            NSGraphicsContext.current?.restoreGraphicsState()
        }
        color.setFill()
        NSBezierPath(ovalIn: dotRect).fill()
        if let ringColor {
            // Alert (out of quota / not connected): a SINGLE red "buffer" ring
            // outside the dot — one clean line, no extra hugging outline.
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: s * 0.1, dy: s * 0.1))
            ringColor.setStroke()
            ring.lineWidth = max(2, s * 0.16)
            ring.stroke()
        } else if whiteOutline {
            // Healthy: a thin white outline hugging the dot — the pet's point style.
            // Skipped in the dropdown menu (plain dots there).
            let outline = NSBezierPath(ovalIn: dotRect)
            NSColor.white.withAlphaComponent(0.85).setStroke()
            outline.lineWidth = max(0.75, s * 0.09)
            outline.stroke()
        }
    }

    // The RED alert colour for a provider that's out of quota OR not connected —
    // used for BOTH the dot's outline and the outer ring; nil when it's fine. A
    // provider that's connected but momentarily can't read its usage (e.g. a 429)
    // is not an "issue", so it keeps its plain white-outlined dot.
    private func providerRingColor(_ provider: QuotaProvider, connected: Bool) -> NSColor? {
        if !connected || providerIsExhausted(provider) { return .hermesRed }
        return nil
    }

    private func providerDotImage(_ provider: QuotaProvider, size: CGFloat, connected: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size))
        image.lockFocus()
        let ring = providerRingColor(provider, connected: connected)
        // Dropdown dots are plain (no white outline / no glow) — only the red alert
        // ring shows here; the pet-style outline+glow lives on the header + pets.
        drawProviderDot(in: NSRect(x: 0, y: 0, width: size, height: size),
                        color: providerBrandColor(provider), ringColor: ring, whiteOutline: false)
        image.unlockFocus()
        image.isTemplate = false
        image.accessibilityDescription = !connected ? "\(provider.label) is not connected — sign in" : ring != nil ? "\(provider.label) is out of quota" : "\(provider.label) is active"
        return image
    }


    private func providerSummary(_ provider: QuotaProvider, connected: Bool, includeReset: Bool = true) -> String {
        guard connected else { return "Disconnected · sign in" }
        guard provider.status == "ok" else {
            return provider.status.replacingOccurrences(of: "_", with: " ").capitalized
        }
        guard let window = collapsedWindow(provider) else { return "Quota unavailable" }
        let value: String
        if let amount = window.remainingAmount {
            value = "\(formattedAmount(amount, currency: window.currency)) available"
        } else if window.limitReached {
            value = "Limit reached"
        } else if let percent = window.remainingPercent {
            value = quotaPercentText(percent)
        } else {
            value = "Usage unavailable"
        }
        let base = "\(windowLabel(window, provider: provider)) · \(value)"
        if includeReset, let reset = preciseCountdown(window.resetsAt) {
            return "\(base) · resets in \(reset)"
        }
        return base
    }

    private func statusDotsImage() -> NSImage {
        // Closed-menu circles are grouped BY SOURCE (section), with an extra gap
        // between sources so Hermes vs Local is distinguishable at a glance. Each
        // source contributes only the providers you haven't hidden with the eye.
        let step: CGFloat = 15      // per-dot advance
        let sectionGap: CGFloat = 9 // extra space between source sections
        let height: CGFloat = 21    // taller than the 11px dot so an active dot's glow fits
        let dotY: CGFloat = 5
        let lead: CGFloat = 6       // horizontal padding so an edge dot's glow isn't clipped
        let sections: [(kind: GatewayKind, connected: Bool, providers: [QuotaProvider])] = sources.compactMap { source in
            let visible = source.providers.filter { providerShownInMenuBar(source.kind, $0.provider) }
            return visible.isEmpty ? nil : (source.kind, source.connected, visible)
        }
        let dotCount = sections.reduce(0) { $0 + $1.providers.count }

        if dotCount == 0 {
            let image = NSImage(size: NSSize(width: 15, height: height))
            image.lockFocus()
            let color = anyConnected ? NSColor.tertiaryLabelColor : NSColor.hermesRed
            color.setStroke()
            let dot = NSBezierPath(ovalIn: NSRect(x: 2, y: dotY, width: 11, height: 11))
            dot.lineWidth = 2
            dot.stroke()
            image.unlockFocus()
            image.isTemplate = false
            return image
        }

        let width = CGFloat(dotCount) * step + CGFloat(max(0, sections.count - 1)) * sectionGap + lead * 2
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()
        var x: CGFloat = lead
        for (index, section) in sections.enumerated() {
            for provider in section.providers {
                drawProviderDot(in: NSRect(x: x, y: dotY, width: 11, height: 11),
                                color: providerBrandColor(provider.provider),
                                ringColor: providerRingColor(provider, connected: section.connected),
                                active: providerActive(section.kind, provider.provider))
                x += step
            }
            if index < sections.count - 1 { x += sectionGap }
        }
        image.unlockFocus()
        image.isTemplate = false
        return image
    }

    // One-liner for the header / tooltips summarising the enabled sources.
    private func connectionSummary() -> String {
        let enabled = enabledGateways()
        if enabled.isEmpty { return "Nothing enabled — enable Hermes or Local" }
        if needsLogin {
            let names = sources.filter { $0.failureState == .authenticationRequired }.map { sourceName($0.kind) }.joined(separator: " and ")
            return "Sign in to \(names) to see quotas"
        }
        // Per-source status, e.g. "Hermes connected · Local disconnected".
        return enabled.map { kind in
            let connected = sources.first { $0.kind == kind }?.connected ?? false
            if let message = sourcePolicies[kind]?.message { return "\(sourceName(kind)): \(message)" }
            return "\(sourceName(kind)) \(connected ? "connected" : "disconnected")"
        }.joined(separator: " · ")
    }

    private func windowView(_ window: QuotaWindow, provider: QuotaProvider) -> NSView {
        let value = window.remainingPercent ?? 0
        let hasValue = window.remainingPercent != nil || window.remainingAmount != nil
        // The progress bar carries the PROVIDER's brand colour (red when
        // exhausted); the value TEXT stays high-contrast, warming to orange when
        // the quota is low so it stands out.
        let low = window.remainingPercent.map { $0 <= 15 } ?? false
        let bar = hasValue ? barColor(for: provider, remainingPercent: window.remainingPercent) : NSColor.tertiaryLabelColor
        let valueColor: NSColor = hasValue ? (window.limitReached ? NSColor.hermesRed : low ? NSColor.hermesOrange : menuPrimaryColor()) : menuTertiaryColor()
        let displayValue: String
        if let amount = window.remainingAmount {
            displayValue = "\(formattedAmount(amount, currency: window.currency)) available"
        } else if let percent = window.remainingPercent {
            displayValue = window.limitReached ? "Limit reached" : quotaPercentText(percent)
        } else {
            displayValue = "Unavailable"
        }

        if window.limitReached {
            let view = menuMaterialView(NSRect(x: 0, y: 0, width: 360, height: 58))
            view.addSubview(label(windowLabel(window, provider: provider), frame: NSRect(x: 28, y: 36, width: 170, height: 16), font: .systemFont(ofSize: 12, weight: .medium)))
            view.addSubview(label(displayValue, frame: NSRect(x: 190, y: 35, width: 150, height: 17), font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold), color: valueColor, alignment: .right))
            let resetLine = preciseCountdown(window.resetsAt).map { "Resets in \($0)" } ?? "No reset time reported"
            view.addSubview(label(resetLine, frame: NSRect(x: 28, y: 19, width: 312, height: 15), font: .systemFont(ofSize: 11, weight: .medium), color: menuPrimaryColor()))
            if window.remainingAmount == nil, let percent = window.remainingPercent {
                view.addSubview(label(quotaPercentText(percent), frame: NSRect(x: 28, y: 3, width: 312, height: 14), font: .monospacedDigitSystemFont(ofSize: 10, weight: .medium), color: valueColor))
            }
            return view
        }

        // In-quota: compact row — label + value, a thin bar, and a subtitle.
        let view = menuMaterialView(NSRect(x: 0, y: 0, width: 360, height: 42))
        view.addSubview(label(windowLabel(window, provider: provider), frame: NSRect(x: 28, y: 25, width: 140, height: 15), font: .systemFont(ofSize: 11, weight: .medium)))
        view.addSubview(label(displayValue, frame: NSRect(x: 174, y: 24, width: 166, height: 16), font: .monospacedDigitSystemFont(ofSize: 11, weight: .semibold), color: valueColor, alignment: .right))
        if windowShowsBar(window, provider: provider) {
            let track = NSView(frame: NSRect(x: 28, y: 15, width: 312, height: 5))
            track.wantsLayer = true
            track.layer?.cornerRadius = 2.5
            track.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.28).cgColor
            let fillWidth = 312 * max(0, min(100, value)) / 100
            let fill = NSView(frame: NSRect(x: 0, y: 0, width: fillWidth, height: 5))
            fill.wantsLayer = true
            fill.layer?.cornerRadius = 2.5
            fill.layer?.backgroundColor = bar.cgColor
            track.addSubview(fill)
            view.addSubview(track)
        }
        let subtitle: String
        if window.remainingAmount != nil, let detail = window.detail, let countdown = preciseCountdown(window.resetsAt) {
            subtitle = "\(detail) · resets in \(countdown)"
        } else if let reset = formattedReset(window.resetsAt) {
            subtitle = "Resets \(reset)"
        } else if let detail = window.detail {
            subtitle = detail
        } else if window.remainingAmount != nil {
            subtitle = "Available to spend"
        } else {
            subtitle = "No reset time reported"
        }
        view.addSubview(label(subtitle, frame: NSRect(x: 28, y: 2, width: 312, height: 13), font: .systemFont(ofSize: 9.5), color: menuSecondaryColor()))
        return view
    }

    // A precise "2h 15m" / "4d 3h" / "12m" countdown to a reset time — more
    // detailed than RelativeDateTimeFormatter's coarse "in 2 hours". Nil when the
    // time is missing, unparseable, or already past.
    private func preciseCountdown(_ resetsAt: String?) -> String? {
        guard let date = parsedDate(resetsAt) else { return nil }
        let secs = Int(date.timeIntervalSinceNow)
        guard secs > 0 else { return nil }
        let days = secs / 86400, hours = (secs % 86400) / 3600, mins = (secs % 3600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(mins)m" }
        return "\(max(1, mins))m"
    }

    private func detailView(_ detail: String) -> NSView {
        let view = menuMaterialView(NSRect(x: 0, y: 0, width: 360, height: 25))
        let image = NSImageView(frame: NSRect(x: 28, y: 6, width: 12, height: 12))
        image.image = NSImage(systemSymbolName: "creditcard", accessibilityDescription: nil)
        image.contentTintColor = menuTertiaryColor()
        view.addSubview(image)
        view.addSubview(label(detail, frame: NSRect(x: 47, y: 4, width: 293, height: 17), font: .systemFont(ofSize: 10.5), color: menuSecondaryColor()))
        return view
    }

    private func messageView(_ message: String, color: NSColor? = nil) -> NSView {
        let view = menuMaterialView(NSRect(x: 0, y: 0, width: 360, height: 30))
        view.addSubview(label(message, frame: NSRect(x: 28, y: 6, width: 312, height: 18), font: .systemFont(ofSize: 11), color: color ?? menuSecondaryColor()))
        return view
    }

    // Shown in place of a disconnected source's provider rows: no providers, no
    // quota — just a "sign in to fix" prompt with the login button right here in
    // the provider window (not only the small header icon).
    private func disconnectedPromptView(_ source: SourceQuota) -> NSView {
        if source.failureState == .unavailable {
            return messageView("Gateway unavailable — retrying", color: .hermesOrange)
        }
        let view = menuMaterialView(NSRect(x: 0, y: 0, width: 360, height: 44))
        let icon = NSImageView(frame: NSRect(x: 30, y: 14, width: 16, height: 16))
        icon.image = NSImage(systemSymbolName: "person.crop.circle.badge.exclamationmark", accessibilityDescription: nil)
        icon.contentTintColor = .hermesRed
        view.addSubview(icon)
        let msg = source.kind == .hermes
            ? "Not signed in — sign in to see quotas"
            : "Sign in to your local providers to see quotas"
        view.addSubview(label(msg, frame: NSRect(x: 54, y: 15, width: 196, height: 15),
                              font: .systemFont(ofSize: 11), color: menuSecondaryColor()))
        if source.kind == .hermes {
            let btn = textActionButton("Sign in", action: #selector(signInGateway), glowColor: .hermesGreen)
            btn.frame = NSRect(x: 258, y: 9, width: 88, height: 26)
            view.addSubview(btn)
        }
        return view
    }

    private func textActionButton(_ title: String, action: Selector, glowColor: NSColor = .hermesBlue) -> HoverGlowButton {
        let button = HoverGlowButton(title: title, target: self, action: action)
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11, weight: .medium)
        button.glowColor = glowColor
        return button
    }

    private func iconActionButton(_ image: NSImage?, label: String, action: Selector, glowColor: NSColor = .hermesBlue) -> HoverGlowButton {
        let button = HoverGlowButton(title: "", target: self, action: action)
        button.controlSize = .small
        button.image = image
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyDown
        button.setAccessibilityLabel(label)
        button.glowColor = glowColor
        return button
    }

    private static let sourceOrder: [GatewayKind] = [.hermes, .local]

    // The sources are configured by the user via a multi-select dropdown — Hermes
    // (the gateway) and Local (locally-authenticated providers), both OFF by
    // default. The "Sources" row is a disclosure: click it to expand a checkbox per
    // source (rendered by rebuildMenu as sourceOptionsRow), so you can activate one
    // or BOTH and it STAYS OPEN while you toggle. No fallback — deselecting a source
    // drops its providers.
    private func gatewayRowView() -> NSView {
        let enabled = enabledGateways()
        // Plain row — no hover/border effect (the disclosure just toggles the chips
        // below). Keeps click-to-expand without the selection outline.
        let view = menuMaterialView(NSRect(x: 0, y: 0, width: 360, height: 40))
        let icon = NSImageView(frame: NSRect(x: 16, y: 12, width: 16, height: 16))
        icon.image = NSImage(systemSymbolName: "network", accessibilityDescription: nil)
        icon.contentTintColor = enabled.isEmpty ? .tertiaryLabelColor : (anyConnected ? .hermesBlue : .hermesRed)
        view.addSubview(icon)

        view.addSubview(label("Sources", frame: NSRect(x: 42, y: 12, width: 90, height: 16),
                              font: .systemFont(ofSize: 12, weight: .medium)))

        // Right-aligned summary of what's active + a disclosure chevron. A plain
        // NSButton in the row (reliable — nested NSMenus don't work inside a
        // status-bar menu, which is why the old pull-down didn't respond).
        // Closed Sources row: don't spell out the active source NAMES (they're in
        // the expanded chips). When nothing is active, keep a "Select…" prompt;
        // otherwise show a small status dot per active source as a glanceable hint.
        let active = Self.sourceOrder.filter { gatewayEnabled($0) }
        if active.isEmpty {
            view.addSubview(label("Select…", frame: NSRect(x: 176, y: 12, width: 150, height: 16),
                                  font: .systemFont(ofSize: 12), color: menuTertiaryColor(), alignment: .right))
        } else {
            // Dots laid out right-to-left, ending just left of the chevron.
            var dx: CGFloat = 322
            for kind in active.reversed() {
                let connected = sources.first { $0.kind == kind }?.connected ?? false
                let loading = activating.contains(kind)
                let color: NSColor = loading ? .hermesBlue : (connected ? .hermesGreen : .hermesRed)
                let d = NSImageView(frame: NSRect(x: dx, y: 15, width: 9, height: 9))
                d.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
                d.contentTintColor = color
                d.imageScaling = .scaleProportionallyDown
                view.addSubview(d)
                dx -= 14
            }
        }
        let chevron = NSImageView(frame: NSRect(x: 334, y: 13, width: 12, height: 14))
        chevron.image = NSImage(systemSymbolName: sourcesExpanded ? "chevron.up" : "chevron.down", accessibilityDescription: nil)
        chevron.contentTintColor = menuTertiaryColor()
        chevron.imageScaling = .scaleProportionallyDown
        view.addSubview(chevron)

        // Whole-row toggle for the disclosure.
        let button = NSButton(frame: view.bounds)
        button.isBordered = false
        button.title = ""
        button.target = self
        button.action = #selector(toggleSourcesExpanded)
        button.setAccessibilityLabel(sourcesExpanded ? "Hide sources" : "Choose which sources are active")
        view.addSubview(button)
        return view
    }

    @objc private func toggleSourcesExpanded() {
        sourcesExpanded.toggle()
        rebuildMenu()
        applyMenuWindowAppearance()
    }

    // The source toggles laid out SIDE BY SIDE in one row (was one full-width row
    // per source stacked vertically, which wasted space). Each source is a compact
    // chip — status dot + name + state — that fills with its status colour when
    // active and highlights on hover; clicking it toggles that source and the menu
    // stays open, so you can activate one or both.
    private func sourceOptionsRow() -> NSView {
        let row = menuMaterialView(NSRect(x: 0, y: 0, width: 360, height: 42))
        let kinds = Self.sourceOrder
        let sideInset: CGFloat = 16, gap: CGFloat = 8
        let totalW = 360 - sideInset * 2 - gap * CGFloat(kinds.count - 1)
        let chipW = totalW / CGFloat(kinds.count)
        for (index, kind) in kinds.enumerated() {
            let x = sideInset + CGFloat(index) * (chipW + gap)
            row.addSubview(sourceChip(kind, frame: NSRect(x: x, y: 5, width: chipW, height: 32)))
        }
        return row
    }

    private func sourceChip(_ kind: GatewayKind, frame: NSRect) -> NSView {
        let on = gatewayEnabled(kind)
        let loading = activating.contains(kind)
        let connected = sources.first { $0.kind == kind }?.connected ?? false
        // Accent = the state colour: blue while activating, green connected, red
        // signed-out; grey when the source is off.
        let accent: NSColor = !on ? .tertiaryLabelColor
            : loading ? .hermesBlue
            : connected ? .hermesGreen : .hermesRed
        let active = on && connected && !loading

        // The chip is a hover row so it GLOWS on hover; a soft accent-tinted pill
        // sits behind for the badge look (no border at rest — only on hover).
        let chip = hoverRow(frame, tint: accent, persistent: false)
        chip.hoverGlow = true
        let bg = NSView(frame: NSRect(x: 6, y: 2, width: frame.width - 12, height: frame.height - 4))
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 9
        bg.layer?.backgroundColor = (on ? accent.withAlphaComponent(0.16)
                                        : NSColor.secondaryLabelColor.withAlphaComponent(0.08)).cgColor
        chip.addSubview(bg)

        let dot = NSImageView(frame: NSRect(x: 16, y: (frame.height - 10) / 2, width: 10, height: 10))
        dot.image = NSImage(systemSymbolName: on ? "circle.fill" : "circle", accessibilityDescription: nil)
        dot.contentTintColor = on ? accent : menuTertiaryColor()
        dot.imageScaling = .scaleProportionallyDown
        chip.addSubview(dot)

        chip.addSubview(label(sourceName(kind), frame: NSRect(x: 34, y: (frame.height - 15) / 2, width: frame.width - 100, height: 15),
                              font: .systemFont(ofSize: 12, weight: on ? .semibold : .regular),
                              color: on ? menuPrimaryColor() : menuSecondaryColor()))

        // ACTIVE reads as just a green point on the right (no "Active" text). Other
        // states keep a small labelled pill so you know what a tap will do.
        if active {
            let point = NSImageView(frame: NSRect(x: frame.width - 24, y: (frame.height - 10) / 2, width: 10, height: 10))
            point.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Active")
            point.contentTintColor = .hermesGreen
            point.imageScaling = .scaleProportionallyDown
            chip.addSubview(point)
        } else {
            let unavailable = sources.first { $0.kind == kind }?.failureState == .unavailable
            let state = !on ? "Off" : loading ? "Activating" : unavailable ? "Retrying" : "Sign in"
            let pillW: CGFloat = 62
            let statePill = NSView(frame: NSRect(x: frame.width - pillW - 12, y: (frame.height - 17) / 2, width: pillW, height: 17))
            statePill.wantsLayer = true
            statePill.layer?.cornerRadius = 8.5
            statePill.layer?.backgroundColor = (on ? accent.withAlphaComponent(0.9)
                                                   : NSColor.secondaryLabelColor.withAlphaComponent(0.14)).cgColor
            statePill.addSubview(label(state, frame: NSRect(x: 0, y: 1, width: pillW, height: 14),
                                       font: .systemFont(ofSize: 9, weight: .semibold),
                                       color: on ? .white : menuTertiaryColor(), alignment: .center))
            chip.addSubview(statePill)
        }

        let button = NSButton(frame: chip.bounds)
        button.isBordered = false
        button.title = ""
        button.identifier = NSUserInterfaceItemIdentifier(kind.rawValue)
        button.target = self
        button.action = #selector(toggleGatewayEnabled(_:))
        button.setAccessibilityLabel(on ? "Deactivate \(sourceName(kind))" : "Activate \(sourceName(kind))")
        chip.addSubview(button)
        return chip
    }

    // App-only appearance override, independent of the rest of macOS. nil/"system"
    // follows the OS; "light"/"dark" force it. The app otherwise uses semantic
    // colours + native menu vibrancy, so forcing .aqua / .darkAqua makes the whole
    // menu (and pets) match that theme's colours.
    private var appAppearanceMode: String {
        get { UserDefaults.standard.string(forKey: "appAppearance") ?? "system" }
        set { UserDefaults.standard.set(newValue, forKey: "appAppearance") }
    }

    private func applyAppearance() {
        switch appAppearanceMode {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark":  NSApp.appearance = NSAppearance(named: .darkAqua)
        default:      NSApp.appearance = nil   // follow the system
        }
    }

    // The NSAppearance the app theme forces (nil = follow the system). A status-bar
    // NSMenu renders in the SYSTEM appearance regardless of NSApp.appearance, so we
    // also (a) override the menu window's appearance as it opens and (b) paint each
    // row an opaque themed background — together they re-theme the dropdown.
    private func themedAppearance() -> NSAppearance? {
        switch appAppearanceMode {
        case "light": return NSAppearance(named: .aqua)
        case "dark":  return NSAppearance(named: .darkAqua)
        default:      return nil
        }
    }

    // Whether the menu is effectively rendering LIGHT (forced Light, or System while
    // macOS is light). The translucent light menu washes out the default tertiary/
    // secondary greys, so muted text roles darken in that case only.
    private var isLightTheme: Bool {
        switch appAppearanceMode {
        case "light": return true
        case "dark":  return false
        default:      return NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != .darkAqua
        }
    }

    // Explicit text colours for a light theme, so readability never depends on
    // semantic-colour resolution (which could render light-on-light). Fixed dark
    // greys on the soft light background; native greys in dark.
    private func menuPrimaryColor() -> NSColor { isLightTheme ? NSColor(srgbRed: 0.11, green: 0.11, blue: 0.13, alpha: 1) : .labelColor }
    private func menuSecondaryColor() -> NSColor { isLightTheme ? NSColor(srgbRed: 0.26, green: 0.26, blue: 0.29, alpha: 1) : .secondaryLabelColor }
    private func menuTertiaryColor() -> NSColor { isLightTheme ? NSColor(srgbRed: 0.40, green: 0.40, blue: 0.43, alpha: 1) : .tertiaryLabelColor }

    // Push the forced theme onto the live menu window (shared by all item views) so
    // its border/margins match the repainted rows. Best-effort; async catches the
    // window once AppKit has created it for display.
    private func applyMenuWindowAppearance() {
        let appearance = themedAppearance()
        let assign: () -> Void = { [weak menu] in
            if let window = menu?.items.lazy.compactMap({ $0.view?.window }).first {
                window.appearance = appearance
            }
        }
        assign()
        DispatchQueue.main.async(execute: assign)
    }

    // Icon + tooltip reflect the CURRENT mode (and what a click switches to). The
    // cycle is System → Light → Dark → System, so "System" stays reachable.
    private func appearanceSymbolName() -> String {
        switch appAppearanceMode {
        case "light": return "sun.max.fill"
        case "dark":  return "moon.fill"
        default:      return "circle.lefthalf.filled"   // following the system
        }
    }

    private func appearanceTooltip() -> String {
        switch appAppearanceMode {
        case "light": return "Theme: Light — click for Dark"
        case "dark":  return "Theme: Dark — click for System"
        default:      return "Theme: System — click for Light"
        }
    }

    @objc private func cycleAppearance() {
        switch appAppearanceMode {
        case "light": appAppearanceMode = "dark"
        case "dark":  appAppearanceMode = "system"
        default:      appAppearanceMode = "light"
        }
        applyAppearance()
        updateStatusItem()
        rebuildMenu()
        applyMenuWindowAppearance()   // retheme the open dropdown live
        updateActivityPets()
        settingsWindow?.applyTheme()
    }

    private func actionBarView() -> NSView {
        let view = menuMaterialView(NSRect(x: 0, y: 0, width: 360, height: 42))
        // Right cluster: Settings, app-theme toggle, Check-for-Updates and Close. (The
        // GitHub link is a small icon in the title header, next to the "Updated" time.)
        let settings = iconActionButton(NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil),
                                        label: "Settings", action: #selector(openSettings), glowColor: .hermesBlue)
        settings.frame = NSRect(x: 218, y: 7, width: 28, height: 28)
        view.addSubview(settings)

        let theme = iconActionButton(NSImage(systemSymbolName: appearanceSymbolName(), accessibilityDescription: nil),
                                     label: appearanceTooltip(),
                                     action: #selector(cycleAppearance), glowColor: .hermesBlue)
        theme.frame = NSRect(x: 250, y: 7, width: 28, height: 28)
        view.addSubview(theme)

        // When already on the latest, the Update button is DISABLED and shows a
        // "checkmark" (clearly "up to date") instead of the ambiguous refresh arrows;
        // when an update is available it shows a download arrow and is enabled.
        let upToDate = (updateAvailable == false)
        let updateSymbol = upToDate ? "checkmark.circle" : (updateAvailable == true ? "arrow.down.circle" : "arrow.triangle.2.circlepath")
        let update = iconActionButton(NSImage(systemSymbolName: updateSymbol, accessibilityDescription: nil),
                                      label: upToDate ? "Up to date" : "Check for Updates (pull latest from the repo)",
                                      action: #selector(checkForUpdates),
                                      glowColor: updateAvailable == true ? .hermesGreen : .hermesBlue)
        update.frame = NSRect(x: 282, y: 7, width: 28, height: 28)
        update.isEnabled = !upToDate
        update.alphaValue = upToDate ? 0.4 : 1.0
        view.addSubview(update)

        let close = iconActionButton(NSImage(systemSymbolName: "xmark", accessibilityDescription: nil), label: "Close Provider Quotas", action: #selector(quit), glowColor: .hermesRed)
        close.frame = NSRect(x: 314, y: 7, width: 28, height: 28)
        view.addSubview(close)
        return view
    }

    // The project's GitHub page.
    static let repoURL = "https://github.com/gabrielAHN/quota-viewer-ios"

    @objc private func openSettings() {
        menu.cancelTracking()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let controller = self.settingsWindow ?? SettingsWindowController(model: self.settingsModel())
            self.settingsWindow = controller
            controller.reload()
            NSApp.activate(ignoringOtherApps: true)
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            controller.window?.orderFrontRegardless()
            controller.window?.makeFirstResponder(nil)
        }
    }

    private func locationsChanged() {
        Self.claudeSubscriptionCache = nil
        refreshDesktopStatus()
        refresh()
        scheduleAuthRefresh()
    }

    @objc private func openRepo() {
        menu.cancelTracking()
        if let url = URL(string: Self.repoURL) {
            NSWorkspace.shared.open(url)
        }
    }

    // Official GitHub circular mark (Invertocat) PNG, base64 — kept as data so the
    // single-file swiftc build stays self-contained (no bundle Resources needed).
    // Source: menubar/assets/github-mark.png (GitHub-Mark logo, white→transparent
    // as a tintable template). SF Symbols has no GitHub logo.
    private static let githubMarkBase64 =
        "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"

    private func githubIcon(size: CGFloat) -> NSImage {
        // Decode once, cached; render into a fixed-size template so it tints like
        // the other action icons and stays crisp at the menu's small size.
        if let cached = Self.cachedGithubIcon, cached.size.width == size { return cached }
        guard let data = Data(base64Encoded: Self.githubMarkBase64),
              let src = NSImage(data: data) else {
            return NSImage(size: NSSize(width: size, height: size))
        }
        let image = NSImage(size: NSSize(width: size, height: size))
        image.lockFocus()
        src.draw(in: NSRect(x: 0, y: 0, width: size, height: size),
                 from: .zero, operation: .sourceOver, fraction: 1.0)
        image.unlockFocus()
        image.isTemplate = true   // black-on-transparent → follows contentTintColor
        Self.cachedGithubIcon = image
        return image
    }
    private static var cachedGithubIcon: NSImage?

    // Where this app was installed from (a git checkout of the repo), recorded by
    // install-menubar.sh so "Check for Updates" knows what to pull + rebuild.
    private func sourceRepoPath() -> String? {
        if let p = UserDefaults.standard.string(forKey: "sourceRepo"),
           FileManager.default.fileExists(atPath: p + "/update.sh") {
            return p
        }
        return nil
    }

    private static func git() -> String {
        for p in ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"] where FileManager.default.isExecutableFile(atPath: p) {
            return p
        }
        return "/usr/bin/git"
    }

    private static func updateTarget(_ repo: String) -> String? {
        let remoteHead = run(git(), ["-C", repo, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"])
        let target = remoteHead.out.trimmingCharacters(in: .whitespacesAndNewlines)
        if remoteHead.code == 0, !target.isEmpty {
            return target
        }
        let main = run(git(), ["-C", repo, "rev-parse", "--verify", "origin/main"])
        return main.code == 0 ? "origin/main" : nil
    }

    @discardableResult
    private static func run(_ launch: String, _ args: [String], cwd: String? = nil) -> (code: Int32, out: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: launch)
        proc.arguments = args
        if let cwd { proc.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do { try proc.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return (proc.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    // Check the repo this app was installed from for newer commits; if behind,
    // offer to pull the latest and reinstall (rebuilds + relaunches the app). The
    // update runs DETACHED so it survives the app being booted out mid-reinstall.
    // A Homebrew install has no git checkout — its update path is `brew upgrade`.
    private func homebrewInstalled() -> Bool {
        Bundle.main.bundlePath.contains("/Cellar/provider-quotas/")
    }

    private func brewExecutable() -> String? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // Quiet background check run on menu open: works out whether the repo has
    // newer commits and updates `updateAvailable` so the action-bar Update button
    // can disable + change its icon when already on the latest. No alerts — that's
    // the explicit checkForUpdates() path. Homebrew installs (no git checkout) skip
    // the check and leave the button enabled.
    private func checkUpdateStatus() {
        guard !checkingUpdate, let repo = sourceRepoPath() else { return }
        checkingUpdate = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let git = Self.git()
            _ = Self.run(git, ["-C", repo, "fetch", "--quiet", "origin"])
            let behind = Self.commitsBehind(repo)
            DispatchQueue.main.async {
                guard let self else { return }
                self.checkingUpdate = false
                if let behind {
                    self.updateAvailable = behind > 0
                    self.rebuildMenu()
                }
            }
        }
    }

    // Commits the local checkout is behind its update target (nil if it can't be
    // determined — a detached/diverged checkout or a missing target).
    private static func commitsBehind(_ repo: String) -> Int? {
        let git = git()
        guard let target = updateTarget(repo) else { return nil }
        if run(git, ["-C", repo, "merge-base", "--is-ancestor", "HEAD", target]).code == 0 {
            let revisionList = run(git, ["-C", repo, "rev-list", "--count", "HEAD..\(target)"])
            guard revisionList.code == 0,
                  let count = Int(revisionList.out.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
            return count
        }
        if run(git, ["-C", repo, "merge-base", "--is-ancestor", target, "HEAD"]).code == 0 {
            return 0   // ahead of / at the target → up to date
        }
        return nil     // diverged
    }

    @objc private func checkForUpdates() {
        // The button lives in a custom view inside the status menu, which stays OPEN
        // when it's clicked — and an NSAlert can't present while the menu is still
        // tracking (so the click looked like it did nothing). Close the menu first;
        // the fetch runs in the background and the alerts present cleanly after.
        menu.cancelTracking()
        guard let repo = sourceRepoPath() else {
            // Homebrew install → `brew upgrade` (then restart the service).
            if homebrewInstalled(), let brew = brewExecutable() {
                Self.notify("Updating…", "brew upgrade provider-quotas")
                DispatchQueue.global(qos: .userInitiated).async {
                    let up = Self.run(brew, ["upgrade", "provider-quotas"])
                    if up.code == 0 { _ = Self.run(brew, ["services", "restart", "provider-quotas"]) }
                    DispatchQueue.main.async {
                        Self.notify(up.code == 0 ? "Updated" : "Update finished",
                                    up.out.isEmpty ? "brew upgrade provider-quotas" : String(up.out.suffix(300)))
                    }
                }
                return
            }
            Self.notify("Update unavailable", "Reinstall from a git clone (install-menubar.sh), or `brew upgrade provider-quotas`.")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let git = Self.git()
            let fetch = Self.run(git, ["-C", repo, "fetch", "--quiet", "origin"])
            if fetch.code != 0 {
                DispatchQueue.main.async { Self.notify("Update check failed", fetch.out.isEmpty ? "git fetch failed" : fetch.out) }
                return
            }
            guard let target = Self.updateTarget(repo) else {
                DispatchQueue.main.async { Self.notify("Update check failed", "The repository default branch could not be found.") }
                return
            }
            guard let behind = Self.commitsBehind(repo) else {
                DispatchQueue.main.async { Self.notify("Update unavailable", "The local checkout has changes that are not on \(target). Merge or switch branches before updating.") }
                return
            }
            DispatchQueue.main.async {
                self.updateAvailable = behind > 0
                if behind == 0 {
                    Self.notify("Up to date", "You're on the latest version.")
                    return
                }
                let alert = NSAlert()
                alert.messageText = "Update available"
                alert.informativeText = "\(behind) new commit\(behind == 1 ? "" : "s") on the repo. Pull the latest and reinstall now? The app will rebuild and relaunch."
                alert.addButton(withTitle: "Update")
                alert.addButton(withTitle: "Later")
                NSApp.activate(ignoringOtherApps: true)
                if alert.runModal() == .alertFirstButtonReturn {
                    // Detached: install-menubar.sh boots this app out and back in, so
                    // it must not be a child of this process.
                    Self.run("/bin/sh", ["-c", "nohup bash \(Self.shellQuote(repo))/update.sh \(Self.shellQuote(target)) >/tmp/provider-quotas-update.log 2>&1 &"])
                    Self.notify("Updating…", "Pulling the latest and reinstalling — the menu-bar app will relaunch shortly.")
                }
            }
        }
    }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func notify(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func rebuildMenu() {
        guard !ProviderListView.dragging else { return }   // the drop rebuilds
        // No separators / divider lines — the sections are seamless.
        menu.removeAllItems()
        addView(titleView())
        addView(gatewayRowView())
        if sourcesExpanded {
            addView(sourceOptionsRow())
        }
        let enabled = enabledGateways()
        if enabled.isEmpty {
            addView(messageView("Enable Hermes or Local above"))
        } else {
            // One block per enabled source, each led by its header — which also
            // carries that source's pet controls (paw + switch + On/Off), so pet
            // config lives right where the source's name + connection show. A source
            // that's still activating (no data yet) shows a spinner in its place.
            for kind in enabled {
                guard let source = sources.first(where: { $0.kind == kind }) else {
                    if activating.contains(kind) || refreshing {
                        addView(loadingRowView(name: sourceName(kind)))
                    }
                    continue
                }
                addView(sourceHeaderView(source))
                if source.failureState == .stale {
                    addView(messageView("Updating… · showing last reading", color: .hermesOrange))
                }
                if source.connected {
                    // Shown providers first, then the hidden ones grouped UNDER
                    // them as short rows (name + eye + colour point only — see
                    // providerView), so hiding a provider tucks it below instead of
                    // leaving a gap in place.
                    let shown = source.providers.filter { providerShownInMenuBar(source.kind, $0.provider) }
                    let hidden = source.providers.filter { !providerShownInMenuBar(source.kind, $0.provider) }
                    var list: [HoverRowView] = []
                    for provider in shown + hidden {
                        let isExpanded = providerShownInMenuBar(source.kind, provider.provider)
                            && expandedProviders.contains(providerKey(source.kind, provider.provider))
                        // Collapsed / hidden providers are one self-contained bordered
                        // row each.
                        if !isExpanded {
                            list.append(providerView(provider, kind: source.kind, connected: source.connected, movable: shown.count > 1))
                            continue
                        }
                        // EXPANDED: render the provider header + its window/detail rows
                        // as ONE menu item inside a single container that draws ONE
                        // enclosing border. Stitching a border across separate menu
                        // items left gaps that read as the border "wrapping"; one
                        // container is a single clean rounded outline.
                        let tint = providerBrandColor(provider)
                        let header = providerView(provider, kind: source.kind, connected: source.connected, movable: shown.count > 1)
                        header.persistent = false      // the container draws the border, not the header
                        header.respondsToHover = false
                        var rows: [NSView] = [header]
                        if provider.windows.isEmpty {
                            rows.append(messageView(provider.message ?? provider.status.replacingOccurrences(of: "_", with: " "), color: .hermesOrange))
                        }
                        for window in displayWindows(provider) {
                            rows.append(windowView(window, provider: provider))
                        }
                        for detail in provider.details where !isExtraUsageDetail(detail) {
                            rows.append(detailView(detail))
                        }
                        let rowsH = rows.reduce(CGFloat(0)) { $0 + $1.frame.height }
                        // A little breathing room at top/bottom of the section.
                        let vPad: CGFloat = 6
                        let totalH = rowsH + vPad * 2
                        // No enclosing border. The expanded state is marked by a
                        // VERTICAL accent line down the left of the section in the
                        // provider's colour. When THIS provider was just clicked open,
                        // it animates: the accent grows downward and the content fades
                        // + slides up a touch — a quick, smooth unfold (not on reopen).
                        let animate = justExpandedProvider == providerKey(source.kind, provider.provider)
                        let container = hoverRow(NSRect(x: 0, y: 0, width: 360, height: totalH), tint: tint, persistent: false)
                        container.respondsToHover = false
                        container.drawsBorder = false
                        container.wantsLayer = true
                        let accent = CALayer()
                        accent.backgroundColor = tint.cgColor
                        accent.cornerRadius = 1.5
                        accent.anchorPoint = CGPoint(x: 0.5, y: 1)   // grow downward from the top
                        accent.frame = CGRect(x: 8, y: 4, width: 3, height: totalH - 8)
                        container.layer?.addSublayer(accent)
                        // Stack the rows top-to-bottom inside the container (NSView is
                        // non-flipped, so the first row sits at the highest y), inset by
                        // the vertical padding.
                        var y = totalH - vPad
                        for v in rows {
                            y -= v.frame.height
                            v.frame = NSRect(x: 0, y: y, width: 360, height: v.frame.height)
                            container.addSubview(v)
                        }
                        if animate {
                            let timing = CAMediaTimingFunction(controlPoints: 0.22, 0.61, 0.36, 1)  // easeOutCubic-ish
                            let grow = CABasicAnimation(keyPath: "transform.scale.y")
                            grow.fromValue = 0
                            grow.toValue = 1
                            grow.duration = 0.26
                            grow.timingFunction = timing
                            accent.add(grow, forKey: "grow")
                            // Content: fade in + slide up ~6px, quickly.
                            container.wantsLayer = true
                            container.layer?.opacity = 1
                            let fade = CABasicAnimation(keyPath: "opacity")
                            fade.fromValue = 0
                            fade.toValue = 1
                            fade.duration = 0.2
                            fade.timingFunction = timing
                            container.layer?.add(fade, forKey: "fade")
                            let slide = CABasicAnimation(keyPath: "transform.translation.y")
                            slide.fromValue = -6
                            slide.toValue = 0
                            slide.duration = 0.26
                            slide.timingFunction = timing
                            container.layer?.add(slide, forKey: "slide")
                        }
                        container.identifier = NSUserInterfaceItemIdentifier(provider.provider)
                        list.append(container)
                    }
                    addView(ProviderListView(rows: list, movable: shown.count) { [weak self] order in
                        self?.reorderProviders(source.kind, order)
                    })
                } else {
                    // Disconnected source: don't list individual providers or any
                    // quota — just prompt to sign in (the header already shows it's
                    // down). Avoids stale/leftover quota reading as if it's live.
                    addView(disconnectedPromptView(source))
                }
            }
        }
        addView(actionBarView())
        // The one-shot expand animation has now been applied — clear it so a later
        // rebuild/reopen doesn't re-animate the already-open section.
        justExpandedProvider = nil
    }

    // Shown in place of a source's block while it's activating (just switched on,
    // fetching its first quotas). Styled like the source's own SECTION HEADER — its
    // name uppercased with a spinner where the connection dot would be, plus a
    // right-aligned "Loading…" — so the loading reads as happening inside that
    // source's section (and the pet stays hidden until it's done).
    private func loadingRowView(name: String) -> NSView {
        let view = menuMaterialView(NSRect(x: 0, y: 0, width: 360, height: 28))
        let spinner = NSProgressIndicator(frame: NSRect(x: 15, y: 8, width: 12, height: 12))
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.usesThreadedAnimation = true   // keeps spinning while the menu tracks
        spinner.startAnimation(nil)
        view.addSubview(spinner)
        view.addSubview(label(name.uppercased(), frame: NSRect(x: 30, y: 8, width: 150, height: 14),
                              font: .systemFont(ofSize: 10, weight: .semibold), color: menuSecondaryColor()))
        view.addSubview(label("Loading…", frame: NSRect(x: 190, y: 8, width: 154, height: 14),
                              font: .systemFont(ofSize: 10.5), color: menuTertiaryColor(), alignment: .right))
        return view
    }

    private func parsedDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }

    private func formattedRelativeDate(_ value: String?) -> String? {
        guard let date = parsedDate(value) else { return nil }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    private func formattedReset(_ value: String?) -> String? {
        guard let date = parsedDate(value) else { return nil }
        // Prefer a precise "4h 51m" countdown over RelativeDateTimeFormatter's coarse
        // "in 4 hr." (which rounds a 4h51m window down to "4 hr" — reading as almost
        // reset when it isn't). Fall back to the relative phrase once it's past.
        let relativeText = preciseCountdown(value).map { "in \($0)" }
            ?? {
                let relative = RelativeDateTimeFormatter()
                relative.unitsStyle = .short
                return relative.localizedString(for: date, relativeTo: Date())
            }()
        return "\(relativeText) · \(date.formatted(date: .abbreviated, time: .shortened))"
    }

    // Per-source Refresh (icon in the source header): re-check that whole source.
    // Its header shows a spinner meanwhile.
    @objc private func refreshSourceAction(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let kind = GatewayKind(rawValue: raw) else { return }
        guard !refreshing, !refreshingKinds.contains(kind) else { return }
        refreshingKinds.insert(kind)
        rebuildMenu()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Self.fetchPayload(kind: kind)
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshingKinds.remove(kind)
                self.activating.remove(kind)
                self.upsertSource(self.sourceQuota(for: kind, result: result))
                self.noteQuotaTransitions()   // catch any provider that just reset
                self.updateStatusItem()
                self.rebuildMenu()
                self.updateActivityPets()
            }
        }
    }

    // Replace (or insert) one source, keeping the Hermes-before-Local order.
    private func sourceQuota(for kind: GatewayKind, result: Result<QuotaPayload, Error>) -> SourceQuota {
        guard gatewayEnabled(kind) else {
            return SourceQuota(kind: kind, providers: [], connected: false, generatedAt: nil, failureState: .unavailable)
        }
        let now = ProcessInfo.processInfo.systemUptime
        var policy = sourcePolicies[kind] ?? SourceFailurePolicy()
        if kind == .hermes { staleExpiryTimer?.invalidate() }
        switch result {
        case .success(let payload):
            policy.succeeded(at: now)
            sourcePolicies[kind] = policy
            let providers = Self.ordered(applyLastGood(payload.providers, kind: kind), by: providerOrder(kind))
            for provider in providers {
                if let family = provider.family, !family.isEmpty {
                    Self.providerFamilies[Self.normalizedProvider(provider.provider)] = Self.normalizedProvider(family)
                }
            }
            lastProvidersByKind[kind.rawValue] = providers.map { ($0.provider, $0.label) }
            UserDefaults.standard.set(providers.map { $0.provider }, forKey: "lastProviderSlugs.\(kind.rawValue)")
            UserDefaults.standard.set(providers.map { $0.label }, forKey: "lastProviderLabels.\(kind.rawValue)")
            return SourceQuota(kind: kind, providers: providers, connected: true, generatedAt: payload.generatedAt)
        case .failure(let error):
            policy.failed(error, isHermes: kind == .hermes, at: now)
            sourcePolicies[kind] = policy
            if policy.state == .stale, let lastSuccess = policy.lastSuccess,
               let previous = sources.first(where: { $0.kind == kind && $0.connected }) {
                let timer = Timer(timeInterval: max(0.001, lastSuccess + SourceFailurePolicy.grace - now), repeats: false) { [weak self] _ in
                    self?.expireStaleSource(kind)
                }
                staleExpiryTimer = timer
                RunLoop.main.add(timer, forMode: .common)
                return SourceQuota(kind: kind, providers: previous.providers, connected: true, generatedAt: previous.generatedAt, failureState: .stale)
            }
            return SourceQuota(kind: kind, providers: disconnectedProviders(for: kind), connected: false, generatedAt: nil, failureState: policy.state)
        }
    }

    // The order the user dragged a source's providers into: its rows and its dots.
    private func providerOrder(_ kind: GatewayKind) -> [String] {
        UserDefaults.standard.stringArray(forKey: "providerOrder.\(kind.rawValue)") ?? []
    }

    // Providers the order doesn't name yet follow the ones it does, as they came.
    static func ordered(_ providers: [QuotaProvider], by order: [String]) -> [QuotaProvider] {
        order.compactMap { slug in providers.first { $0.provider == slug } }
            + providers.filter { !order.contains($0.provider) }
    }

    private func reorderProviders(_ kind: GatewayKind, _ order: [String]) {
        if let index = sources.firstIndex(where: { $0.kind == kind }) {
            UserDefaults.standard.set(order, forKey: "providerOrder.\(kind.rawValue)")
            sources[index].providers = Self.ordered(sources[index].providers, by: order)
            updateStatusItem()
        }
        rebuildMenu()
    }

    private func expireStaleSource(_ kind: GatewayKind) {
        guard var policy = sourcePolicies[kind], policy.state == .stale else { return }
        policy.expire(at: ProcessInfo.processInfo.systemUptime)
        sourcePolicies[kind] = policy
        guard policy.state == .unavailable else { return }
        upsertSource(SourceQuota(kind: kind, providers: disconnectedProviders(for: kind), connected: false, generatedAt: nil, failureState: .unavailable))
        updateStatusItem()
        rebuildMenu()
        updateActivityPets()
    }

    private func upsertSource(_ source: SourceQuota) {
        // Drop a result for a source disabled while its fetch was in flight — it
        // must not re-add that source's dots after the user turned it off.
        guard gatewayEnabled(source.kind) else {
            sources.removeAll { $0.kind == source.kind }
            return
        }
        if let index = sources.firstIndex(where: { $0.kind == source.kind }) {
            sources[index] = source
        } else {
            sources.append(source)
            sources.sort { ($0.kind == .hermes ? 0 : 1) < ($1.kind == .hermes ? 0 : 1) }
        }
    }

    // Cycle ONE source's pet to the next installed one.
    @objc private func cycleSourcePet(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        let pets = PetCatalog.installed()
        guard pets.count > 1 else { return }
        let currentId = PetCatalog.selected(forKey: key)?.id
        let index = pets.firstIndex { $0.id == currentId } ?? -1
        PetCatalog.setSelected(pets[(index + 1) % pets.count].id, forKey: key)
        updateActivityPets()
        rebuildMenu()
    }

    // Activate / deactivate the pet for ONE source.
    @objc private func toggleSourcePet(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        PetCatalog.setPetEnabled(!PetCatalog.petEnabled(forKey: key), forKey: key)
        if key == GatewayKind.hermes.rawValue { pollHermesActivity() }
        updateActivityPets()
        rebuildMenu()
    }

    // Enable / disable a single source. sender.identifier is the kind's rawValue.
    @objc private func toggleGatewayEnabled(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let kind = GatewayKind(rawValue: raw) else { return }
        toggleGateway(kind)
    }

    private func toggleGateway(_ kind: GatewayKind) {
        setGateway(kind, on: !gatewayEnabled(kind))
    }

    private func setGateway(_ kind: GatewayKind, on: Bool) {
        setGatewayEnabled(kind, on)
        applyGatewayChange(kind, on: on)
    }

    private func applyGatewayChange(_ kind: GatewayKind, on nowOn: Bool) {
        if nowOn {
            appliedGateways.insert(kind)
            // Turning a source on kicks off a fetch — mark it activating so the
            // menu shows a spinner for it until the data lands.
            activating.insert(kind)
        } else {
            appliedGateways.remove(kind)
            activating.remove(kind)
            // Disabling a source removes ALL of its providers: drop it from the
            // live list AND its cached copy so nothing linked to it lingers.
            sources.removeAll { $0.kind == kind }
            sourcePolicies[kind] = nil
            if kind == .hermes { staleExpiryTimer?.invalidate() }
            lastProvidersByKind[kind.rawValue] = nil
            UserDefaults.standard.removeObject(forKey: "lastProviderSlugs.\(kind.rawValue)")
            UserDefaults.standard.removeObject(forKey: "lastProviderLabels.\(kind.rawValue)")
        }
        reloadAfterGatewayChange()
    }

    private func reloadAfterGatewayChange() {
        updateStatusItem()
        rebuildMenu()
        refresh()
        updateActivityPets()
        pollHermesActivity()
    }

    // Pull pets that were downloaded on the gateway (remote Desktop installs them
    // there, not on this Mac) into the local pets-cache so they appear in the
    // picker. Uses the same authenticated helper as the quota fetch.
    private func syncPetsFromGateway() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let fm = FileManager.default
            let helper = Self.helperPath("hermes-desktop-quotas")
            guard fm.isExecutableFile(atPath: helper) else { return }
            guard let listData = Self.runHelper(helper, ["/api/plugins/provider-quota/pets"]),
                  let obj = try? JSONSerialization.jsonObject(with: listData) as? [String: Any],
                  let pets = obj["pets"] as? [[String: Any]] else { return }
            let localIds = Set(PetCatalog.installed().map { $0.id })
            var changed = false
            for pet in pets {
                guard let id = pet["id"] as? String, !localIds.contains(id), !PetCatalog.isHidden(id) else { continue }
                let dir = PetCatalog.cacheDir.appendingPathComponent(id)
                let sheet = dir.appendingPathComponent("spritesheet.webp")
                if fm.fileExists(atPath: sheet.path) { continue }
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                _ = Self.runHelper(helper, ["/api/plugins/provider-quota/pets/\(id)/spritesheet", sheet.path])
                guard let data = try? Data(contentsOf: sheet), !data.isEmpty else {
                    try? fm.removeItem(at: dir); continue
                }
                let meta: [String: Any] = [
                    "id": id,
                    "displayName": pet["displayName"] as? String ?? id,
                    "spritesheetPath": "spritesheet.webp",
                ]
                if let md = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted]) {
                    try? md.write(to: dir.appendingPathComponent("pet.json"))
                }
                changed = true
            }
            // Prune cached pets that were deleted on the gateway (we only reach
            // here on a SUCCESSFUL list fetch, so an unreachable gateway never
            // wipes the cache). Local ~/.hermes/pets are left untouched.
            let gatewayIds = Set(pets.compactMap { $0["id"] as? String })
            if let cached = try? fm.contentsOfDirectory(at: PetCatalog.cacheDir, includingPropertiesForKeys: [.isDirectoryKey]) {
                for dir in cached where ((try? dir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false)
                    && !gatewayIds.contains(dir.lastPathComponent) {
                    try? fm.removeItem(at: dir)
                    changed = true
                }
            }
            if changed {
                DispatchQueue.main.async {
                    self?.updateActivityPets()
                    self?.rebuildMenu()
                }
            }
        }
    }

    private static func runHelper(_ path: String, _ args: [String], timeout: TimeInterval? = nil) -> Data? {
        try? executeHelper(path, args, timeout: timeout ?? (args.contains("--activity") ? 8 : 20))
    }

    private static func executeHelper(_ path: String, _ args: [String], timeout: TimeInterval = 20) throws -> Data {
        final class Reader {
            let pipe = Pipe()
            let queue = DispatchQueue(label: "ProviderQuotaMenuBar.helper-output")
            var source: DispatchSourceRead!
            var data = Data()
            var ended = false

            init() {
                let handle = pipe.fileHandleForReading
                let fd = handle.fileDescriptor
                _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
                source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                source.setEventHandler { [weak self] in self?.drain() }
                source.setCancelHandler { handle.closeFile() }
                source.resume()
            }

            func drain() {
                guard !ended else { return }
                var buffer = [UInt8](repeating: 0, count: 65536)
                for _ in 0..<16 {
                    let count = read(pipe.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
                    if count > 0 {
                        data.append(contentsOf: buffer.prefix(count))
                    } else if count < 0 && errno == EINTR {
                        continue
                    } else {
                        if count == 0 { ended = true; source.cancel() }
                        break
                    }
                }
            }

            func close() {
                queue.sync {
                    ended = true
                    source.cancel()
                    pipe.fileHandleForWriting.closeFile()
                }
            }
        }

        let process = Process()
        let output = Reader()
        let errors = Reader()
        defer {
            output.close()
            errors.close()
        }
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-lc", "exec \"$0\" \"$@\"", path] + args
        process.environment = helperEnvironment()
        process.standardOutput = output.pipe
        process.standardError = errors.pipe
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        let timedOut = done.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            process.terminate()
            if done.wait(timeout: .now() + .milliseconds(200)) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
        if timedOut {
            throw NSError(domain: "ProviderQuotaMenuBar", code: Int(ETIMEDOUT), userInfo: [NSLocalizedDescriptionKey: "\(URL(fileURLWithPath: path).lastPathComponent) timed out"])
        }
        let outputData = output.queue.sync { output.drain(); return output.data }
        let errorData = errors.queue.sync { errors.drain(); return errors.data }
        if process.terminationStatus != 0 {
            let message = String(data: errorData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Helper request failed"
            throw NSError(domain: "ProviderQuotaMenuBar", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: message])
        }
        return outputData
    }

    struct Location {
        let key: String
        let label: String
        let environmentVariable: String
        let isFile: Bool
        let help: String
        let slug: String?
    }

    static let locations: [Location] = [
        Location(key: "hermes", label: "Hermes", environmentVariable: "PROVIDER_QUOTAS_HERMES_HOME", isFile: false,
                 help: "Hermes home: Hermes Desktop's gateway connection and sign-in, and pets.", slug: nil),
        Location(key: "claude", label: "Claude", environmentVariable: "PROVIDER_QUOTAS_CLAUDE_HOME", isFile: false,
                 help: "Claude Code folder: its login, sessions and plan.", slug: "anthropic"),
        Location(key: "codex", label: "Codex", environmentVariable: "PROVIDER_QUOTAS_CODEX_HOME", isFile: false,
                 help: "Codex home: auth.json and sessions.", slug: "openai-codex"),
        Location(key: "opencode", label: "opencode", environmentVariable: "PROVIDER_QUOTAS_OPENCODE_HOME", isFile: false,
                 help: "opencode data folder: auth.json and sessions.", slug: "opencode"),
        Location(key: "antigravity", label: "Antigravity", environmentVariable: "PROVIDER_QUOTAS_ANTIGRAVITY_HOME", isFile: false,
                 help: "Antigravity CLI folder: its sign-in token.", slug: "antigravity"),
        Location(key: "openrouter", label: "OpenRouter", environmentVariable: "PROVIDER_QUOTAS_OPENROUTER_ENV", isFile: true,
                 help: "A file with OPENROUTER_API_KEY=… (by default the Hermes home's .env).", slug: "openrouter"),
    ]

    static let settingsChangedNotification = "io.github.gabrielahn.provider-quotas.settings"

    static func locationSettingKey(_ key: String) -> String {
        "location.\(key)"
    }

    static func location(_ key: String) -> (url: URL, origin: String, custom: Bool) {
        resolveLocation(key, setting: { UserDefaults.standard.string(forKey: "location.\($0)") },
                        environment: ProcessInfo.processInfo.environment, home: URL(fileURLWithPath: NSHomeDirectory()))
    }

    static func resolveLocation(_ key: String, setting: (String) -> String?, environment: [String: String],
                                home: URL) -> (url: URL, origin: String, custom: Bool) {
        func path(_ value: String?) -> URL? {
            let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath).standardizedFileURL
        }
        func hermesRoot(_ url: URL) -> URL {
            let parent = url.deletingLastPathComponent()
            return parent.lastPathComponent.lowercased() == "profiles" ? parent.deletingLastPathComponent() : url
        }
        if let url = path(setting(key)) {
            return (key == "hermes" ? hermesRoot(url) : url, "custom", true)
        }
        switch key {
        case "hermes":
            return path(environment["HERMES_HOME"]).map { (hermesRoot($0), "HERMES_HOME", false) }
                ?? (home.appendingPathComponent(".hermes"), "default", false)
        case "claude":
            return path(environment["CLAUDE_CONFIG_DIR"]).map { ($0, "CLAUDE_CONFIG_DIR", false) }
                ?? (home.appendingPathComponent(".claude"), "default", false)
        case "codex":
            return path(environment["CODEX_HOME"]).map { ($0, "CODEX_HOME", false) }
                ?? (home.appendingPathComponent(".codex"), "default", false)
        case "opencode":
            return path(environment["XDG_DATA_HOME"]).map { ($0.appendingPathComponent("opencode"), "XDG_DATA_HOME", false) }
                ?? (home.appendingPathComponent(".local/share/opencode"), "default", false)
        case "antigravity":
            return (home.appendingPathComponent(".gemini/antigravity-cli"), "default", false)
        default:
            let hermes = resolveLocation("hermes", setting: setting, environment: environment, home: home)
            return (hermes.url.appendingPathComponent(".env"), "Hermes home", false)
        }
    }

    static func helperEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        for entry in locations {
            let resolved = location(entry.key)
            if resolved.custom || entry.key == "hermes" {
                environment[entry.environmentVariable] = resolved.url.path
            } else {
                environment.removeValue(forKey: entry.environmentVariable)
            }
        }
        return environment
    }

    // Rebuild the floating pets: ONE pet per enabled source (Hermes / Local) whose
    // pet is switched on, each carrying that source's own chosen art. A source's
    // pet becomes ACTIVE (per session) when the source is being used, sits idle
    // otherwise, or shows a "not working" state when the source is down. With no
    // source pet on, the panel hides. Polled on a short timer plus on every
    // refresh / toggle.
    private func updateActivityPets() {
        // Local usage needs a `ps`/transcript scan (blocking) — do it off-main and
        // render on main. Hermes usage comes from a cached gateway-status poll (see
        // pollHermesActivity), so there's no network call in this hot path.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let local = Self.fetchLocalActivity()
            DispatchQueue.main.async {
                guard let self else { return }
                self.lastLocalSessions = local
                self.activityPanel.show(self.buildSourcePetTiles(localSessions: local))
                self.refreshStatusDotsIfActiveChanged()
            }
        }
    }

    // Redraw the menu-bar dots only when the set of actively-running providers
    // changes, so their session glow stays live (~1s) without a needless redraw
    // every tick.
    private var lastActiveProviders: [String] = []
    private func refreshStatusDotsIfActiveChanged() {
        let active = sources.flatMap { source in
            source.providers.filter { providerActive(source.kind, $0.provider) }
                .map { providerKey(source.kind, $0.provider) }
        }
        if active != lastActiveProviders {
            lastActiveProviders = active
            updateStatusItem()
        }
    }

    private func buildSourcePetTiles(localSessions: [LocalSession]) -> [PetTile] {
        let petSources = enabledGateways().filter { PetCatalog.petEnabled(forKey: $0.rawValue) }
        if petSources.isEmpty { return [] }

        // ONE pet per source. It shows a dot ONLY for each session that's actively
        // RUNNING, in that session's provider colour. When a session finishes its
        // dot simply disappears — no lingering checkmark — and when nothing is
        // running there are no dots at all.
        var tiles: [PetTile] = []
        for kind in petSources {
            let pet = PetCatalog.selected(forKey: kind.rawValue)
            // While a source is still ACTIVATING (just switched on, fetching its
            // first data) show NO pet at all — not even the error pet. The pet only
            // appears once loading is DONE: the idle/working pet if it connected, or
            // the error pet if it came back disconnected (e.g. Hermes Desktop not
            // signed in).
            if activating.contains(kind) { continue }
            let connected = sources.first { $0.kind == kind }?.connected ?? false
            if !connected {
                tiles.append(PetTile(instance: Self.needsLoginPlaceholder(gateway: sourceName(kind), title: sources.first { $0.kind == kind }?.failureState == .unavailable ? "Gateway unavailable — retrying" : "Sign in"), pet: pet, sourceKey: kind.rawValue))
                continue
            }

            // Providers the user hid via the eye toggle, and providers that are OUT
            // OF QUOTA, must not light a running dot — an exhausted provider has no
            // live session worth a point.
            let rows = sources.first { $0.kind == kind }?.providers ?? []
            func lights(_ provider: QuotaProvider) -> Bool {
                providerShownInMenuBar(kind, provider.provider) && !providerIsExhausted(provider)
            }

            var marks: [SessionMark]
            let title: String
            let working: Bool
            if kind == .hermes {
                // One point per session, in the colour of the provider it runs on.
                // Running sessions light a busy dot; sessions waiting for you get a dim
                // dot with an attention badge — an input badge or a permission (lock)
                // badge (see drawPet) — and ALWAYS show, even for a hidden or
                // out-of-quota provider, so you never miss a prompt.
                marks = hermesSessions.compactMap { session in
                    let linked = Self.linkedProviders(session, in: rows)
                    guard let provider = linked.first(where: lights) ?? (session.state == .running ? nil : linked.first)
                    else { return nil }
                    return SessionMark(hex: Self.providerHex(provider.provider), busy: session.state == .running,
                                       needsInput: session.state == .needsInput,
                                       needsPermission: session.state == .needsPermission)
                }
                let running = marks.filter(\.busy).count
                title = "\(running) agent\(running == 1 ? "" : "s") running"
                working = running > 0
            } else {
                // Local has no gateway to report a waiting-for-input state, so its
                // sessions are running (busy) or nothing.
                let unlit = Set(rows.filter { !lights($0) }.map { Self.providerHex($0.provider) })
                marks = localSessions.filter { $0.busy && !unlit.contains($0.hex) }
                    .map { SessionMark(hex: $0.hex, busy: true) }
                title = "\(marks.count) session\(marks.count == 1 ? "" : "s")"
                working = !marks.isEmpty
            }

            // In the order the providers are listed, so each colour keeps its place in the
            // row while sessions come and go.
            let colours = rows.map { Self.providerHex($0.provider) }
            func place(_ mark: SessionMark) -> (Int, String, Int) {
                (colours.firstIndex(of: mark.hex) ?? colours.count, mark.hex, mark.busy ? 0 : mark.needsInput ? 1 : 2)
            }
            marks.sort { place($0) < place($1) }

            // A session waiting for you (input OR permission) makes the pet WAVE for
            // attention (the non-error "waiting" animation), taking priority over the
            // plain working/idle state. Otherwise it moves while working and sits idle.
            let needsPermission = marks.contains { $0.needsPermission }
            let needsAttention = needsPermission || marks.contains { $0.needsInput }
            let recovered = recoveredProviderLabels(kind)
            let display: ProviderActivityInstance
            if needsAttention {
                let waiting = marks.filter { $0.needsInput || $0.needsPermission }
                let n = waiting.count
                let what = !needsPermission ? "your input" : waiting.allSatisfy(\.needsPermission) ? "your permission" : "you"
                display = Self.waitingSourceInstance(name: sourceName(kind),
                    title: "\(n) session\(n == 1 ? "" : "s") need\(n == 1 ? "s" : "") \(what)")
            } else if !recovered.isEmpty {
                // A provider just reset — WAVE to celebrate that quota's back.
                let names = recovered.joined(separator: ", ")
                display = Self.celebrateSourceInstance(name: sourceName(kind),
                    title: "\(names) quota back")
            } else if working {
                display = Self.workingSourceInstance(name: sourceName(kind), title: title)
            } else {
                display = Self.idleSourceInstance(name: sourceName(kind))
            }
            tiles.append(PetTile(instance: display, pet: pet, sessionCount: max(marks.count, 1), sessions: marks, sourceKey: kind.rawValue))
        }
        return tiles
    }

    // The connected gateway's live sessions. The helper decides what counts as live
    // (see desktop-quotas.sh --activity); works for a REMOTE gateway, where sessions
    // run server-side.
    private static func fetchGatewaySessions() -> [GatewaySession] {
        let helper = helperPath("hermes-desktop-quotas")
        guard FileManager.default.isExecutableFile(atPath: helper),
              let data = runHelper(helper, ["--activity"]),
              let summary = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessions = summary["sessions"] as? [[String: Any]] else { return [] }
        return sessions.map { session in
            GatewaySession(provider: session["provider"] as? String ?? "",
                           vendor: (session["providers"] as? [String])?.first ?? "",
                           state: session["needs_permission"] as? Bool == true ? .needsPermission
                               : session["needs_input"] as? Bool == true ? .needsInput : .running)
        }
    }

    // Poll the gateway for Hermes activity and cache it; refresh the pets when it
    // changes. Called on a network timer, separate from the 1s local scan. The
    // in-flight guard keeps a slow round-trip (it makes several remote calls) from
    // piling up behind the 2s timer.
    private func pollHermesActivity() {
        // Runs with the pet off too: the provider dots glow from the same sessions.
        guard gatewayEnabled(.hermes) else {
            if !hermesSessions.isEmpty { hermesSessions = []; updateActivityPets() }
            return
        }
        guard !hermesPollInFlight else { return }
        hermesPollInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var sessions = Self.fetchGatewaySessions()
            DispatchQueue.main.async {
                guard let self else { return }
                self.hermesPollInFlight = false
                // Short bot/helper turns live only a few seconds — with a 2s poll
                // timer plus a multi-request helper round-trip, a dot that clears
                // the instant the turn ends is on screen for a single tick and
                // reads as "never showed". HOLD the last-seen running dots for a
                // short, bounded grace period after they disappear, so brief turns
                // register while long-finished ones still clear automatically.
                if sessions.contains(where: { $0.state == .running }) {
                    self.hermesDotHoldUntil = Date().addingTimeInterval(Self.hermesDotHoldSeconds)
                } else if let until = self.hermesDotHoldUntil, Date() < until {
                    sessions += self.hermesSessions.filter { $0.state == .running }
                }
                if sessions != self.hermesSessions {
                    self.hermesSessions = sessions
                    self.updateActivityPets()
                }
            }
        }
    }

    // Grace period that keeps the Hermes pet's last-seen session dots lit after a
    // turn ends — smooths a single empty poll tick. Kept SMALL; a big hold was the
    // "pet keeps going after the turn ends" lag.
    private static let hermesDotHoldSeconds: TimeInterval = 2
    private var hermesDotHoldUntil: Date?

    private static func workingSourceInstance(name: String, title: String) -> ProviderActivityInstance {
        ProviderActivityInstance(
            completedAt: nil, key: "\(name):working", model: "", profile: name,
            provider: "source", providerColor: "#0053fd", providerLabel: "",
            sessionId: "", startedAt: Date().timeIntervalSince1970,
            status: "working", title: title)
    }

    // A source with a session WAITING FOR YOUR INPUT: the non-error "waiting"
    // animation (drawNukey row 6 — a wave for attention) + orange halo, distinct
    // from the red "failed" error state. Not an error, just "come look at me".
    private static func waitingSourceInstance(name: String, title: String) -> ProviderActivityInstance {
        ProviderActivityInstance(
            completedAt: nil, key: "\(name):waiting", model: "", profile: name,
            provider: "source", providerColor: "#db704b", providerLabel: "",
            sessionId: "", startedAt: Date().timeIntervalSince1970,
            status: "waiting", title: title)
    }

    // A source whose provider just got its quota back (window reset): a happy WAVE
    // (drawNukey row 3) with a GREEN halo — "you're good to go again" — distinct
    // from the orange input-wait wave and the red failed state.
    private static func celebrateSourceInstance(name: String, title: String) -> ProviderActivityInstance {
        ProviderActivityInstance(
            completedAt: nil, key: "\(name):recovered", model: "", profile: name,
            provider: "source", providerColor: "#43c46b", providerLabel: "",
            sessionId: "", startedAt: Date().timeIntervalSince1970,
            status: "recovered", title: title)
    }

    // Seconds since a session's log was last written before we treat it as idle.
    private static let localBusyWindow = 20.0     // log written this recently ⇒ actively processing
    private static let localPresentWindow = 180.0 // …this recently ⇒ session still open (idle)
    // Codex flushes its rollout in BURSTS — during model reasoning it can go
    // ~20–30s between writes — so a 20s window would blink the dot off mid-turn.
    // A wider window keeps a working Codex session lit through those gaps and
    // clears it a bit after the session truly goes quiet. (Claude streams its
    // transcript continuously, so it keeps the tighter localBusyWindow.)
    private static let codexBusyWindow = 90.0
    // opencode (OpenRouter) writes its SQLite store in bursts too: during model
    // reasoning it can go a minute+ between writes — measured gaps up to ~90s
    // mid-turn — so the 20s window blinked the dot off through every reasoning
    // pause (the "OpenRouter session shows no dot in the pet" report). A wider
    // window keeps a working opencode/OpenRouter session lit through those gaps
    // and clears it a bit after the turn truly ends.
    private static let opencodeBusyWindow = 120.0

    struct LocalSession { let key: String; let hex: String; let busy: Bool; let order: Int }

    // Local sessions currently RUNNING, across providers — a Claude Code session
    // (its `claude` process is alive), a Codex session (its rollout was written
    // recently), or an opencode session (its DB row was touched recently).
    // `busy` = actively processing right now (its log is fresh within
    // that tool's write cadence — see localBusyWindow / codexBusyWindow);
    // otherwise it's running-but-idle. Grouped Claude, then Codex, then opencode.
    private static func fetchLocalActivity() -> [LocalSession] {
        let now = Date()
        return (claudeSessions(now: now) + codexSessions(now: now) + opencodeSessions(now: now)).sorted { $0.order < $1.order }
    }

    // Assistant `stop_reason` values that mean the turn is OVER (not waiting on a
    // tool). When the last message event is one of these, the session is idle.
    private static let claudeTerminalStops: Set<String> = ["end_turn", "stop_sequence", "max_tokens"]

    // Is a Claude session actively working, read from its transcript's tail so the
    // dot clears the instant a turn ends — no window/lag. The last message event
    // tells us the exact state: a `user` line means a prompt or tool-result is
    // awaiting a response (working); an `assistant` line with a terminal
    // stop_reason means the turn finished (idle); anything else (a `tool_use`
    // stop, or a still-forming message) means working. Meta lines (title, mode,
    // pr-link, …) are skipped. Returns nil if the tail can't be decided, so the
    // caller can fall back to file freshness.
    private static func claudeTurnActive(_ url: URL) -> Bool? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let tail: UInt64 = 512 * 1024
        let start = size > tail ? size - tail : 0
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.readToEnd(), !data.isEmpty else { return nil }
        var lines = String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        if start > 0, !lines.isEmpty { lines.removeFirst() }   // drop the partial first line
        for line in lines.reversed() {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            if type == "user" { return true }          // prompt / tool-result → a reply is due
            if type == "assistant" {
                let stop = (obj["message"] as? [String: Any])?["stop_reason"] as? String
                if let stop, claudeTerminalStops.contains(stop) { return false }   // turn finished
                return true                              // tool_use pending or mid-generation
            }
            // system / summary / meta line → keep scanning backward
        }
        return nil
    }

    // Every live `claude` process = a present session; busy reflects its
    // transcript's exact turn state (see claudeTurnActive), falling back to file
    // freshness. The session id comes from the command line when present
    // (--session-id/--resume); a headless launch that carries neither — e.g.
    // Hermes Desktop runs `claude --output-format stream-json` — is resolved by
    // the transcript the live process holds OPEN (lsof), so those sessions light
    // the pet too instead of being invisible.
    private static func claudeSessions(now: Date) -> [LocalSession] {
        // pid + command per process, so we can both read session flags and lsof the
        // pids that carry none.
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["-axo", "pid=,command="]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return [] }

        let nonSession: Set<String> = ["login", "logout", "mcp", "config", "doctor",
                                       "update", "upgrade", "install", "migrate-installer",
                                       "--version", "-v", "--help", "-h"]
        let projects = location("claude").url.appendingPathComponent("projects")
        let dirs = (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? []
        // id -> its transcript (nil until resolved). Deduped by id so the same
        // session found via a flag AND via lsof isn't counted twice.
        var transcriptByID: [String: URL] = [:]
        var flagIDs = Set<String>()
        var headlessPIDs: [Int32] = []
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let sp = line.firstIndex(of: " ") else { continue }
            let pid = Int32(line[..<sp]) ?? -1
            let command = line[line.index(after: sp)...]
            let tokens = command.split(separator: " ").map(String.init)
            guard let first = tokens.first,
                  (first as NSString).lastPathComponent == "claude" else { continue }
            if tokens.count > 1, nonSession.contains(tokens[1]) { continue }
            if let id = flagValue("--session-id", in: tokens) ?? flagValue("--resume", in: tokens) {
                flagIDs.insert(id)
            } else if pid > 0 {
                headlessPIDs.append(pid)
            }
        }
        // Flag-id sessions: locate their transcript by filename (existing behaviour).
        for id in flagIDs {
            for dir in dirs {
                let candidate = dir.appendingPathComponent("\(id).jsonl")
                if FileManager.default.fileExists(atPath: candidate.path) {
                    transcriptByID[id] = candidate
                    break
                }
            }
        }
        // Headless sessions: the id is the transcript the process holds open.
        for url in openClaudeTranscripts(pids: headlessPIDs, projects: projects) {
            let id = url.deletingPathExtension().lastPathComponent
            if transcriptByID[id] == nil { transcriptByID[id] = url }
        }
        // Include flag ids that resolved to no transcript too (a just-started session).
        let ids = Set(transcriptByID.keys).union(flagIDs)
        guard !ids.isEmpty else { return [] }

        let hex = providerHex("anthropic")
        return ids.map { id in
            let transcript = transcriptByID[id]
            var age = Double.greatestFiniteMagnitude
            if let transcript,
               let modified = (try? FileManager.default.attributesOfItem(atPath: transcript.path))?[.modificationDate] as? Date {
                age = now.timeIntervalSince(modified)
            }
            // Prefer the exact turn state (no lag); fall back to freshness only if
            // the transcript tail can't be parsed.
            let busy = transcript.flatMap { claudeTurnActive($0) } ?? (age < localBusyWindow)
            return LocalSession(key: "local:claude:\(id)", hex: hex, busy: busy, order: 0)
        }
    }

    // Transcripts (<Claude folder>/projects/**/<id>.jsonl) currently held OPEN by the
    // given pids — one lsof call resolves a headless `claude` session's id without
    // a command-line flag. Empty pids → no call.
    private static func openClaudeTranscripts(pids: [Int32], projects: URL) -> [URL] {
        guard !pids.isEmpty else { return [] }
        let prefixes = Set([projects.path, projects.resolvingSymlinksInPath().path].map { $0 + "/" })
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = ["-nP", "-Fn", "-p", pids.map(String.init).joined(separator: ",")]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        var urls: [URL] = []
        var seen = Set<String>()
        for line in text.split(separator: "\n") where line.hasPrefix("n") {
            let path = String(line.dropFirst())
            guard prefixes.contains(where: { path.hasPrefix($0) }), path.hasSuffix(".jsonl") else { continue }
            if seen.insert(path).inserted { urls.append(URL(fileURLWithPath: path)) }
        }
        return urls
    }

    // Codex has no per-session process to watch, so use its rollout freshness:
    // present if written within the present window, busy if within the codex busy
    // one. Rollouts are foldered by the session's START date, so a session that
    // began days ago but is still being written today lives in an OLDER day's
    // folder — scan the last several days, not just today/yesterday, or a
    // long-running session goes invisible.
    private static func codexSessions(now: Date) -> [LocalSession] {
        let base = location("codex").url.appendingPathComponent("sessions")
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy/MM/dd"
        let hex = providerHex("openai-codex")
        var out: [LocalSession] = []
        var seen = Set<String>()
        for day in 0...6 {   // today + the previous 6 days (start-date foldering)
            let dir = base.appendingPathComponent(formatter.string(from: now.addingTimeInterval(Double(-day) * 86_400)))
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for file in files where file.lastPathComponent.hasPrefix("rollout-") && file.pathExtension == "jsonl" {
                guard let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { continue }
                let age = now.timeIntervalSince(modified)
                guard age < localPresentWindow else { continue }
                let key = "local:codex:\(file.lastPathComponent)"
                guard seen.insert(key).inserted else { continue }
                out.append(LocalSession(key: key, hex: hex, busy: age < codexBusyWindow, order: 1))
            }
        }
        return out
    }

    private static func flagValue(_ flag: String, in tokens: [String]) -> String? {
        // "--flag value"
        if let index = tokens.firstIndex(of: flag), index + 1 < tokens.count {
            return tokens[index + 1]
        }
        // "--flag=value" — how headless launches pass the id (Hermes Desktop runs
        // `claude … --resume=<id>` / `--session-id=<id>`), which the space form missed.
        let prefix = flag + "="
        if let token = tokens.first(where: { $0.hasPrefix(prefix) }) {
            let value = String(token.dropFirst(prefix.count))
            return value.isEmpty ? nil : value
        }
        return nil
    }

    // opencode has no long-lived per-session process to watch, so read its local
    // store (system SQLite — opencode.db) directly: a session is running while its
    // row's time_updated is fresh, and BUSY (mid-turn) while parts/messages are
    // still streaming in — opencode persists every stream/tool event, so during a
    // turn the newest write is seconds old (sub-4s observed), well inside
    // localBusyWindow; the dot clears promptly once the turn ends. time_updated is
    // epoch MILLISECONDS. Top-level sessions only (parent_id IS NULL) so subagent
    // runs don't multiply dots. Fail-open everywhere: an absent store, a busy
    // writer lock, or an unreadable WAL simply yields no dots for this tick.
    private static func opencodeSessions(now: Date) -> [LocalSession] {
        let path = location("opencode").url.appendingPathComponent("opencode.db").path
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, db != nil else {
            sqlite3_close(db)
            return []
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        let sql = "SELECT id, time_updated FROM session WHERE parent_id IS NULL " +
                  "ORDER BY time_updated DESC LIMIT 10"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        let hex = providerHex("opencode")
        var out: [LocalSession] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let cId = sqlite3_column_text(stmt, 0) else { continue }
            let id = String(cString: cId)
            let updated = sqlite3_column_double(stmt, 1) / 1000.0
            let age = now.timeIntervalSince1970 - updated
            // Rows come newest-first; anything older than the present window
            // (and everything after it) is a long-closed session.
            guard age >= 0, age < localPresentWindow else { break }
            out.append(LocalSession(
                key: "local:opencode:\(id)", hex: hex,
                busy: age < opencodeBusyWindow, order: 2))
        }
        return out
    }

    // A "not working" pet: the error/struggling animation + red halo + "!" badge
    // (drawPet/drawNukey render status "failed" that way), signalling the source
    // is disconnected and needs a sign-in.
    private static func needsLoginPlaceholder(gateway: String, title: String) -> ProviderActivityInstance {
        ProviderActivityInstance(
            completedAt: nil,
            key: "needs-login",
            model: "",
            profile: gateway,
            provider: "provider",
            providerColor: "#cf2d56",
            providerLabel: "",
            sessionId: "",
            startedAt: Date().timeIntervalSince1970,
            status: "failed",
            title: title
        )
    }

    // A connected-but-idle source pet: calm idle animation, no badge.
    private static func idleSourceInstance(name: String) -> ProviderActivityInstance {
        ProviderActivityInstance(
            completedAt: nil,
            key: "\(name):idle",
            model: "",
            profile: name,
            provider: "source",
            providerColor: "#8e8e93",
            providerLabel: name,
            sessionId: "",
            startedAt: Date().timeIntervalSince1970,
            status: "sleeping",
            title: "Not in use"
        )
    }

    private func refreshDesktopStatus() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let desktop = Self.fetchDesktopStatus()
            DispatchQueue.main.async {
                guard let self else { return }
                self.desktopStatus = desktop
                self.updateStatusItem()
                self.rebuildMenu()
            }
        }
    }

    @objc private func toggleProviderExpanded(_ sender: NSButton) {
        guard let provider = sender.identifier?.rawValue else { return }
        if expandedProviders.contains(provider) {
            expandedProviders.remove(provider)
            justExpandedProvider = nil
        } else {
            expandedProviders.insert(provider)
            justExpandedProvider = provider   // animate only this one, only now
        }
        rebuildMenu()
    }

    private func refresh() {
        guard !refreshing, refreshingKinds.isEmpty else { return }
        refreshing = true
        let kinds = enabledGateways()   // fetch EVERY enabled source
        // A source with no data yet is LOADING — mark it activating so its pet stays
        // hidden (and its section shows a loading row) until data lands, instead of
        // flashing the "error" pet during the first fetch. Sources that already have
        // data keep their pet through a periodic refresh.
        for kind in kinds where !sources.contains(where: { $0.kind == kind }) {
            activating.insert(kind)
        }
        updateStatusItem()
        rebuildMenu()
        updateActivityPets()   // reflect the hidden pet immediately
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let desktop = Self.fetchDesktopStatus()
            let results: [(kind: GatewayKind, result: Result<QuotaPayload, Error>)] =
                kinds.map { ($0, Self.fetchPayload(kind: $0)) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshing = false
                self.desktopStatus = desktop
                var built: [SourceQuota] = []
                for (kind, result) in results {
                    built.append(self.sourceQuota(for: kind, result: result))
                }
                // Keep only sources still enabled at completion — a source disabled
                // while this fetch was in flight must not reappear (the toggle-off lag).
                self.sources = built.filter { self.gatewayEnabled($0.kind) }
                self.noteQuotaTransitions()   // catch any provider that just reset
                self.activating.removeAll()   // data landed → clear the spinners
                self.updateStatusItem()
                self.rebuildMenu()
                self.updateActivityPets()
                if self.settingsWindow?.window?.isVisible == true {
                    self.settingsWindow?.reload()
                }
            }
        }
    }

    // Fetch from the user's active source only — no cross-fallback. Hermes goes
    // through the Desktop gateway session; Local reads the providers directly from
    // this Mac's credentials. If that source is unavailable we return a failure so
    // the app shows the pet + a sign-in prompt rather than
    // substituting the other gateway's providers.
    private static func fetchPayload(kind: GatewayKind) -> Result<QuotaPayload, Error> {
        let helper = kind == .local ? "hermes-local-quotas" : "hermes-desktop-quotas"
        let result = runHelper(helper)
        if case .success(let payload) = result, payload.providers.isEmpty {
            let msg = kind == .local ? "Sign in to your local providers to see quotas" : "Sign in to Hermes to see quotas"
            return .failure(NSError(domain: "ProviderQuotaMenuBar", code: 1, userInfo: [NSLocalizedDescriptionKey: msg]))
        }
        return result
    }

    // Locate a helper across the places the installers put it: ~/.local/bin
    // (install-menubar.sh) and Homebrew's bin (brew install). First existing +
    // executable wins; falls back to ~/.local/bin.
    static func helperPath(_ name: String) -> String {
        let fm = FileManager.default
        let fallback = fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/\(name)").path
        var candidates = [fallback, "/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)"]
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            candidates += path.split(separator: ":").map { "\($0)/\(name)" }
        }
        return candidates.first { fm.isExecutableFile(atPath: $0) } ?? fallback
    }

    private static func runHelper(_ name: String) -> Result<QuotaPayload, Error> {
        let helper = helperPath(name)
        guard FileManager.default.isExecutableFile(atPath: helper) else {
            return .failure(NSError(domain: "ProviderQuotaMenuBar", code: 127, userInfo: [NSLocalizedDescriptionKey: "\(name) is not installed"]))
        }
        do {
            let data = try executeHelper(helper, [])
            return .success(try JSONDecoder().decode(QuotaPayload.self, from: data))
        } catch {
            return .failure(error)
        }
    }

    private static func fetchDesktopStatus() -> DesktopStatus {
        let running = NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == "com.nousresearch.hermes" || $0.executableURL?.lastPathComponent == "Hermes"
        }
        let support = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Hermes")
        let storageURL = support.appendingPathComponent("Local Storage/leveldb")
        let values = readDesktopStorage(at: storageURL)
        let profile = values["hermes-desktop-active-profile-v1"]
        let provider = values["hermes.desktop.composer.provider"]
        let model = values["hermes.desktop.composer.model"]
        let store = location("hermes").url
        let registry = store.appendingPathComponent("gateway-connections.json")
        let tokenStore = FileManager.default.fileExists(atPath: registry.path) ? store : nil

        // Adopt the gateway the Hermes source reads, from the Desktop's own config —
        // a configured remote connection in the v2 connections.json (the one it is
        // on, then its primary, then any) wins over "This device"; only a registry
        // with no gateway reads the local backend; the legacy connection.json is the
        // last fallback — exactly like the quota helper.
        if let data = try? Data(contentsOf: tokenStore == nil ? support.appendingPathComponent("connections.json") : registry),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let active = gatewayConnection(in: root) {
            if (active["kind"] as? String) == "local" {
                return DesktopStatus(running: running, mode: "local", authMode: "local", remoteURL: nil, signedIn: true, reachable: running, profile: profile, provider: provider, model: model)
            }
            let remoteURL = active["url"] as? String
            let authMode = (active["authMode"] as? String) ?? "oauth"
            let signedIn = remoteURL.map { nativeOAuthSession(for: $0, support: support, store: tokenStore) != nil } ?? false
            let reachable = remoteURL.map { gatewayIsReachable($0) } ?? false
            return DesktopStatus(running: running, mode: "remote", authMode: authMode, remoteURL: remoteURL, signedIn: signedIn, reachable: reachable, profile: profile, provider: provider, model: model)
        }

        // Legacy connection.json fallback.
        let connectionURL = support.appendingPathComponent("connection.json")
        guard let data = try? Data(contentsOf: connectionURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return DesktopStatus(running: running, mode: "unknown", authMode: "unknown", remoteURL: nil, signedIn: false, reachable: false, profile: profile, provider: provider, model: model)
        }
        let globalMode = root["mode"] as? String ?? "local"
        let profiles = root["profiles"] as? [String: Any]
        let scoped = profile.flatMap { profiles?[$0] as? [String: Any] }
        let block = scoped ?? (root["remote"] as? [String: Any] ?? [:])
        let mode = scoped?["mode"] as? String ?? globalMode
        if mode == "local" {
            return DesktopStatus(running: running, mode: mode, authMode: "local", remoteURL: nil, signedIn: true, reachable: running, profile: profile, provider: provider, model: model)
        }
        let remoteURL = block["url"] as? String
        let authMode = block["authMode"] as? String ?? "token"
        let signedIn: Bool
        if mode == "ssh" {
            signedIn = block["host"] as? String != nil
        } else if authMode == "oauth" {
            signedIn = remoteURL.map { nativeOAuthSession(for: $0, support: support, store: tokenStore) != nil } ?? false
        } else {
            let token = block["token"] as? [String: Any]
            signedIn = !(token?["value"] as? String ?? "").isEmpty
        }
        let reachable = remoteURL.map { gatewayIsReachable($0) } ?? (mode == "ssh" && signedIn)
        return DesktopStatus(running: running, mode: mode, authMode: authMode, remoteURL: remoteURL, signedIn: signedIn, reachable: reachable, profile: profile, provider: provider, model: model)
    }

    static func gatewayConnection(in root: [String: Any]) -> [String: Any]? {
        guard let list = root["connections"] as? [[String: Any]], !list.isEmpty else { return nil }
        func entry(_ key: String) -> [String: Any]? {
            guard let id = root[key] as? String else { return nil }
            return list.first { ($0["id"] as? String) == id }
        }
        let ordered = [entry("lastUsed"), entry("primary")].compactMap { $0 } + list
        return ordered.first { ($0["kind"] as? String) != "local" && !(($0["url"] as? String) ?? "").isEmpty } ?? ordered[0]
    }

    private static func readDesktopStorage(at directory: URL) -> [String: String] {
        let keys = ["hermes-desktop-active-profile-v1", "hermes.desktop.composer.provider", "hermes.desktop.composer.model"]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else { return [:] }
        let candidates = files.filter { ["log", "ldb"].contains($0.pathExtension) }.sorted {
            let left = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let right = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return left > right
        }
        var result: [String: String] = [:]
        for file in candidates {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/strings")
            process.arguments = ["-a", file.path]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { continue }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let text = String(data: data, encoding: .utf8) ?? ""
            let lines = text.components(separatedBy: .newlines)
            for index in lines.indices {
                for key in keys where result[key] == nil && lines[index].hasPrefix(key) {
                    for valueIndex in lines.index(after: index)..<min(lines.count, index + 4) {
                        let value = lines[valueIndex].trimmingCharacters(in: .whitespacesAndNewlines)
                        if !value.isEmpty {
                            result[key] = value
                            break
                        }
                    }
                }
            }
            if result.count == keys.count { break }
        }
        return result
    }

    static func gatewayURLKey(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: trimmed) else { return trimmed }
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        let host = (parts.percentEncodedHost ?? "").lowercased() + (parts.port.map { ":\($0)" } ?? "")
        return "\((parts.scheme ?? "").lowercased())://\(host)\(path)"
    }

    static func nativeOAuthSession(for remoteURL: String, support: URL, store: URL?) -> [String: Any]? {
        let key = gatewayURLKey(remoteURL)
        let file = store?.appendingPathComponent("gateway-connection-tokens.json") ?? support.appendingPathComponent("native-oauth-tokens.json")
        guard let data = try? Data(contentsOf: file),
              let tokens = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func entry(in section: Any?) -> [String: Any]? {
            ((section as? [String: Any]) ?? [:]).first { gatewayURLKey($0.key) == key }?.value as? [String: Any]
        }
        guard store != nil else { return entry(in: tokens) }
        let bound = ((tokens["tokens"] as? [String: Any]) ?? [:]).values.compactMap { $0 as? [String: Any] }
        return bound.first { gatewayURLKey(($0["baseUrl"] as? String) ?? "") == key }
            ?? entry(in: tokens["unbound"]) ?? entry(in: tokens["undecrypted"])
    }

    static func claudeKeychainServices(_ folder: URL, home: URL) -> [String] {
        let base = "Claude Code-credentials"
        let path = folder.path.precomposedStringWithCanonicalMapping
        let hashed = [path, path + "/"].map { text -> String in
            let digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
            return base + "-" + String(digest.prefix(8))
        }
        return folder.path == home.appendingPathComponent(".claude").path ? [base, hashed[0]] : hashed
    }

    static func keychainItemExists(service: String, account: String?) -> Bool {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecMatchLimit as String: kSecMatchLimitOne,
                                    kSecReturnAttributes as String: true]
        if let account {
            query[kSecAttrAccount as String] = account
        }
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
    }

    static func envFileHasKey(_ file: URL, name: String) -> Bool {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return false }
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix(name + "="), !line.hasPrefix("#") else { continue }
            let value = String(line.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"")).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            if !value.isEmpty, value != "CHANGEME" {
                return true
            }
        }
        return false
    }

    static func locationStatus(_ key: String, url: URL, custom: Bool, environment: [String: String], home: URL,
                               support: URL, keychain: (String, String?) -> Bool) -> (state: String, text: String) {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        let exists = fm.fileExists(atPath: url.path, isDirectory: &isDirectory)
        let folder = exists && isDirectory.boolValue
        func json(_ name: String) -> [String: Any]? {
            guard let data = try? Data(contentsOf: url.appendingPathComponent(name)) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        func filled(_ value: Any?) -> Bool {
            !((value as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if key == "openrouter" {
            if !custom, filled(environment["OPENROUTER_API_KEY"]) {
                return ("ok", "Using OPENROUTER_API_KEY from the environment.")
            }
            if envFileHasKey(url, name: "OPENROUTER_API_KEY") {
                return ("ok", "OPENROUTER_API_KEY found.")
            }
            if !custom {
                return ("info", "No OPENROUTER_API_KEY found.")
            }
            return ("warn", exists && !folder ? "No OPENROUTER_API_KEY in this file." : "This file doesn't exist.")
        }
        if custom && !folder {
            return ("warn", "This folder doesn't exist.")
        }
        let unset = ("info", "Not set up on this Mac.")
        switch key {
        case "hermes":
            guard folder else { return unset }
            let status = hermesHomeStatus(url, support: support)
            return (status.ok ? "ok" : "warn", status.text)
        case "claude":
            if let service = claudeKeychainServices(url, home: home).first(where: { keychain($0, nil) }) {
                return ("ok", "Signed in (Keychain: \(service)).")
            }
            if filled((json(".credentials.json")?["claudeAiOauth"] as? [String: Any])?["accessToken"]) {
                return ("ok", "Signed in (.credentials.json).")
            }
            return folder ? ("warn", "No Claude Code login here. Run claude and sign in.") : unset
        case "codex":
            if fm.fileExists(atPath: url.appendingPathComponent("auth.json").path) {
                return ("ok", "Signed in (auth.json).")
            }
            if !custom, fm.fileExists(atPath: home.appendingPathComponent(".config/goose/chatgpt_codex/tokens.json").path) {
                return ("ok", "Signed in (Goose).")
            }
            return folder ? ("warn", "No auth.json here. Run codex login.") : unset
        case "opencode":
            if filled((json("auth.json")?["openrouter"] as? [String: Any])?["key"]) {
                return ("ok", "Signed in (auth.json).")
            }
            return folder ? ("info", "Not signed in. Run opencode auth login.") : unset
        default:
            if fm.fileExists(atPath: url.appendingPathComponent("antigravity-oauth-token").path) {
                return ("ok", "Signed in (antigravity-oauth-token).")
            }
            if !custom, keychain("gemini", "antigravity") {
                return ("ok", "Signed in (Keychain).")
            }
            return folder ? ("info", "Not signed in. Run agy to sign in.") : unset
        }
    }

    static func hermesHomeStatus(_ home: URL, support: URL) -> (ok: Bool, text: String) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: home.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return (false, "This folder doesn't exist.")
        }
        let registry = home.appendingPathComponent("gateway-connections.json")
        let migrated = FileManager.default.fileExists(atPath: registry.path)
        let older = migrated ? "" : " (older Hermes Desktop files)"
        guard let data = try? Data(contentsOf: migrated ? registry : support.appendingPathComponent("connections.json")),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let active = gatewayConnection(in: root) else {
            return (false, "No Hermes Desktop connection found here.")
        }
        guard (active["kind"] as? String) != "local", let url = active["url"] as? String, !url.isEmpty else {
            return (true, "Hermes Desktop uses This device\(older).")
        }
        let name = gatewayURLKey(url).components(separatedBy: "://").last ?? url
        guard let session = nativeOAuthSession(for: url, support: support, store: migrated ? home : nil) else {
            return (false, "\(name): not signed in. Sign in from Hermes Desktop\(older).")
        }
        let plain = (session["encoding"] as? String) == "plain" ? (session["value"] as? String).flatMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        } : nil
        if let expires = ((plain ?? session)["expiresAt"] as? NSNumber)?.doubleValue,
           (expires > 1e12 ? expires / 1000 : expires) < Date().timeIntervalSince1970 {
            return (false, "\(name): sign-in expired. Open Hermes Desktop to renew it\(older).")
        }
        return (true, "\(name): signed in\(older).")
    }

    private static func gatewayIsReachable(_ remoteURL: String) -> Bool {
        guard var components = URLComponents(string: remoteURL) else { return false }
        let path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.path = path.isEmpty ? "/api/status" : "/\(path)/api/status"
        guard let url = components.url else { return false }
        let semaphore = DispatchSemaphore(value: 0)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 6
        configuration.timeoutIntervalForResource = 6
        var reachable = false
        let task = URLSession(configuration: configuration).dataTask(with: url) { _, response, _ in
            if let status = (response as? HTTPURLResponse)?.statusCode {
                reachable = (200..<500).contains(status)
            }
            semaphore.signal()
        }
        task.resume()
        if semaphore.wait(timeout: .now() + 7) == .timedOut {
            task.cancel()
        }
        return reachable
    }

    @objc private func openHermes() {
        guard let app = gatewayAppURL() else { return }
        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
    }

    // The Hermes app to launch / sign into ("local" has no app): the running copy,
    // else wherever Launch Services knows it, else the usual install folders.
    private func gatewayAppURL() -> URL? {
        let bundleID = "com.nousresearch.hermes"
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.bundleURL {
            return running
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            ?? [URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Applications/Hermes.app"),
                URL(fileURLWithPath: "/Applications/Hermes.app")].first { FileManager.default.fileExists(atPath: $0.path) }
    }

    // Sources are configured by the user, per source — nothing is hardcoded or
    // assumed present. Both default OFF; you enable Hermes and/or Local in the
    // menu and the app uses ALL the enabled ones.
    private func gatewayEnabled(_ kind: GatewayKind) -> Bool {
        UserDefaults.standard.bool(forKey: "gatewayEnabled.\(kind.rawValue)")
    }

    private func setGatewayEnabled(_ kind: GatewayKind, _ on: Bool) {
        UserDefaults.standard.set(on, forKey: "gatewayEnabled.\(kind.rawValue)")
    }

    private func enabledGateways() -> [GatewayKind] {
        [.hermes, .local].filter { gatewayEnabled($0) }
    }

    // Whether a provider's dot appears in the CLOSED menu-bar status item
    // (defaults on). Toggled by the eye icon on each provider row.
    private func providerShownInMenuBar(_ kind: GatewayKind, _ slug: String) -> Bool {
        let key = "menuBarHidden.\(providerKey(kind, slug))"
        return UserDefaults.standard.object(forKey: key) == nil
            || !UserDefaults.standard.bool(forKey: key)
    }

    private func setProviderShownInMenuBar(_ kind: GatewayKind, _ slug: String, _ shown: Bool) {
        UserDefaults.standard.set(!shown, forKey: "menuBarHidden.\(providerKey(kind, slug))")
    }

    @objc private func toggleProviderMenuBar(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue else { return }
        let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, let kind = GatewayKind(rawValue: parts[0]) else { return }
        setProviderShown(kind, parts[1], !providerShownInMenuBar(kind, parts[1]))
    }

    private func setProviderShown(_ kind: GatewayKind, _ slug: String, _ shown: Bool) {
        setProviderShownInMenuBar(kind, slug, shown)
        updateStatusItem()
        rebuildMenu()
        // Reflect the change in the pet IMMEDIATELY — rebuild from the cached
        // sessions (gateway poll + last local scan) with the new hidden filter, so
        // a hidden provider's dots vanish on click, not on the next 1s poll.
        activityPanel.show(buildSourcePetTiles(localSessions: lastLocalSessions))
        if settingsWindow?.window?.isVisible == true {
            settingsWindow?.reload()
        }
    }

    private func settingsModel() -> SettingsModel {
        SettingsModel(
            sourceEnabled: { [weak self] raw in
                guard let self, let kind = GatewayKind(rawValue: raw) else { return false }
                return self.gatewayEnabled(kind)
            },
            setSourceEnabled: { [weak self] raw, on in
                guard let self, let kind = GatewayKind(rawValue: raw), self.gatewayEnabled(kind) != on else { return }
                self.setGateway(kind, on: on)
            },
            providers: { [weak self] raw in
                guard let self, let kind = GatewayKind(rawValue: raw) else { return [] }
                let live = self.sources.first { $0.kind == kind }?.providers.map { (slug: $0.provider, label: $0.label) } ?? []
                return live.isEmpty ? (self.lastProvidersByKind[raw] ?? []) : live
            },
            providerShown: { [weak self] raw, slug in
                guard let self, let kind = GatewayKind(rawValue: raw) else { return true }
                return self.providerShownInMenuBar(kind, slug)
            },
            setProviderShown: { [weak self] raw, slug, shown in
                guard let self, let kind = GatewayKind(rawValue: raw) else { return }
                self.setProviderShown(kind, slug, shown)
            },
            locationsChanged: { [weak self] in
                self?.locationsChanged()
            },
            theme: { [weak self] in
                self?.settingsTheme() ?? SettingsTheme(appearance: nil, primary: .labelColor, secondary: .secondaryLabelColor,
                                                       tertiary: .tertiaryLabelColor, brand: { _ in .hermesBlue })
            })
    }

    private func settingsTheme() -> SettingsTheme {
        SettingsTheme(appearance: themedAppearance(), primary: menuPrimaryColor(), secondary: menuSecondaryColor(),
                      tertiary: menuTertiaryColor(), brand: { [weak self] slug in self?.providerBrandColor(slug) ?? .hermesBlue })
    }

    private func settingsChangedExternally() {
        for kind in Self.sourceOrder where gatewayEnabled(kind) != appliedGateways.contains(kind) {
            applyGatewayChange(kind, on: gatewayEnabled(kind))
        }
        updateStatusItem()
        rebuildMenu()
        activityPanel.show(buildSourcePetTiles(localSessions: lastLocalSessions))
        settingsWindow?.reload()
        locationsChanged()
    }

    @objc private func openGateway() {
        guard let url = gatewayAppURL() else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    // Route to the Hermes Desktop gateway page to set up / repair the gateway.
    // Prefer the Desktop app's gateway settings deep link (Hermes is the handler
    // for hermes://), falling back to opening the app.
    @objc private func openGatewaySetup() {
        if let url = URL(string: "hermes://settings/gateway"),
           NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
            NSWorkspace.shared.open(url)
        } else {
            openHermes()
        }
    }

    private func openHermesSession(_ instance: ProviderActivityInstance) {
        guard !instance.sessionId.isEmpty else {
            openHermes()
            return
        }
        var components = URLComponents()
        components.scheme = "hermes"
        components.host = "session"
        components.path = "/\(instance.sessionId)"
        components.queryItems = [URLQueryItem(name: "profile", value: instance.profile)]
        guard let url = components.url else { return }
        NSWorkspace.shared.open(url)
    }

    private func gatewayAuthURL(action: String) -> URL? {
        guard let remoteURL = desktopStatus.remoteURL else { return nil }
        var components = URLComponents()
        components.scheme = "hermes"
        components.host = "gateway-auth"
        components.path = "/\(action)"
        components.queryItems = [URLQueryItem(name: "url", value: remoteURL)]
        return components.url
    }

    private func scheduleAuthRefresh() {
        authRefreshTimers.forEach { $0.invalidate() }
        authRefreshTimers = [2, 6, 15, 30, 60].map { delay in
            Timer.scheduledTimer(withTimeInterval: TimeInterval(delay), repeats: false) { [weak self] _ in
                self?.refresh()
            }
        }
    }

    // Sign in / out of the Hermes gateway via its OAuth deep-links. A local
    // Hermes backend with no remote URL just opens the app to sign in.
    @objc private func signInGateway() {
        guard let url = gatewayAuthURL(action: "login") else {
            openGateway()
            return
        }
        NSWorkspace.shared.open(url)
        scheduleAuthRefresh()
    }

    @objc private func signOutGateway() {
        guard let url = gatewayAuthURL(action: "logout") else {
            openGateway()
            return
        }
        NSWorkspace.shared.open(url)
        sources.removeAll { $0.kind == .hermes }
        updateStatusItem()
        rebuildMenu()
        scheduleAuthRefresh()
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }
}

struct SettingsTheme {
    let appearance: NSAppearance?
    let primary: NSColor
    let secondary: NSColor
    let tertiary: NSColor
    let brand: (String) -> NSColor
}

struct SettingsModel {
    let sourceEnabled: (String) -> Bool
    let setSourceEnabled: (String, Bool) -> Void
    let providers: (String) -> [(slug: String, label: String)]
    let providerShown: (String, String) -> Bool
    let setProviderShown: (String, String, Bool) -> Void
    let locationsChanged: () -> Void
    let theme: () -> SettingsTheme
}

final class ThemedToggle: NSView {
    private(set) var isOn = false
    var tint: NSColor = .hermesBlue
    var onChange: ((ThemedToggle) -> Void)?
    @objc dynamic var knob: CGFloat = 0 {
        didSet { needsDisplay = true }
    }
    private var hoverArea: NSTrackingArea?
    private var hovering = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        updateGlow()
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override var intrinsicContentSize: NSSize { NSSize(width: 32, height: 18) }

    override static func defaultAnimation(forKey key: NSAnimatablePropertyKey) -> Any? {
        key == "knob" ? CABasicAnimation() : super.defaultAnimation(forKey: key)
    }

    func setOn(_ on: Bool, animated: Bool = false) {
        isOn = on
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                animator().knob = on ? 1 : 0
            }
        } else {
            knob = on ? 1 : 0
        }
        updateGlow()
    }

    override func draw(_ dirtyRect: NSRect) {
        let track = bounds.insetBy(dx: 1, dy: 1)
        let radius = track.height / 2
        let grey = NSColor.secondaryLabelColor.usingColorSpace(.sRGB) ?? .gray
        let off = grey.withAlphaComponent(0.3)
        let on = tint.usingColorSpace(.sRGB) ?? tint
        let shape = NSBezierPath(roundedRect: track.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5)
        (off.blended(withFraction: knob, of: on) ?? (isOn ? on : off)).setFill()
        shape.fill()
        grey.withAlphaComponent(0.45 * (1 - knob)).setStroke()
        shape.lineWidth = 1
        shape.stroke()
        let size = track.height - 4
        let knobRect = NSRect(x: track.minX + 2 + (track.width - 4 - size) * knob, y: track.minY + 2, width: size, height: size)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow.shadowBlurRadius = 1.5
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow.set()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: knobRect).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func flip() {
        setOn(!isOn, animated: true)
        onChange?(self)
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    override func mouseDown(with event: NSEvent) {
        flip()
    }

    override var acceptsFirstResponder: Bool { NSApp.isFullKeyboardAccessEnabled }

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " {
            flip()
        } else {
            super.keyDown(with: event)
        }
    }

    override func drawFocusRingMask() {
        let track = bounds.insetBy(dx: 1, dy: 1)
        NSBezierPath(roundedRect: track, xRadius: track.height / 2, yRadius: track.height / 2).fill()
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func updateTrackingAreas() {
        if let hoverArea {
            removeTrackingArea(hoverArea)
        }
        let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        hoverArea = area
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        updateGlow()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateGlow()
    }

    private func updateGlow() {
        guard let layer else { return }
        layer.shadowColor = tint.cgColor
        layer.shadowOffset = .zero
        layer.shadowRadius = hovering ? 7 : 4
        layer.shadowOpacity = hovering ? (isOn ? 0.9 : 0.4) : (isOn ? 0.35 : 0)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { .switch }
    override func accessibilityValue() -> Any? { NSNumber(value: isOn ? 1 : 0) }
    override func accessibilityPerformPress() -> Bool {
        flip()
        return true
    }
}

final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private final class FlippedView: NSView {
        var appearanceChanged: (() -> Void)?
        override var isFlipped: Bool { true }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            appearanceChanged?()
        }
    }

    private struct Row {
        let location: AppDelegate.Location
        let url: URL
        let origin: String
        let custom: Bool
        let state: String
        let text: String
        let shown: Bool
    }

    private struct Snapshot {
        let hermesOn: Bool
        let hermes: Row
        let providers: [(slug: String, label: String, shown: Bool)]
        let localOn: Bool
        let present: [Row]
        let missing: [AppDelegate.Location]

        var shape: String {
            ([String(hermesOn), String(localOn)]
             + providers.map { "\($0.slug)=\($0.label)=\($0.shown)" }
             + present.map { "\($0.location.key)=\($0.shown)" }
             + ["missing"] + missing.map { $0.key }).joined(separator: "|")
        }
    }

    private struct Controls {
        let mode: NSSegmentedControl
        let path: NSTextField
        let icon: NSImageView
        let status: NSTextField
        let top: CGFloat
    }

    private enum Column {
        static let inset: CGFloat = 20
        static let toggle: CGFloat = 36
        static let name: CGFloat = 76
        static let mode: CGFloat = 164
        static let path: CGFloat = 322
        static let choose: CGFloat = 540
    }

    private static let width: CGFloat = 640
    private let model: SettingsModel
    private static let cornerRadius: CGFloat = 16
    private let glass = SettingsWindowController.makeGlass()
    private var theme: SettingsTheme
    private var controls: [String: Controls] = [:]
    private var dots: [String: NSImageView] = [:]
    private var missing: [AppDelegate.Location] = []
    private var shape: String?
    private var renderedAppearance: NSAppearance.Name?
    private var rendering = false

    init(model: SettingsModel) {
        self.model = model
        theme = model.theme()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 320),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Provider Quotas Settings"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.appearance = theme.appearance
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.contentView = glass
        super.init(window: window)
        window.delegate = self
        reload()
        window.center()
    }

    required init?(coder: NSCoder) {
        return nil
    }

    func windowDidBecomeKey(_ notification: Notification) {
        reload()
    }

    private static func makeGlass() -> NSView {
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = cornerRadius
            return glass
        }
#endif
        let effect = NSVisualEffectView()
        effect.material = .menu
        effect.blendingMode = .behindWindow
        effect.state = .active
        return effect
    }

    private func setContent(_ view: NSView) {
#if compiler(>=6.2)
        if #available(macOS 26.0, *), let glass = glass as? NSGlassEffectView {
            glass.contentView = view
            return
        }
#endif
        glass.subviews = [view]
    }

    func applyTheme() {
        theme = model.theme()
        window?.appearance = theme.appearance
        shape = nil
        reload()
    }

    func reload() {
        guard !rendering else { return }
        let snapshot = takeSnapshot()
        if snapshot.shape != shape {
            shape = snapshot.shape
            render(snapshot)
        }
        update(snapshot)
    }

    static func list(_ names: [String]) -> String {
        guard let last = names.last, names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }

    private func takeSnapshot() -> Snapshot {
        let environment = ProcessInfo.processInfo.environment
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let support = home.appendingPathComponent("Library/Application Support/Hermes")
        let rows = AppDelegate.locations.map { location -> Row in
            let resolved = AppDelegate.location(location.key)
            let status = AppDelegate.locationStatus(location.key, url: resolved.url, custom: resolved.custom,
                                                    environment: environment, home: home, support: support) {
                AppDelegate.keychainItemExists(service: $0, account: $1)
            }
            let shown = location.slug.map { model.providerShown("local", $0) } ?? true
            return Row(location: location, url: resolved.url, origin: resolved.origin, custom: resolved.custom,
                       state: status.state, text: status.text, shown: shown)
        }
        let local = rows.filter { $0.location.key != "hermes" }
        let present = local.filter { $0.custom || $0.state != "info" }
        let missing = local.filter { row in !present.contains { $0.location.key == row.location.key } }
        let providers = model.providers("hermes").map {
            (slug: $0.slug, label: $0.label, shown: model.providerShown("hermes", $0.slug))
        }
        return Snapshot(hermesOn: model.sourceEnabled("hermes"), hermes: rows.first { $0.location.key == "hermes" } ?? rows[0],
                        providers: providers, localOn: model.sourceEnabled("local"), present: present,
                        missing: missing.map { $0.location })
    }

    private func render(_ snapshot: Snapshot) {
        guard let window else { return }
        rendering = true
        defer { rendering = false }
        theme = model.theme()
        let width = Self.width
        let view = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 10))
        controls = [:]
        dots = [:]
        missing = snapshot.missing
        func place(_ subview: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
            subview.frame = NSRect(x: x, y: y, width: w, height: h)
            view.addSubview(subview)
        }
        var y: CGFloat = 34
        place(label("Settings", size: 15, weight: .semibold), Column.inset, y, 300, 20)
        let gauge = NSImageView()
        gauge.image = NSImage(systemSymbolName: "gauge.with.dots.needle.50percent", accessibilityDescription: nil)
        gauge.contentTintColor = .hermesBlue
        place(gauge, width - Column.inset - 22, y - 1, 22, 22)
        y += 24
        place(wrapping("Switch a provider off to hide its activity from the menu bar and the pet. Providers that aren't set up on this Mac stay out of this list until you add them."),
              Column.inset, y, width - 2 * Column.inset, 30)
        y += 46

        y = header(view, y, source: "hermes", title: "Hermes", on: snapshot.hermesOn, offText: "Off")
        if snapshot.hermesOn {
            y = locationLine(view, y, snapshot.hermes, toggle: false)
            if snapshot.providers.isEmpty {
                place(label("Its providers appear here once Hermes connects.", color: theme.secondary),
                      Column.name, y + 2, width - Column.name - Column.inset, 16)
                y += 26
            } else {
                let column = Column.path - Column.toggle
                for (index, provider) in snapshot.providers.enumerated() {
                    let shift = CGFloat(index % 2) * column
                    let top = y + CGFloat(index / 2) * 26
                    let toggle = providerToggle("hermes", provider.slug, "\(provider.label) from Hermes", on: provider.shown)
                    place(toggle, Column.toggle + shift, top + 1, 32, 18)
                    place(label(provider.label, size: 12, weight: .semibold,
                                color: provider.shown ? theme.brand(provider.slug) : theme.secondary),
                          Column.name + shift, top + 2, column - (Column.name - Column.toggle) - 8, 16)
                }
                y += CGFloat((snapshot.providers.count + 1) / 2) * 26
            }
        }
        y += 14

        let found = snapshot.present.map { $0.location.label }
        y = header(view, y, source: "local", title: "This Mac", on: snapshot.localOn,
                   offText: found.isEmpty ? "Off" : "Off · \(Self.list(found)) found on this Mac")
        if snapshot.localOn {
            for row in snapshot.present {
                y = row.shown ? locationLine(view, y, row, toggle: true) : offLine(view, y, row)
            }
            if snapshot.present.isEmpty {
                place(label("No providers found on this Mac yet.", color: theme.secondary),
                      Column.name, y + 2, width - Column.name - Column.inset, 16)
                y += 26
            }
            if !snapshot.missing.isEmpty {
                let add = chip("Add Provider", symbol: "plus", action: #selector(showAddProvider(_:)))
                add.setAccessibilityLabel("Add Provider")
                let addWidth: CGFloat = 112
                place(add, width - Column.inset - addWidth, y + 3, addWidth, 20)
                let note = label("Not set up on this Mac: \(Self.list(snapshot.missing.map { $0.label }))", color: theme.secondary)
                note.lineBreakMode = .byTruncatingTail
                place(note, Column.toggle, y + 5, width - Column.toggle - addWidth - Column.inset - 12, 16)
                y += 32
            }
        }
        y += 18

        let lead = label("Also from Terminal:", size: 10.5, color: theme.secondary)
        place(lead, Column.inset, y + 1, 104, 15)
        let command = label("provider-quotas config [<provider> <path> | --automatic | --on | --off]", color: theme.secondary)
        command.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        command.isSelectable = true
        place(command, Column.inset + 108, y, width - Column.inset * 2 - 108, 16)
        y += 38

        let top = window.frame.maxY
        let visible = window.isVisible
        window.setContentSize(NSSize(width: width, height: y))
        view.frame = NSRect(x: 0, y: 0, width: width, height: y)
        view.autoresizingMask = [.width, .height]
        setContent(view)
        renderedAppearance = window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
        view.appearanceChanged = { [weak self, weak window] in
            guard let self, let window, !self.rendering else { return }
            let now = window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
            if now != self.renderedAppearance {
                self.applyTheme()
            }
        }
        if visible {
            var frame = window.frame
            frame.origin.y = top - frame.height
            window.setFrame(frame, display: true)
        }
    }

    private func header(_ view: NSView, _ y: CGFloat, source: String, title: String, on: Bool, offText: String) -> CGFloat {
        let mark = NSImageView(frame: NSRect(x: Column.inset, y: y + 9, width: 9, height: 9))
        mark.imageScaling = .scaleProportionallyDown
        view.addSubview(mark)
        dots[source] = mark
        let name = label(title.uppercased(), size: 10, weight: .semibold, color: theme.secondary)
        name.frame = NSRect(x: Column.inset + 15, y: y + 7, width: 90, height: 14)
        view.addSubview(name)
        if !on {
            let text = label(offText, color: theme.secondary)
            text.frame = NSRect(x: Column.mode, y: y + 6, width: Self.width - Column.mode - Column.inset - 44, height: 16)
            text.lineBreakMode = .byTruncatingTail
            text.setAccessibilityLabel("\(title) status")
            view.addSubview(text)
        }
        let toggle = ThemedToggle(frame: NSRect(x: Self.width - Column.inset - 32, y: y + 5, width: 32, height: 18))
        toggle.setOn(on)
        toggle.identifier = NSUserInterfaceItemIdentifier(source)
        toggle.setAccessibilityLabel("Read \(title)")
        toggle.onChange = { [weak self] control in
            guard let self, let source = control.identifier?.rawValue else { return }
            self.model.setSourceEnabled(source, control.isOn)
            self.refreshSoon()
        }
        view.addSubview(toggle)
        return y + 32
    }

    private func locationLine(_ view: NSView, _ y: CGFloat, _ row: Row, toggle: Bool) -> CGFloat {
        let location = row.location
        let kind = location.isFile ? "file" : "folder"
        if toggle, let slug = location.slug {
            let control = providerToggle("local", slug, "\(location.label) from this Mac", on: true)
            control.frame = NSRect(x: Column.toggle, y: y + 3, width: 32, height: 18)
            view.addSubview(control)
        }
        let title = toggle
            ? label(location.label, size: 12, weight: .semibold, color: location.slug.map { theme.brand($0) } ?? theme.primary)
            : label("Home", size: 12, color: theme.secondary)
        let titleX = toggle ? Column.name : Column.toggle
        title.frame = NSRect(x: titleX, y: y + 4, width: Column.mode - titleX - 6, height: 17)
        title.toolTip = location.help
        view.addSubview(title)
        let mode = NSSegmentedControl(labels: ["Automatic", "Custom"], trackingMode: .selectOne,
                                      target: self, action: #selector(modeChanged(_:)))
        mode.controlSize = .small
        mode.font = .systemFont(ofSize: 11)
        mode.selectedSegmentBezelColor = .hermesBlue
        mode.frame = NSRect(x: Column.mode, y: y + 2, width: 150, height: 20)
        mode.identifier = NSUserInterfaceItemIdentifier(location.key)
        mode.toolTip = location.help
        mode.setAccessibilityLabel("\(location.label) location")
        view.addSubview(mode)
        let path = NSTextField(string: "")
        path.frame = NSRect(x: Column.path, y: y + 1, width: Column.choose - Column.path - 8, height: 22)
        path.bezelStyle = .roundedBezel
        path.font = .systemFont(ofSize: 11)
        path.usesSingleLineMode = true
        path.cell?.isScrollable = true
        path.cell?.sendsActionOnEndEditing = true
        path.target = self
        path.action = #selector(pathEdited(_:))
        path.identifier = NSUserInterfaceItemIdentifier(location.key)
        path.setAccessibilityLabel("\(location.label) \(kind)")
        view.addSubview(path)
        let chooseButton = chip("Choose…", symbol: nil, action: #selector(chooseLocation(_:)))
        chooseButton.frame = NSRect(x: Column.choose, y: y + 2, width: Self.width - Column.inset - Column.choose, height: 20)
        chooseButton.identifier = NSUserInterfaceItemIdentifier(location.key)
        chooseButton.setAccessibilityLabel("Choose \(location.label) \(kind)")
        view.addSubview(chooseButton)
        let icon = NSImageView(frame: NSRect(x: Column.mode + 1, y: y + 31, width: 13, height: 13))
        let status = NSTextField(wrappingLabelWithString: "")
        status.font = .systemFont(ofSize: 11)
        status.frame = NSRect(x: Column.mode + 18, y: y + 30, width: Self.width - Column.mode - 18 - Column.inset, height: 30)
        status.setAccessibilityLabel("\(location.label) status")
        view.addSubview(icon)
        view.addSubview(status)
        controls[location.key] = Controls(mode: mode, path: path, icon: icon, status: status, top: y)
        return y + 64
    }

    private func offLine(_ view: NSView, _ y: CGFloat, _ row: Row) -> CGFloat {
        let location = row.location
        if let slug = location.slug {
            let control = providerToggle("local", slug, "\(location.label) from this Mac", on: false)
            control.frame = NSRect(x: Column.toggle, y: y + 1, width: 32, height: 18)
            view.addSubview(control)
        }
        let title = label(location.label, size: 12, weight: .semibold, color: theme.secondary)
        title.frame = NSRect(x: Column.name, y: y + 2, width: Column.mode - Column.name - 6, height: 17)
        view.addSubview(title)
        let note = label("Off · hidden from the menu bar and the pet", color: theme.secondary)
        note.frame = NSRect(x: Column.mode, y: y + 3, width: Self.width - Column.mode - Column.inset, height: 16)
        note.setAccessibilityLabel("\(location.label) status")
        view.addSubview(note)
        return y + 28
    }

    private func providerToggle(_ source: String, _ slug: String, _ name: String, on: Bool) -> ThemedToggle {
        let toggle = ThemedToggle(frame: NSRect(x: 0, y: 0, width: 32, height: 18))
        toggle.setOn(on)
        toggle.identifier = NSUserInterfaceItemIdentifier("\(source):\(slug)")
        toggle.setAccessibilityLabel("Show \(name)")
        toggle.onChange = { [weak self] control in
            let parts = (control.identifier?.rawValue ?? "").split(separator: ":", maxSplits: 1).map(String.init)
            guard let self, parts.count == 2 else { return }
            self.model.setProviderShown(parts[0], parts[1], control.isOn)
            self.refreshSoon()
        }
        return toggle
    }

    private func chip(_ title: String, symbol: String?, action: Selector) -> HoverGlowButton {
        let button = HoverGlowButton(title: title, target: self, action: action)
        button.glowColor = .hermesBlue
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: theme.primary,
        ])
        if let symbol {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
            button.imagePosition = .imageLeading
            button.imageHugsTitle = true
            button.contentTintColor = .hermesBlue
        }
        return button
    }

    func addProviderMenu() -> NSMenu {
        let menu = NSMenu()
        menu.appearance = theme.appearance
        for location in missing {
            let item = NSMenuItem(title: "\(location.label)…", action: #selector(addProviderItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = location.key
            if let slug = location.slug {
                let style = NSImage.SymbolConfiguration(pointSize: 8, weight: .regular)
                    .applying(.init(paletteColors: [theme.brand(slug)]))
                item.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
                    .withSymbolConfiguration(style)
            }
            menu.addItem(item)
        }
        return menu
    }

    private func label(_ text: String, size: CGFloat = 11, weight: NSFont.Weight = .regular,
                       color: NSColor? = nil) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color ?? theme.primary
        return field
    }

    private func wrapping(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: 11)
        field.textColor = theme.secondary
        return field
    }

    private func update(_ snapshot: Snapshot) {
        let localWarn = snapshot.present.contains { $0.shown && $0.state == "warn" }
        setDot("hermes", on: snapshot.hermesOn, color: snapshot.hermes.state == "ok" ? .hermesGreen : .hermesRed)
        setDot("local", on: snapshot.localOn,
               color: localWarn ? .hermesYellow : snapshot.present.contains { $0.shown } ? .hermesGreen : theme.tertiary)
        let editing = (window?.firstResponder as? NSText)?.delegate as? NSTextField
        for row in [snapshot.hermes] + snapshot.present {
            guard let control = controls[row.location.key] else { continue }
            control.mode.selectedSegment = row.custom ? 1 : 0
            if editing !== control.path {
                control.path.stringValue = (row.url.path as NSString).abbreviatingWithTildeInPath
            }
            control.path.isEditable = row.custom
            control.path.isSelectable = true
            control.path.isBezeled = row.custom
            control.path.drawsBackground = row.custom
            control.path.textColor = row.custom ? theme.primary : theme.secondary
            control.path.frame.origin.y = row.custom ? control.top + 1 : control.top + 5
            control.path.frame.size.height = row.custom ? 22 : 16
            control.path.toolTip = row.custom ? "Custom \(row.location.isFile ? "file" : "folder")"
                : row.origin == "default" ? "Automatic" : "Automatic, from \(row.origin)"
            show(row, icon: control.icon, text: control.status)
        }
    }

    private func setDot(_ source: String, on: Bool, color: NSColor) {
        guard let mark = dots[source] else { return }
        mark.image = NSImage(systemSymbolName: on ? "circle.fill" : "circle", accessibilityDescription: nil)
        mark.contentTintColor = on ? color : theme.tertiary
    }

    private func show(_ row: Row, icon: NSImageView, text: NSTextField) {
        let symbol = ["ok": "checkmark.circle.fill", "warn": "exclamationmark.triangle.fill"][row.state] ?? "minus.circle"
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: row.state)
        icon.contentTintColor = ["ok": NSColor.hermesGreen, "warn": NSColor.hermesYellow][row.state] ?? theme.tertiary
        let from = !row.custom && row.origin != "default" && row.origin != "Hermes home" ? " From \(row.origin)." : ""
        text.stringValue = row.text + from
        text.textColor = row.state == "info" ? theme.secondary : theme.primary
    }

    @objc private func modeChanged(_ sender: NSSegmentedControl) {
        guard let key = sender.identifier?.rawValue else { return }
        if sender.selectedSegment == 0 {
            _ = controls[key]?.path.abortEditing()
            save(key, nil)
            refreshSoon()
        } else {
            save(key, AppDelegate.location(key).url.path)
            refreshSoon(focus: key)
        }
    }

    @objc private func pathEdited(_ sender: NSTextField) {
        guard !rendering, let key = sender.identifier?.rawValue, AppDelegate.location(key).custom else { return }
        save(key, sender.stringValue)
        refreshSoon()
    }

    @objc private func chooseLocation(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        choose(key)
    }

    @objc private func showAddProvider(_ sender: NSButton) {
        addProviderMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.isFlipped ? sender.bounds.maxY + 4 : -4), in: sender)
    }

    @objc private func addProviderItem(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        choose(key)
    }

    private func choose(_ key: String) {
        guard let window, let location = AppDelegate.locations.first(where: { $0.key == key }) else { return }
        let current = AppDelegate.location(key).url
        let panel = NSOpenPanel()
        panel.canChooseDirectories = !location.isFile
        panel.canChooseFiles = location.isFile
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.showsHiddenFiles = true
        panel.treatsFilePackagesAsDirectories = true
        panel.prompt = location.isFile ? "Use File" : "Use Folder"
        panel.message = "\(location.label): \(location.help)"
        panel.directoryURL = location.isFile ? current.deletingLastPathComponent() : current
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            if let slug = location.slug, !self.model.providerShown("local", slug) {
                self.model.setProviderShown("local", slug, true)
            }
            self.save(key, url.path)
            self.refreshSoon()
        }
    }

    private func save(_ key: String, _ value: String?) {
        let setting = AppDelegate.locationSettingKey(key)
        let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let next = trimmed.isEmpty ? nil : URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath).standardizedFileURL.path
        let previous = UserDefaults.standard.string(forKey: setting)
        if let next {
            UserDefaults.standard.set(next, forKey: setting)
        } else {
            UserDefaults.standard.removeObject(forKey: setting)
        }
        if next != previous {
            model.locationsChanged()
        }
    }

    private func refreshSoon(focus key: String? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reload()
            if let key, let field = self.controls[key]?.path {
                self.window?.makeFirstResponder(field)
            }
        }
    }
}

@main
struct ProviderQuotaMenuBarApp {
    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        application.run()
    }
}
