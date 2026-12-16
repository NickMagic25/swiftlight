"""Exercise the real shell's argument construction without running native stages."""

import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "scripts" / "validate-transport-native.sh"
BASH = Path("/bin/bash")

# The collector preserves empty arguments too: each call starts with its argc,
# followed by that many NUL-terminated arguments. It never invokes its arguments.
STAGE_COLLECTOR = """stage() {
 printf '%s\\0' "$#"
 printf '%s\\0' "$@"
}
"""


def shell_prefix(source):
    """Keep the actual source through main-run, replacing only stage()'s body."""
    # This publication block follows both the old single call and the fixed
    # full/local conditional. Its cp statement distinguishes it from that branch.
    publication = re.search(
        r'^if \[\[ "\$scope" == local-only \]\]; then\n'
        r'(?=[ \t]+cp "\$run_dir/main-run\.stdout\.log")', source, re.MULTILINE)
    if publication is None:
        raise AssertionError("cannot locate the post-main-run publication boundary")
    prefix = source[:publication.start()]
    stage = re.search(r'^stage\(\) \{\n.*?^\}\n', prefix,
                      re.MULTILINE | re.DOTALL)
    if stage is None or len(re.findall(r'^stage\(\) \{', prefix, re.MULTILINE)) != 1:
        raise AssertionError("expected exactly one stage function to stub")
    if not re.search(r'^[ \t]*stage main-run ', prefix, re.MULTILINE):
        raise AssertionError("extraction must include actual main-run construction")
    return prefix[:stage.start()] + STAGE_COLLECTOR + prefix[stage.end():]


def stage_calls(output):
    fields = output.split(b"\0")
    if fields[-1] != b"":
        raise AssertionError("unterminated stage argument record")
    fields.pop()
    calls = []
    while fields:
        count = int(fields.pop(0))
        if count < 1 or len(fields) < count:
            raise AssertionError("invalid stage argument count")
        calls.append([field.decode("utf-8") for field in fields[:count]])
        del fields[:count]
    return calls


def run_prefix(source, arguments):
    """Execute only shell setup and an inert collector in a disposable root."""
    prefix = shell_prefix(source)
    with tempfile.TemporaryDirectory(prefix="swiftlight-native-shell-") as directory:
        root = Path(directory)
        scripts = root / "scripts"
        scripts.mkdir()
        probe = scripts / SCRIPT.name
        probe.write_text(prefix)
        process = subprocess.run(
            [str(BASH), str(probe), *arguments], cwd=root,
            env={"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C",
                 "SWIFTLIGHT_AUDIO_SMOKE": "0"},
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, timeout=10)
        return process, stage_calls(process.stdout)


@unittest.skipUnless(os.name == "posix" and BASH.is_file(), "/bin/bash is required")
class NativeShellArgumentsTests(unittest.TestCase):
    def assert_main_arguments(self, arguments, expected_extra):
        process, calls = run_prefix(SCRIPT.read_text(), arguments)
        self.assertEqual(process.returncode, 0, process.stderr.decode("utf-8"))
        self.assertEqual([call[0] for call in calls],
                         ["prepare", "main-compile", "main-run"])
        artifact = calls[1][1]
        self.assertEqual(Path(artifact).name, "validate")
        self.assertEqual(calls[2], ["main-run", artifact, artifact, *expected_extra])

    def test_default_full_supplies_no_empty_or_extra_argument(self):
        self.assert_main_arguments([], [])

    def test_local_only_supplies_exactly_its_selected_argument(self):
        self.assert_main_arguments(["--local-only"], ["--local-only"])


if __name__ == "__main__":
    unittest.main()
