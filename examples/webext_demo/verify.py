"""Check a packaged example, including every byte in its distribution ZIP."""
import json
import re
from html.parser import HTMLParser
from pathlib import Path
import struct
import subprocess
import sys
from zipfile import ZipFile

root = Path(sys.argv[1] if len(sys.argv) > 1 else "_build/packages/webext").resolve()


def asset(name):
    p = (root / name).resolve()
    assert root in p.parents and p.is_file(), name
    return p


class Page(HTMLParser):
    def __init__(self):
        super().__init__()
        self.in_script = False
        self.refs = set()

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        assert not any(k.startswith("on") or k == "style" for k in attrs)
        assert tag != "style"
        if tag == "script":
            assert attrs["type"] == "module" and attrs["src"]
            self.in_script = True
        for k in ("src", "href"):
            if k in attrs:
                asset(attrs[k])
                self.refs.add(attrs[k])

    def handle_data(self, text):
        assert not self.in_script or not text.strip()

    def handle_endtag(self, tag):
        if tag == "script":
            self.in_script = False


m = json.loads(asset("manifest.json").read_text())
assert m["manifest_version"] == 3
assert m["content_security_policy"]["extension_pages"] == "script-src 'self' 'wasm-unsafe-eval'; object-src 'self';"
assert m["background"]["type"] == "module"
asset(m["background"]["service_worker"])
for key in ("permissions", "optional_permissions", "host_permissions"):
    assert isinstance(m[key], list)
for item in m["content_scripts"]:
    for name in item["js"]:
        asset(name)
assert m["web_accessible_resources"] == [
    {"matches": m["content_scripts"][0]["matches"], "resources": ["content.wasm"]}
]
for key in (16, 32, 48, 128):
    icon = m["icons"][str(key)]
    assert m["action"]["default_icon"][str(key)] == icon
    data = asset(icon).read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    assert struct.unpack(">II", data[16:24]) == (key, key)
for name in (m["action"]["default_popup"], m["side_panel"]["default_path"], m["options_ui"]["page"]):
    page = Page()
    page.feed(asset(name).read_text())
    page.close()
    stem = Path(name).stem
    assert {stem + ".boot.mjs", stem + ".css"} <= page.refs and not page.in_script
asset("host_bridge.mjs")
asset("effect.mjs")
asset("_locales/" + m["default_locale"] + "/messages.json")
for entry in ("background", "popup", "content", "sidepanel", "options"):
    asset(entry + ".mjs")
    asset(entry + ".boot.mjs")
    subprocess.run(["node", "-e", "new WebAssembly.Module(require('fs').readFileSync(process.argv[1]))",
                    asset(entry + ".wasm")], check=True)
files = {p.relative_to(root).as_posix() for p in root.rglob("*") if p.is_file()}
for name in files:
    if name.endswith((".mjs", ".js")):
        assert not re.search(r"""(?:\bfrom|\bimport\s*\(?)\s*["']effect(?:/|["'])""", asset(name).read_text()), name
        subprocess.run(["node", "--check", asset(name)], check=True)
with ZipFile(str(root) + ".zip") as archive:
    assert sorted(archive.namelist()) == sorted(files)
    for name in files:
        assert archive.read(name) == asset(name).read_bytes()
print(f"Verified {len(files)} extension files and ZIP")
