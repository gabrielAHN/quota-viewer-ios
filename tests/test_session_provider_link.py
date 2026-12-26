"""Which provider row a gateway session lights: the one it runs on, not a look-alike."""
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "menubar/ProviderQuotaMenuBar.swift").read_text()


def section(start, end):
    begin = SOURCE.index(start)
    return SOURCE[begin:SOURCE.index(end, begin)]


PROGRAM = "import Foundation\n" + section("struct GatewaySession: Equatable {", "struct PetTile: Equatable {") + """
struct QuotaProvider { let provider: String }
final class Harness {
""" + section("    static func normalizedProvider(", "    static func providerLabel(") + section(
    "    static func linkedProviders(", "    private func providerBrandColor(") + """}
let rows = ["openrouter", "claude-home", "claude-work", "openai-codex", "copilot"].map(QuotaProvider.init)
var failures: [String] = []
func check(_ provider: String, _ vendor: String, _ expected: [String], _ what: String, on gateway: [QuotaProvider] = rows) {
    let session = GatewaySession(provider: provider, vendor: vendor, state: .running)
    let linked = Harness.linkedProviders(session, in: gateway).map(\\.provider)
    if linked != expected { failures.append("\\(what): \\(linked)") }
}
check("claude-work", "anthropic", ["claude-work"], "one Claude account never lights the other")
check("claude-home", "anthropic", ["claude-home"], "one Claude account never lights the other")
check("copilot-acp", "anthropic", ["copilot"], "a Claude model served by Copilot runs on Copilot")
check("openrouter", "openrouter", ["openrouter"], "OpenRouter")
check("", "openai-codex", ["openai-codex"], "a starting turn takes its model's vendor")
check("", "anthropic", ["claude-home", "claude-work"], "an unnamed Claude session could be on any account")
check("anthropic", "anthropic", ["claude-home", "claude-work"], "the vendor's own slug")
check("bedrock", "anthropic", [], "a provider this gateway doesn't list")
check("claude-other", "anthropic", [], "a Claude account this gateway doesn't list")
check("claude-other", "anthropic", ["anthropic"], "a gateway with one row for all of Claude", on: [QuotaProvider(provider: "anthropic")])
let mixed = ["anthropic", "claude-work"].map(QuotaProvider.init)
check("claude-home", "anthropic", [], "a hidden account is not the vendor's own login", on: mixed)
check("anthropic", "anthropic", ["anthropic"], "the vendor's own login beside a named account", on: mixed)
check("", "anthropic", ["anthropic", "claude-work"], "an unnamed session beside a named account", on: mixed)
check("", "", [], "nothing known")
if failures.isEmpty { print("PASS") } else { print("FAIL: \\(failures)"); exit(1) }
"""


class SessionProviderLinkTests(unittest.TestCase):
    def test_a_session_links_only_to_the_provider_it_runs_on(self):
        with tempfile.TemporaryDirectory(prefix="session-link-") as temp:
            swift, binary = Path(temp) / "main.swift", Path(temp) / "link"
            swift.write_text(PROGRAM)
            build = subprocess.run(["xcrun", "swiftc", str(swift), "-o", str(binary)], capture_output=True, text=True)
            self.assertEqual(build.returncode, 0, build.stderr)
            run = subprocess.run([str(binary)], capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)


if __name__ == "__main__":
    unittest.main()
