"""Run the real rebuild script offline against synthetic source packages."""
import base64
import contextlib
import hashlib
import io
import json
from pathlib import Path
import runpy
import shutil
import tarfile
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]


def tarball(files):
    output = io.BytesIO()
    with tarfile.open(fileobj=output, mode="w:gz") as stream:
        for name, manifest in files.items():
            data = json.dumps(manifest).encode()
            info = tarfile.TarInfo("package/" + name)
            info.size = len(data)
            stream.addfile(info, io.BytesIO(data))
    return output.getvalue()


class RemovedPackageTests(unittest.TestCase):
    def rebuild(self, consumer=None, needs=None):
        """Rebuild with the fields `needs` in the manifest of `consumer`."""
        needs = needs or {"dependencies": {"cssesc": "^3.0.0"}}
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        for name in ("scripts", "vendor", "work"):
            (root / name).mkdir()
        script = root / "scripts/rebuild-security-npm.py"
        shutil.copy(ROOT / "scripts/rebuild-security-npm.py", script)
        sources = json.loads((ROOT / "vendor/npm-security-sources.json").read_text())
        downloads = {}
        for source in sources:
            name = source["name"]
            manifest = {"name": name, "version": source["version"], **(needs if name == consumer else {})}
            files = {"package.json": manifest}
            if name == "npm":
                files["node_modules/cssesc/package.json"] = {"name": "cssesc", "version": "3.0.0"}
                files["node_modules/other/package.json"] = {"name": "other", **(needs if consumer == "other" else {})}
            data = downloads[source["tarball"]] = tarball(files)
            source["integrity"] = "sha512-" + base64.b64encode(hashlib.sha512(data).digest()).decode()
        (root / "vendor/npm-security-sources.json").write_text(json.dumps(sources))
        with mock.patch("sys.argv", [str(script)]), \
                mock.patch("tempfile.tempdir", str(root / "work")), \
                mock.patch("urllib.request.urlopen", lambda url, timeout: io.BytesIO(downloads[url])), \
                contextlib.redirect_stdout(io.StringIO()):
            runpy.run_path(str(script), run_name="__main__")
        archive, = (root / "vendor").glob("*.tgz")
        with tarfile.open(archive) as stream:
            return stream.getnames()

    def test_removes_cssesc_when_nothing_needs_it(self):
        names = self.rebuild()
        self.assertIn("package/node_modules/postcss-selector-parser/package.json", names)
        self.assertFalse([name for name in names if "cssesc" in name])

    def test_rejects_a_replacement_package_that_needs_cssesc(self):
        dependencies = ("dependencies", "optionalDependencies", "peerDependencies")
        bundles = ("bundleDependencies", "bundledDependencies")
        cases = [{field: {"cssesc": "^3.0.0"}} for field in dependencies + bundles]
        cases += [{field: ["other", "cssesc"]} for field in dependencies + bundles]
        cases += [{field: value} for field in dependencies for value in (["cssesc@^3.0.0"], "other@1, cssesc@^3.0.0")]
        cases += [{field: True, "dependencies": {"cssesc": "^3.0.0"}} for field in bundles]
        for needs in cases:
            with self.subTest(needs), self.assertRaisesRegex(ValueError, "still has a consumer: node_modules/postcss-selector-parser/"):
                self.rebuild("postcss-selector-parser", needs)

    def test_accepts_forms_that_do_not_need_cssesc(self):
        cases = [{field: value} for field in ("bundleDependencies", "bundledDependencies") for value in (False, True, None, [], ["other"])]
        cases += [{"dependencies": value} for value in (None, "", ["@scope/cssesc@1", "cssesc-other@1"], "@scope/cssesc@1 cssesc-other")]
        cases += [{"devDependencies": {"cssesc": "^3.0.0"}}]
        for needs in cases:
            with self.subTest(needs):
                self.rebuild("postcss-selector-parser", needs)

    def test_rejects_a_form_that_npm_does_not_allow(self):
        for needs in ({"dependencies": True}, {"bundleDependencies": 1}, {"bundleDependencies": [{}]}):
            with self.subTest(needs), self.assertRaisesRegex(ValueError, "^Unsupported "):
                self.rebuild("postcss-selector-parser", needs)

    def test_rejects_an_original_bundled_package_that_needs_cssesc(self):
        with self.assertRaisesRegex(ValueError, "still has a consumer: node_modules/other/"):
            self.rebuild("other")


if __name__ == "__main__":
    unittest.main()
