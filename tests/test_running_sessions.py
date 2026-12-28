"""Running sessions in the app itself: which dots glow, the pet's points, Kotaro and his tricks, and the order of the dots."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
CLAUDE, ROUTER, CODEX = "#d97757", "#8e1afe", "#10a37f"

HARNESS = r"""
extension UserDefaults {
    // Preferences ignore CFFIXED_USER_HOME, so the app's settings get a file of their own in it.
    static let file = UserDefaults(suiteName: NSHomeDirectory() + "/settings")!
    @objc class var inTestHome: UserDefaults { file }
}

func rgb(_ color: NSColor?) -> [CGFloat] {
    color?.usingColorSpace(.sRGB).map { [$0.redComponent, $0.greenComponent, $0.blueComponent] } ?? []
}

extension ActivityPetsView {
    // How far the row under the pet reaches past each side of its tile, in points.
    func overflow(_ tile: PetTile) -> [CGFloat] {
        let margin: CGFloat = 20, scale: CGFloat = 4, size = NSSize(width: Self.tileWidth + 2 * margin, height: 16)
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), bitsPerSample: 8,
                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        drawPet(tile, rect: NSRect(x: margin, y: 0, width: Self.tileWidth, height: Self.tileHeight))
        NSGraphicsContext.restoreGraphicsState()
        // The glow fades out past its point; what counts is solid.
        let solid = (0..<bitmap.pixelsWide).filter { x in (0..<bitmap.pixelsHigh).contains { (bitmap.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.6 } }
        guard let first = solid.first, let last = solid.last else { return [] }
        return [margin - CGFloat(first) / scale, CGFloat(last + 1) / scale - margin - Self.tileWidth]
    }

    var doing: String? { plays.values.first.flatMap { play in play.tick.map { _ in tricks["kotaro"]!.tricks[play.trick].name } } }

    // The tricks the pet begins in so many ticks.
    func watch(_ tile: PetTile, _ ticks: Int) -> [String] {
        tiles = [tile]
        return (0..<ticks).compactMap { _ in step(tile); return plays.values.first?.tick == 0 ? doing : nil }
    }

    // Whether it's still at a game one tick after this happens in the middle of it.
    func keepsPlaying(_ tile: PetTile, after change: (ActivityPetsView) -> Void) -> Bool {
        Self.reducesMotion = { false }
        tiles = [tile]
        plays[player(tile)] = Play(tick: 10, trick: 0, point: 0, hex: tile.sessions[0].hex)
        change(self)
        tiles.forEach(step)
        return doing != nil
    }

    // How many points a game for all of them has.
    func together(_ tile: PetTile) -> Int {
        let marks = Self.points(tile.sessions).map { $0.mark }
        return inPlay(Play(point: 0, hex: marks[0].hex), train: true, marks).count
    }

    // The games that draw outside the tile (the faint end of a glow is fine), don't leave every point where they found it,
    // or show the only one somewhere else than the trick has it.
    func untidy(_ tile: PetTile) -> [String] {
        tiles = [tile]
        let margin = 10, scale = 2, wide = (Int(Self.tileWidth) + 2 * margin) * scale, high = (Int(Self.tileHeight) + 2 * margin) * scale
        let marks = Self.points(tile.sessions).map { $0.mark }
        let sheet = tricks["kotaro"]!
        return sheet.tricks.enumerated().filter { index, trick in
            guard trick.ball != nil else { return false }
            let last = trick.frames.count - 1
            func play(_ tick: Int) -> Play { Play(tick: tick, trick: index, point: marks.count - 1, hex: marks.last!.hex) }
            let turns = inPlay(play(last), train: trick.train != nil, marks).indices
            if trick.point(at: 0).away > 0 || turns.contains(where: { trick.point(at: last - $0 * (trick.train ?? 0)).away > 0 }) { return true }
            return (0...last).contains { tick in
                phase = tick
                plays[player(tile)] = play(tick)
                let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: wide, pixelsHigh: high, bitsPerSample: 8, samplesPerPixel: 4,
                                              hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: wide * 4, bitsPerPixel: 32)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
                NSGraphicsContext.current!.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
                drawPet(tile, rect: NSRect(x: margin, y: margin, width: Int(Self.tileWidth), height: Int(Self.tileHeight)))
                NSGraphicsContext.restoreGraphicsState()
                let ball = trick.point(at: tick)
                if marks.count == 1, ball.away == 1, !ball.behind {
                    // The pet takes 48 x 52 points, 4 from the left of its tile and 6 from the top.
                    let x = CGFloat(margin) + 4 + ball.x * 48 / sheet.frame.width, y = CGFloat(margin) + 6 + ball.y * 52 / sheet.frame.height
                    let shown = rgb(bitmap.colorAt(x: Int(x * CGFloat(scale)), y: Int(y * CGFloat(scale)))), its = rgb(NSColor(activityHex: marks[0].hex))
                    if shown.isEmpty || zip(shown, its).contains(where: { abs($0 - $1) > 0.05 }) { return true }
                }
                let edge = margin * scale, data = bitmap.bitmapData!
                return (0..<high).contains { y in
                    let inside = y >= edge && y < high - edge
                    return (0..<wide).contains { x in !(inside && x >= edge && x < wide - edge) && data[(y * wide + x) * 4 + 3] > 25 }
                }
            }
        }.map { $1.name }
    }

    // What is on a sheet that isn't whole squares of so many pixels, and the frames that show less than 10 of them in his shirt's yellow.
    static func flaws(_ sheet: NSImage, frame: NSSize, square: Int) -> [String] {
        let image = sheet.cgImage(forProposedRect: nil, context: nil, hints: nil)!, row = image.width * 4
        let art = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: row,
                            space: image.colorSpace!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!     // RGBA, however macOS decoded it
        art.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = art.data!.assumingMemoryBound(to: UInt8.self), wide = Int(frame.width), high = Int(frame.height), across = image.width / wide
        func pixel(_ x: Int, _ y: Int) -> [UInt8] { (0..<4).map { data[y * row + x * 4 + $0] } }
        return (0..<across * (image.height / high)).flatMap { index -> [String] in
            var drawn = 0, yellow = 0, uneven = false
            for y in stride(from: index / across * high, to: (index / across + 1) * high, by: square) {
                for x in stride(from: index % across * wide, to: (index % across + 1) * wide, by: square) {
                    let first = pixel(x, y)
                    uneven = uneven || (0..<square * square).contains { pixel(x + $0 % square, y + $0 / square) != first }
                    drawn += first[3] > 0 ? 1 : 0
                    yellow += first == [238, 186, 57, 255] ? 1 : 0
                }
            }
            return drawn == 0 ? [] : (uneven ? ["\(index) is uneven"] : []) + (yellow < 10 ? ["\(index) has no shirt"] : [])
        }
    }

    // The frames of his own in which a square of his isn't a whole point on a Retina screen, at one of his three sizes.
    func uneven(_ tile: PetTile) -> [String] {
        tiles = [tile]
        let own = tricks["kotaro"]!.tricks.enumerated().filter { $1.ball == nil }
        let ticks = own.flatMap { index, trick in trick.frames.indices.map { (trick.name, Play(tick: $0, trick: index)) } } + [("usual", Play())]
        return Self.petSizes.flatMap { size, value -> [String] in
            let scale = Int(2 * value), wide = Int(Self.tileWidth) * scale, high = Int(Self.tileHeight) * scale
            return ticks.filter { _, play in
                plays[player(tile)] = play
                let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: wide, pixelsHigh: high, bitsPerSample: 8, samplesPerPixel: 4,
                                              hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: wide * 4, bitsPerPixel: 32)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
                NSGraphicsContext.current!.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
                drawPet(tile, rect: NSRect(x: 0, y: 0, width: Self.tileWidth, height: Self.tileHeight))
                NSGraphicsContext.restoreGraphicsState()
                let data = UnsafeRawPointer(bitmap.bitmapData!).assumingMemoryBound(to: UInt32.self)
                func his(_ pixel: UInt32) -> UInt32 { pixel >> 24 == 255 ? pixel : 0 }      // all but the faint halo behind him
                return (0..<wide * high).contains { his(data[$0]) != his(data[$0 / wide / scale * scale * wide + $0 % wide / scale * scale]) }
            }.map { "\($0.0) \($0.1.tick ?? 0) at \(size)" }
        }
    }
}

extension AppDelegate {
    // The menu-bar dots, left to right: the provider whose colour each one has.
    func dots() -> [String] {
        guard let image = statusItem.button?.image, let bitmap = image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)) else { return [] }
        let scale = CGFloat(bitmap.pixelsWide) / image.size.width, providers = sources.flatMap(\.providers).map(\.provider)
        return stride(from: 11.5, to: image.size.width - 6, by: 15).map { x in
            let dot = rgb(bitmap.colorAt(x: Int(x * scale), y: bitmap.pixelsHigh / 2))
            func distance(_ provider: String) -> CGFloat { zip(dot, rgb(providerBrandColor(provider))).map { abs($0 - $1) }.reduce(0, +) }
            return providers.min { distance($0) < distance($1) } ?? ""
        }
    }

    func tricks(_ tile: PetTile) -> [String: Any] {
        ActivityPetsView.reducesMotion = { UserDefaults.standard.bool(forKey: "still") }
        if UserDefaults.standard.bool(forKey: "live") {       // left to its own timer
            let view = ActivityPetsView(frame: .zero), deadline = Date().addingTimeInterval(10)
            view.tiles = [tile]
            while view.doing == nil, Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1)) }
            return ["live": view.doing != nil]
        }
        var shown: [String: Any] = ["seen": ActivityPetsView(frame: .zero).watch(tile, 5000)]
        guard tile.instance.status == "working" else {
            guard UserDefaults.standard.bool(forKey: "squares"), let pet = tile.pet, let tricks = PetTricks(of: pet) else { return shown }
            shown["usual"] = ActivityPetsView.flaws(ActivityPetsView.decodedSprite(at: pet.spritesheetURL)!, frame: NSSize(width: 192, height: 208), square: 4)
            shown["tricks"] = ActivityPetsView.flaws(tricks.sheet, frame: tricks.frame, square: 2)
            shown["uneven"] = ActivityPetsView(frame: .zero).uneven(tile)
            return shown
        }
        func shows(_ instance: ProviderActivityInstance, _ sessions: [SessionMark]) -> (ActivityPetsView) -> Void {
            { $0.tiles = [PetTile(instance: instance, pet: tile.pet, sessions: sessions, sourceKey: tile.sourceKey)] }
        }
        let more = tile.sessions + [SessionMark(hex: "#000000", busy: true)]
        let changes: [String: (ActivityPetsView) -> Void] = [
            "another starts": shows(tile.instance, more),
            "one waits for you": shows(Self.waitingSourceInstance(name: "", title: ""), more),
            "the gateway goes": shows(Self.needsLoginPlaceholder(gateway: "", title: ""), []),
            "its session ends": shows(tile.instance, Array(more.suffix(1))),
            "all end": shows(Self.idleSourceInstance(name: ""), []),
            "he goes and comes back": { $0.tiles = []; $0.tiles = [tile] },
            "Reduce Motion goes on": { _ in ActivityPetsView.reducesMotion = { true } }]
        shown["plays on"] = changes.filter { ActivityPetsView(frame: .zero).keepsPlaying(tile, after: $0.value) }.map(\.key)
        shown["together"] = ActivityPetsView(frame: .zero).together(tile)
        shown["untidy"] = ActivityPetsView(frame: .zero).untidy(tile)
        return shown
    }

    func report(_ rows: [QuotaProvider]) -> [String: Any] {
        NSStatusBar.system.removeStatusItem(statusItem)       // nor any dots in its menu bar
        sources = [sourceQuota(for: .hermes, result: .success(QuotaPayload(generatedAt: "", providers: rows)))]
        updateStatusItem()
        activating = [.hermes]                    // draws no pet on this Mac's screen
        pollHermesActivity()
        let deadline = Date().addingTimeInterval(15)
        while hermesPollInFlight, Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        activating = []
        let tile = buildSourcePetTiles(localSessions: []).first
        activating = [.hermes]
        if let order = UserDefaults.standard.stringArray(forKey: "drag") { reorderProviders(.hermes, order) }
        func state(_ mark: SessionMark) -> String { mark.needsPermission ? "permission" : mark.needsInput ? "input" : "running" }
        return ["polled": hermesSessions.count,
                "order": sources.flatMap(\.providers).map(\.provider),
                "dots": dots(),
                "glowing": rows.map(\.provider).filter { providerActive(.hermes, $0) },
                "title": tile?.instance.title ?? "no pet",
                "points": (tile?.sessions ?? []).map { [$0.hex, state($0)] },
                "drawn": ActivityPetsView.points(tile?.sessions ?? []).map { [$0.mark.hex, state($0.mark), $0.count] as [Any] },
                "overflow": tile.map { ActivityPetsView(frame: .zero).overflow($0) } ?? [],
                "tricks": UserDefaults.standard.bool(forKey: "tricks") ? tricks(tile!) : [:],
                "inks": Dictionary(uniqueKeysWithValues: ["openrouter", "opencode", "anthropic", "openai-codex", "copilot", "antigravity", "other"].map { slug in
                    (slug, [rgb(providerBrandColor(slug)), rgb(ActivityPetsView.ink(on: providerBrandColor(slug)))])
                }),
                "pets": PetCatalog.installed().map { pet -> [Any] in
                    let sheet = NSImageRep(contentsOf: pet.spritesheetURL)
                    return [pet.id, pet.displayName, sheet?.pixelsWide ?? 0, sheet?.pixelsHigh ?? 0]
                }]
    }
}

@main
struct RunningSessionsTest {
    static func main() throws {
        _ = NSApplication.shared
        let paths = [AppDelegate.helperPath("hermes-desktop-quotas"), CommandLine.arguments[1]].map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        guard paths[0].hasPrefix(paths[1]) else { print("not the test's home:", paths); exit(3) }
        method_exchangeImplementations(class_getClassMethod(UserDefaults.self, #selector(getter: UserDefaults.standard))!,
                                       class_getClassMethod(UserDefaults.self, #selector(getter: UserDefaults.inTestHome))!)
        let rows = try JSONDecoder().decode([QuotaProvider].self, from: FileHandle.standardInput.readDataToEndOfFile())
        let result = AppDelegate().report(rows)
        print(String(data: try JSONSerialization.data(withJSONObject: result), encoding: .utf8)!)
        exit(0)
    }
}
"""


def row(slug, left=60):
    window = dict(label="Weekly", remaining_percent=left, scope="account", window_seconds=604800,
                  window_id="primary", resets_at="2099-10-04T23:45:14Z", warning=False)
    return dict(provider=slug, label=slug, status="ok", windows=[window], details=[])


def session(provider, vendor="anthropic", **waiting):
    return dict(is_active=True, provider=provider, providers=[vendor] if vendor else [], **waiting)


class RunningSessionsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        source = (ROOT / "menubar/ProviderQuotaMenuBar.swift").read_text()
        cls.build = tempfile.TemporaryDirectory(prefix="running-sessions-")
        contents = Path(cls.build.name) / "Test.app/Contents"
        contents.joinpath("MacOS").mkdir(parents=True)
        shutil.copytree(ROOT / "pets", contents / "Resources/pets")      # as both installers do
        swift, cls.binary = Path(cls.build.name) / "Test.swift", contents / "MacOS/running-sessions-test"
        swift.write_text(source[:source.index("@main\nstruct ProviderQuotaMenuBarApp")] + HARNESS)
        build = subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-framework", "AppKit", str(swift), "-o", str(cls.binary)],
                               capture_output=True, text=True, timeout=300)
        if build.returncode:
            raise AssertionError(build.stdout + build.stderr)

    @classmethod
    def tearDownClass(cls):
        cls.build.cleanup()

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="running-sessions-home-")
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.env = {k: v for k, v in os.environ.items() if k != "HERMES_HOME"}

    def app(self, rows, sessions, **settings):
        """What the app shows once it has polled a gateway with these sessions."""
        helper = self.home / ".local/bin/hermes-desktop-quotas"
        helper.parent.mkdir(parents=True, exist_ok=True)
        (self.home / "activity.json").write_text(json.dumps({"sessions": sessions}))
        helper.write_text(f"#!/bin/sh\n[ \"$1\" = --activity ] && cat '{self.home}/activity.json'\n")
        helper.chmod(0o755)
        settings = {"gatewayEnabled.hermes": "YES", **settings}
        result = subprocess.run([str(self.binary), str(self.home), *(a for k, v in settings.items() for a in (f"-{k}", v))],
                                env={**self.env, "CFFIXED_USER_HOME": str(self.home)}, input=json.dumps(rows),
                                capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return json.loads(result.stdout)

    def test_a_session_glows_the_dot_of_the_account_it_runs_on(self):
        shown = self.app([row("openrouter"), row("claude-home"), row("claude-work")], [session("claude-work")])
        self.assertEqual(shown["glowing"], ["claude-work"])          # claude-home has the same colour
        self.assertEqual(shown["points"], [[CLAUDE, "running"]])
        self.assertEqual(shown["title"], "1 agent running")

    def test_every_session_gets_a_point_in_its_providers_colour(self):
        shown = self.app([row("openrouter"), row("claude-home"), row("claude-work")],
                         [session("claude-home"), session("openrouter"), session("claude-work"), session("claude-home")])
        self.assertEqual(shown["glowing"], ["openrouter", "claude-home", "claude-work"])
        # In the order the providers are listed, so a colour keeps its place in the row.
        self.assertEqual(shown["points"], [[ROUTER, "running"], [CLAUDE, "running"], [CLAUDE, "running"], [CLAUDE, "running"]])
        self.assertEqual([count for _, _, count in shown["drawn"]], [1, 1, 1, 1])

    def test_more_sessions_than_fit_become_one_numbered_point_per_provider(self):
        rows = [row("openrouter"), row("claude-home"), row("claude-work")]
        nine = [session("claude-home"), session("openrouter"), session("claude-work")] * 3
        shown = self.app(rows, nine)
        self.assertEqual((len(shown["points"]), shown["drawn"]), (9, [[ROUTER, "running", 3], [CLAUDE, "running", 6]]))
        # The ones waiting for you stay apart from the running ones, so their badge shows.
        waiting = [session("claude-work", needs_permission=True), session("openrouter", needs_input=True), session("claude-home", needs_permission=True)]
        self.assertEqual(self.app(rows, waiting + nine)["drawn"],
                         [[ROUTER, "running", 3], [ROUTER, "input", 1], [CLAUDE, "running", 6], [CLAUDE, "permission", 2]])

    def test_too_many_points_even_so_become_one_per_colour_with_its_badge(self):
        rows = [row("openrouter"), row("claude-work"), row("openai-codex")]
        sessions = [session(slug, **waiting) for slug in ("openrouter", "claude-work", "openai-codex")
                    for waiting in ({}, {}, {"needs_input": True})] + [session("claude-work", needs_permission=True)]
        self.assertEqual(self.app(rows, sessions)["drawn"],
                         [[ROUTER, "input", 3], [CLAUDE, "permission", 4], [CODEX, "input", 3]])

    def test_the_points_and_their_badges_stay_inside_the_tile(self):
        rows = [row("openrouter"), row("claude-work"), row("openai-codex")]
        for name, sessions in {
                "one": [session("claude-work", needs_input=True)],
                "four": [session("claude-work")] * 3 + [session("claude-work", needs_permission=True)],
                "numbered": [session("openrouter")] * 3 + [session("claude-work")] * 3 + [session("openai-codex", needs_input=True)] * 3,
                "two digits": [session("openrouter")] * 12 + [session("claude-work")] * 12 + [session("openai-codex", needs_input=True)] * 12}.items():
            with self.subTest(name):
                left, right = self.app(rows, sessions)["overflow"]
                self.assertLessEqual(max(left, right), 0)

    def test_the_title_says_what_the_sessions_wait_for(self):
        typing, asking = {"needs_input": True}, {"needs_permission": True}
        for waiting, title in (([typing], "1 session needs your input"), ([asking] * 2, "2 sessions need your permission"),
                               ([asking, typing, typing], "3 sessions need you")):
            with self.subTest(title):
                sessions = [session("claude-work"), *(session("claude-work", **what) for what in waiting)]
                self.assertEqual(self.app([row("claude-work")], sessions)["title"], title)

    def test_the_number_reads_on_every_providers_colour(self):
        def luminance(rgb):
            linear = [c / 12.92 if c <= 0.03928 else ((c + 0.055) / 1.055) ** 2.4 for c in rgb]
            return sum(weight * c for weight, c in zip((0.2126, 0.7152, 0.0722), linear))
        inks = self.app([], [])["inks"]
        for provider, colours in inks.items():
            dark, light = sorted(map(luminance, colours))
            self.assertGreater((light + 0.05) / (dark + 0.05), 3, provider)
        # It's white wherever that reads, so only the light sky blue gets a dark one.
        self.assertEqual([provider for provider, (_, ink) in inks.items() if luminance(ink) < 0.5], ["opencode"])

    def test_the_colour_is_the_provider_in_use_not_the_models_maker(self):
        shown = self.app([row("openrouter"), row("claude-work")], [session("openrouter", vendor="anthropic")])
        self.assertEqual((shown["glowing"], shown["points"]), (["openrouter"], [[ROUTER, "running"]]))

    def test_a_provider_the_gateway_does_not_list_shows_nothing(self):
        shown = self.app([row("anthropic"), row("claude-work"), row("openrouter")],
                         [session("claude-home"), session("openai-codex", vendor="openai-codex")])
        self.assertEqual((shown["polled"], shown["glowing"], shown["points"]), (2, [], []))

    def test_a_session_whose_account_is_not_known_yet_has_a_point_but_glows_neither(self):
        shown = self.app([row("claude-home"), row("claude-work")], [session("")])
        self.assertEqual((shown["glowing"], shown["points"]), ([], [[CLAUDE, "running"]]))

    def test_a_session_waiting_for_you_keeps_its_point_without_a_glow(self):
        shown = self.app([row("claude-work"), row("openrouter")],
                         [session("claude-work", needs_input=True), session("openrouter", needs_permission=True)])
        self.assertEqual((shown["glowing"], shown["points"]), ([], [[CLAUDE, "input"], [ROUTER, "permission"]]))

    def test_a_hidden_or_exhausted_provider_lights_no_point(self):
        shown = self.app([row("claude-work"), row("openrouter", left=0)], [session("claude-work"), session("openrouter")],
                         **{"menuBarHidden.hermes:claude-work": "YES"})
        self.assertEqual(shown["points"], [])

    def test_the_dots_glow_with_the_pet_off(self):
        shown = self.app([row("claude-work")], [session("claude-work")], **{"petEnabled.hermes": "NO"})
        self.assertEqual((shown["title"], shown["glowing"]), ("no pet", ["claude-work"]))

    def test_nothing_is_polled_with_hermes_off(self):
        self.assertEqual(self.app([row("claude-work")], [session("claude-work")], **{"gatewayEnabled.hermes": "NO"})["polled"], 0)

    def test_a_drag_moves_the_dots_and_outlives_a_relaunch(self):
        rows = [row("openrouter"), row("claude-work"), row("openai-codex")]
        self.assertEqual(self.app(rows, [])["dots"], ["openrouter", "claude-work", "openai-codex"])
        dragged = ["openai-codex", "openrouter", "claude-work"]
        shown = self.app(rows, [], drag="(openai-codex, openrouter, claude-work)")
        self.assertEqual((shown["order"], shown["dots"]), (dragged, dragged))
        # Relaunched, with a provider the drag never saw.
        self.assertEqual(self.app([row("claude-home"), *rows], [])["order"], [*dragged, "claude-home"])

    GAMES = {"bat", "keep-up", "chase", "circles", "pounce", "catch"}
    ALONE = {"pee", "scratch", "yawn", "stretch", "tail", "roll-over"}
    COLOURS = ["openrouter", "claude-work", "openai-codex", "opencode", "copilot", "antigravity"]

    def tricks(self, sessions, **settings):
        return self.app([row(slug) for slug in self.COLOURS], sessions, tricks="YES", **settings)["tricks"]

    def test_kotaro_does_every_trick_before_any_comes_again(self):
        for sessions, tricks in (([session("claude-work")], self.GAMES | self.ALONE),     # plays with the point of the session
                                 ([], self.ALONE | {"nap"})):                              # nothing to play with, time to sleep
            with self.subTest(sessions=len(sessions)):
                seen = self.tricks(sessions)["seen"]
                self.assertEqual(set(seen), tricks)
                for start in range(0, len(seen) - len(tricks) + 1, len(tricks)):
                    self.assertEqual(set(seen[start:start + len(tricks)]), tricks)

    def test_kotaro_stops_for_a_session_that_waits_for_you(self):
        self.assertEqual(self.tricks([session("claude-work"), session("openrouter", needs_input=True)]), {"seen": []})
        # In the middle of a game, only one more session starting leaves him to it.
        self.assertEqual(self.tricks([session("claude-work")])["plays on"], ["another starts"])

    def test_kotaro_does_no_tricks_with_reduce_motion_on(self):
        self.assertEqual(self.tricks([session("claude-work")], still="YES")["seen"], [])

    def test_kotaro_starts_within_seconds_on_his_own(self):
        self.assertTrue(self.tricks([session("claude-work")], live="YES")["live"])

    def test_the_points_kotaro_plays_with_stay_in_the_tile_and_go_back_to_their_places(self):
        for name, sessions, together in (
                ("one", [session("claude-work")], 1),
                ("four", [session("openrouter")] + [session("claude-work")] * 3, 4),
                ("two digits", [session(slug) for slug in self.COLOURS[:3]] * 12, 3),
                ("six colours", [session(slug) for slug in self.COLOURS], 4)):     # the fifth wouldn't be home in time
            with self.subTest(name):
                shown = self.tricks(sessions)
                self.assertEqual((shown["untidy"], shown["together"]), ([], together))

    def test_kotaro_is_pixel_art_in_his_shirt(self):
        shown = self.tricks([], squares="YES")
        self.assertEqual((shown["usual"], shown["tricks"]), ([], []))      # 48 x 52 squares a frame, each one colour
        self.assertEqual(shown["uneven"], [])                              # and all of one size on the screen

    def test_tricks_that_do_not_fit_their_sheet_are_left_out(self):
        mine = self.home / ".hermes/pets/kotaro"
        shutil.copytree(ROOT / "pets/kotaro", mine)
        good = {"name": "good", "frames": [0, 1]}
        bad = [{"name": "no frames", "frames": []}, {"name": "past the end", "frames": [0, 100000]}, {"name": "before it", "frames": [-1]},
               {"name": "no point", "frames": [0, 1], "ball": [[48, 117]]}, {"name": "half a point", "frames": [0], "ball": [[48]]}]
        for tricks, seen in (({"frame": [96, 104], "tricks": [*bad, good]}, {"good"}), ({"frame": [0, 0], "tricks": [good]}, set()), ("nonsense", set())):
            with self.subTest(tricks):
                (mine / "tricks.json").write_text(json.dumps(tricks))
                self.assertEqual(set(self.tricks([])["seen"]), seen)
        # Trains so long that the app can't count to their end.
        endless = [{"name": "endless", "frames": [0, 1], "ball": [[48, 117], [48, 90]], "train": train} for train in (2 ** 63 - 1, -2 ** 63)]
        (mine / "tricks.json").write_text(json.dumps({"frame": [96, 104], "tricks": [good, *endless]}))
        self.assertEqual(set(self.tricks([session("openrouter"), session("claude-work"), session("openai-codex")])["seen"]), {"good"})

    def test_a_copy_of_kotaro_without_tricks_does_the_apps(self):
        mine = self.home / ".hermes/pets/kotaro"
        shutil.copytree(ROOT / "pets/kotaro", mine, ignore=shutil.ignore_patterns("tricks.*"))
        self.assertEqual(set(self.tricks([])["seen"]), self.ALONE | {"nap"})
        # One that looks different would turn into the app's Kotaro for every trick.
        sheet = mine / "spritesheet.webp"
        sheet.write_bytes(sheet.read_bytes() + b"\0")
        shown = self.app([], [], tricks="YES")
        self.assertEqual((shown["tricks"]["seen"], shown["pets"]), ([], [["kotaro", "Kotaro", 8 * 192, 9 * 208]]))

    def test_kotaro_comes_with_the_app(self):
        # A sheet is 8 frames across and 9 animations down, 192 x 208 each.
        self.assertEqual(self.app([], [])["pets"], [["kotaro", "Kotaro", 8 * 192, 9 * 208]])
        # One of the same name in your own pets folder is yours to change.
        mine = self.home / ".hermes/pets/kotaro"
        shutil.copytree(ROOT / "pets/kotaro", mine)
        (mine / "pet.json").write_text(json.dumps({"id": "kotaro", "displayName": "Mine"}))
        self.assertEqual([name for _, name, *_ in self.app([], [])["pets"]], ["Mine"])


class InstallersTests(unittest.TestCase):
    def test_both_put_the_apps_own_pets_in_it_before_signing_it(self):
        for installer, copy, sign in (("install-menubar.sh", 'cp -R "$service_home/pets" "$app_target/Contents/Resources/"', "codesign "),
                                      ("Formula/provider-quotas.rb", '(app/"Contents/Resources").install "pets"', 'system "codesign"')):
            with self.subTest(installer):
                steps = [line.strip() for line in (ROOT / installer).read_text().splitlines()]
                self.assertIn(copy, steps[:next(i for i, step in enumerate(steps) if step.startswith(sign))])


if __name__ == "__main__":
    unittest.main()
