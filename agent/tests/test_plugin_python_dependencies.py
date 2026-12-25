"""Every Omni Hermes plugin declares the third-party Python packages it imports.

Hermes 1.0 installs a plugin's `python_dependencies` into its own managed venv and nothing else, so a
package the plugin imports but does not declare is missing there (omni-bridge lost its capability
manifest to a missing `yaml` in the Hermes 1.0.4 test install on 2026-12-15). Older Hermes only warns
when a declared package is missing, so declaring is safe on every version.
"""
import pathlib
import re
import unittest

PLUGINS = pathlib.Path(__file__).resolve().parent.parent / "hermes" / "plugins"
# import name -> distribution name, for the third-party packages the plugins are known to use
THIRD_PARTY = {"yaml": "pyyaml", "playwright": "playwright"}


def declared(manifest: str) -> set[str]:
    m = re.search(r"^python_dependencies:\n((?:[ \t]+- .+\n)+)", manifest, re.M)
    names = [line.split("- ", 1)[1].strip().lower() for line in m.group(1).splitlines()] if m else []
    return {re.split(r"[<>=!~;\[ ]", n, maxsplit=1)[0] for n in names}   # a pin or marker is allowed


def imported(plugin: pathlib.Path) -> set[str]:
    names = set()
    for py in plugin.glob("*.py"):
        for mod in re.findall(r"^\s*(?:import|from)\s+([A-Za-z_]\w*)", py.read_text(), re.M):
            names.add(mod)
    return names


class PluginDependencies(unittest.TestCase):
    def test_third_party_imports_are_declared(self):
        checked = 0
        for manifest in sorted(PLUGINS.glob("*/plugin.yaml")):
            plugin = manifest.parent
            need = {THIRD_PARTY[n] for n in imported(plugin) if n in THIRD_PARTY}
            missing = need - declared(manifest.read_text())
            with self.subTest(plugin=plugin.name):
                self.assertFalse(missing, f"{plugin.name}/plugin.yaml must list {sorted(missing)} under python_dependencies")
            checked += 1
        self.assertGreater(checked, 0)

    def test_declared_parses_the_manifest_block(self):
        self.assertEqual(declared("name: x\npython_dependencies:\n  - PyYAML\n  - httpx\nprovides_tools:\n  - a\n"),
                         {"pyyaml", "httpx"})
        self.assertEqual(declared("name: x\n"), set())
        self.assertEqual(declared("python_dependencies:\n  - playwright==1.64.0\n  - pyyaml>=6; python_version>'3'\n"),
                         {"playwright", "pyyaml"})


if __name__ == "__main__":
    unittest.main()
