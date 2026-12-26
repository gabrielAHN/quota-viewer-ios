"""Dragging a provider row: the real list and row button, driven by posted mouse events."""
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "menubar/ProviderQuotaMenuBar.swift").read_text()


def section(start, end):
    begin = SOURCE.index(start)
    return SOURCE[begin:SOURCE.index(end, begin)]


PROGRAM = "import AppKit\n" + section("final class HoverRowView: NSView {", "final class HoverGlowSwitch: NSSwitch {") + """
struct QuotaProvider { let provider: String }
enum Order {
""" + section("    static func ordered(", "    private func reorderProviders(") + """}

final class Harness: NSObject {
    let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 360, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
    var clicks: [String] = [], drops: [[String]] = [], heldDuringDrag = false
    var list: ProviderListView!

    @objc func clicked(_ sender: NSButton) { clicks.append(sender.identifier!.rawValue) }

    // Rows as (name, height); a tall one stands for an expanded provider, its header on top.
    func build(_ rows: [(String, CGFloat)], movable: Int) {
        clicks = []; drops = []
        list = ProviderListView(rows: rows.map { name, height in
            let row = HoverRowView(frame: NSRect(x: 0, y: 0, width: 360, height: height))
            row.identifier = NSUserInterfaceItemIdentifier(name)
            let button = ProviderRowButton(frame: NSRect(x: 0, y: height - min(height, 26), width: 360, height: min(height, 26)))
            button.identifier = row.identifier
            button.target = self
            button.action = #selector(clicked)
            row.addSubview(button)
            return row
        }, movable: movable) { [weak self] in self?.drops.append($0) }
        window.contentView = list
        heights = Dictionary(uniqueKeysWithValues: rows)
    }
    var heights: [String: CGFloat] = [:]

    func mouse(_ type: NSEvent.EventType, _ y: CGFloat) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: 100, y: y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    // Press on a row's header, move by `dy` in small steps, let go.
    func press(_ name: String, moving dy: CGFloat, steps: Int = 20) {
        let row = list.subviews.first { $0.identifier?.rawValue == name }!
        let y = row.frame.maxY - 10
        for step in 1...steps where dy != 0 { NSApp.postEvent(mouse(.leftMouseDragged, y + dy * CGFloat(step) / CGFloat(steps)), atStart: false) }
        NSApp.postEvent(mouse(.leftMouseUp, y + dy), atStart: false)
        list.hitTest(NSPoint(x: 100, y: y))!.mouseDown(with: mouse(.leftMouseDown, y))   // as an open menu delivers it
        heldDuringDrag = ProviderListView.dragging
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    }

    var topDown: [String] { list.subviews.sorted { $0.frame.minY > $1.frame.minY }.map { $0.identifier!.rawValue } }
}

NSApplication.shared.setActivationPolicy(.prohibited)
let h = Harness()
CATransaction.flush()   // the new window takes its place now: until then macOS 26 hands posted events back shifted
var failures: [String] = []
func check(_ ok: Bool, _ what: String) { if !ok { failures.append("\\(what): drops \\(h.drops) clicks \\(h.clicks) rows \\(h.topDown)") } }
let rows: [(String, CGFloat)] = [("a", 50), ("b", 50), ("c", 50), ("hidden", 22)]

h.build(rows, movable: 3)
h.press("a", moving: -60)
check(h.drops == [["b", "a", "c", "hidden"]] && h.topDown == ["b", "a", "c", "hidden"], "a row dragged past its neighbour takes its place")
check(h.heldDuringDrag && !ProviderListView.dragging, "rebuilds wait until the row has settled")
check(h.clicks.isEmpty, "a drag is not a click")
check(h.list.subviews.last?.identifier?.rawValue == "a", "the dragged row floats over the others")
h.build(rows, movable: 3)
h.press("a", moving: -400)
check(h.drops == [["b", "c", "a", "hidden"]] && h.topDown == ["b", "c", "a", "hidden"], "shown rows stay above the hidden ones")
h.build(rows, movable: 3)
h.press("c", moving: 400)
check(h.drops == [["c", "a", "b", "hidden"]], "a row dragged to the top")
h.build(rows, movable: 3)
h.press("a", moving: -60, steps: 1)
check(h.drops == [["b", "a", "c", "hidden"]], "a flick, one move long")
h.build(rows, movable: 3)
h.press("b", moving: -20)
check(h.drops == [["a", "b", "c", "hidden"]] && h.topDown == ["a", "b", "c", "hidden"], "a short drag falls back into place")
h.build([("a", 50), ("open", 200), ("c", 50)], movable: 3)
h.press("open", moving: -40)
check(h.drops == [["a", "c", "open"]] && h.topDown == ["a", "c", "open"], "an expanded provider moves as one")
h.build([("a", 50), ("open", 200), ("c", 50)], movable: 3)
h.press("a", moving: -120)
check(h.drops == [["open", "a", "c"]] && h.topDown == ["open", "a", "c"], "past an expanded provider")
h.build(rows, movable: 3)
h.press("b", moving: 0)
h.press("b", moving: 3)
check(h.clicks == ["b", "b"] && h.drops.isEmpty, "a click, even a shaky one, still works the row")
h.build([("only", 50), ("hidden", 22)], movable: 1)
h.press("only", moving: -12)
check(h.clicks == ["only"] && h.drops.isEmpty, "nothing to reorder")

func ordered(_ slugs: [String], _ order: [String]) -> [String] { Order.ordered(slugs.map(QuotaProvider.init), by: order).map(\\.provider) }
check(ordered(["a", "b", "c"], []) == ["a", "b", "c"], "no saved order")
check(ordered(["a", "b", "new", "c"], ["c", "gone", "a", "b"]) == ["c", "a", "b", "new"], "a saved order with a provider gone and one added")
if failures.isEmpty { print("PASS") } else { print(failures.joined(separator: "\\n")); exit(1) }
"""


class ProviderReorderTests(unittest.TestCase):
    def test_rows_move_by_drag_and_still_click(self):
        with tempfile.TemporaryDirectory(prefix="provider-reorder-") as temp:
            swift, binary = Path(temp) / "main.swift", Path(temp) / "reorder"
            swift.write_text(PROGRAM)
            build = subprocess.run(["xcrun", "swiftc", str(swift), "-o", str(binary)], capture_output=True, text=True)
            self.assertEqual(build.returncode, 0, build.stderr)
            run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)


if __name__ == "__main__":
    unittest.main()
