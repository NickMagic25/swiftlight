"""Exercise SDK selection and cache isolation with stand-in native build tools.

The dispatcher uses the real C preprocessor with synthetic target macros.
Actual SDK compiler/linker acceptance is provided by the Xcode app build gates.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/bootstrap-dependencies.sh"

# Keep filesystem publication real while replacing downloads and expensive compilers.
TOOL = r'''
import hashlib, json, os
from pathlib import Path
import sys
name = Path(sys.argv[0]).name
args = sys.argv[1:]
root = Path(os.environ["SWIFTLIGHT_TEST_ROOT"])
with (root / "calls.jsonl").open("a") as log:
    log.write(json.dumps([name, args]) + "\n")
def write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(value)
if name == "shasum" and "-c" not in args:
    path = Path(args[-1])
    print(hashlib.sha256(path.read_bytes()).hexdigest() + "  " + str(path))
elif name == "xcrun":
    if "--show-sdk-path" in args: print("/mock-sdk/" + args[1])
    elif "--show-sdk-version" in args: print(os.environ.get("SWIFTLIGHT_TEST_SDK", "26.5"))
    elif "--find" in args: print("/mock-clang")
    elif args[0] == "lipo":
        end = args.index("-output")
        write(Path(args[end + 1]), "".join(Path(p).read_text() for p in args[2:end]))
elif name == "tar":
    if args[0] == "-xOf": print("Mock license")
    else:
        destination = Path(args[args.index("-C") + 1])
        version = Path(args[1]).name.removesuffix(".tar.gz")
        path = destination / version
        path.mkdir(parents=True, exist_ok=True)
        if version.startswith("openssl"):
            (path / "Configure").symlink_to(root / "bin/Configure")
            write(path / "providers/stores.inc", (root / "stores.inc").read_text())
elif name == "Configure":
    prefix = next(a.removeprefix("--prefix=") for a in args if a.startswith("--prefix="))
    write(Path.cwd() / "prefix", prefix)
    write(Path.cwd() / "target", args[0])
elif name == "make" and args == ["install_sw"]:
    prefix = Path((Path.cwd() / "prefix").read_text())
    target = (Path.cwd() / "target").read_text()
    for library in ["crypto", "ssl"]: write(prefix / f"lib/lib{library}.a", target + "\n")
    write(prefix / "include/openssl/configuration.h",
          "#define SWIFTLIGHT_TEST_CONFIGURATION " + json.dumps(prefix.name) + "\n")
    write(prefix / "include/openssl/opensslconf.h", "#include <openssl/configuration.h>\n")
    write(prefix / "include/openssl/evp.h", "Mock EVP header")
    write(prefix / "include/openssl/opensslv.h", '# define OPENSSL_VERSION_TEXT "OpenSSL 3.6.4 25 Aug 2026"\n')
elif name == "cmake":
    if "-S" in args:
        build = Path(args[args.index("-B") + 1])
        prefix = next(a.removeprefix("-DCMAKE_INSTALL_PREFIX=") for a in args if a.startswith("-DCMAKE_INSTALL_PREFIX="))
        write(build / "prefix", prefix)
    elif args[0] == "--install":
        prefix = Path((Path(args[1]) / "prefix").read_text())
        write(prefix / "lib/libopus.a", str(prefix) + "\n")
        write(prefix / "include/opus/opus.h", "Mock Opus header")
elif name == "curl":
    raise SystemExit("The bootstrap unexpectedly attempted a download")
'''


class BootstrapTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="swiftlight-bootstrap-test-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        (self.root / "scripts").mkdir()
        shutil.copyfile(SCRIPT, self.root / "scripts/bootstrap-dependencies.sh")
        # Bootstrap stages its verified OpenSSL for the host package's private bridge.
        host_scripts = self.root / "Packages/moonlight-apple-host/scripts"
        host_scripts.mkdir(parents=True)
        shutil.copy2(SCRIPT.parents[1] / "Packages/moonlight-apple-host/scripts/prepare-native.sh",
                     host_scripts / "prepare-native.sh")
        patches = self.root / "patches/openssl"
        patches.mkdir(parents=True)
        shutil.copyfile(SCRIPT.parents[1] / "patches/openssl/mobile-no-file-store.patch", patches / "mobile-no-file-store.patch")
        tvos_config = SCRIPT.parents[1] / "patches/openssl/tvos-targets.conf"
        if tvos_config.exists():
            shutil.copyfile(tvos_config, patches / tvos_config.name)
        (self.root / "stores.inc").write_text(
            "#ifndef STORE\n# error Macro STORE undefined\n#endif\n\n"
            'STORE("file", "yes", ossl_file_store_functions)\n'
            '#ifndef OPENSSL_NO_WINSTORE\nSTORE("org.openssl.winstore", "yes", ossl_winstore_store_functions)\n#endif\n')
        (self.root / "bin").mkdir()
        for name in ["python3", "shasum", "xcrun", "tar", "Configure", "make", "cmake", "curl"]:
            path = self.root / "bin" / name
            path.write_text(f"#!{sys.executable}\n" + TOOL)
            path.chmod(0o755)
        sources = self.root / ".build/dependency-sources"
        sources.mkdir(parents=True)
        for name in ["opus-1.5.2.tar.gz", "openssl-3.6.4.tar.gz"]:
            (sources / name).touch()
        self.environment = dict(os.environ, PATH=f"{self.root / 'bin'}:{os.environ['PATH']}",
                                SWIFTLIGHT_TEST_ROOT=str(self.root))

    def bootstrap(self, *args, success=True):
        result = subprocess.run(["/bin/bash", str(self.root / "scripts/bootstrap-dependencies.sh"), *args],
                                env=self.environment, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0 if success else 2, result.stdout + result.stderr)
        return result

    def calls(self, name):
        return [args for tool, args in map(json.loads, (self.root / "calls.jsonl").read_text().splitlines())
                if tool == name]

    def assert_dispatch(self, include, *, family, arch, simulator, ios, tv, succeeds=True):
        compiler = shutil.which("clang")
        if compiler is None:
            self.skipTest("A C preprocessor is required to verify generated target dispatch")
        target = self.root / "preprocessor-target"
        target.mkdir(exist_ok=True)
        (target / "TargetConditionals.h").write_text(
            f"#define TARGET_OS_SIMULATOR {int(simulator)}\n"
            f"#define TARGET_OS_IOS {int(ios)}\n#define TARGET_OS_TV {int(tv)}\n")
        macro = {"arm64": "__aarch64__", "x86_64": "__x86_64__"}.get(arch, "SWIFTLIGHT_UNKNOWN_ARCH")
        # -undef removes the build host's architecture. Only the simulated target
        # macros choose a slice; no tvOS/iOS SDK or linker is involved here.
        result = subprocess.run([compiler, "-E", "-P", "-x", "c", "-undef", "-D" + macro + "=1",
                                 "-I", str(target), "-I", str(include), "-"],
                                input="#include <openssl/configuration.h>\nSWIFTLIGHT_TEST_CONFIGURATION\n",
                                capture_output=True, text=True)
        if succeeds:
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), json.dumps(f"{family}-{arch}"),
                             "Generated dispatcher selected another OS/architecture's configuration")
        else:
            self.assertNotEqual(result.returncode, 0, "Unsupported target silently received another platform's header")

    def assert_all_mobile_headers_dispatch(self, include):
        for os_family, tv in [("ios", False), ("tvos", True)]:
            for simulator, architectures in [(False, ["arm64"]), (True, ["arm64", "x86_64"])]:
                family = os_family + ("-simulator" if simulator else "")
                for arch in architectures:
                    with self.subTest(family=family, arch=arch, overlap=False):
                        self.assert_dispatch(include, family=family, arch=arch, simulator=simulator,
                                             ios=not tv, tv=tv)
                    if tv:
                        # Defensive overlap: TV must take priority even if a
                        # surrounding header defines both family macros.
                        with self.subTest(family=family, arch=arch, overlap=True):
                            self.assert_dispatch(include, family=family, arch=arch, simulator=simulator,
                                                 ios=True, tv=True)

    def test_invalid_selection_stops_before_dependency_preparation(self):
        self.assertIn("Unsupported", self.bootstrap("--platform", "watchos", success=False).stderr)
        self.assertFalse((self.root / "calls.jsonl").exists())
        self.assertIn("Usage", self.bootstrap("--platform", success=False).stderr)

    def test_clean_mobile_bootstrap_publishes_shared_licenses_without_macos_build(self):
        self.bootstrap("--platform", "ios")
        output = self.root / ".build/dependencies"
        self.assertFalse((output / "lib/libcrypto.a").exists())
        for name in ["OpenSSL.txt", "Opus.txt"]:
            shared = output / "licenses" / name
            self.assertEqual(shared.read_text(), "Mock license\n")
            self.assertEqual(shared.read_text(), (output / "ios/licenses" / name).read_text())
        # Notices are packaging inputs and must be restored even on a cache hit.
        shutil.rmtree(output / "licenses")
        self.bootstrap("--platform", "ios")
        self.assertEqual(len(self.calls("Configure")), 1)
        for name in ["OpenSSL.txt", "Opus.txt"]:
            self.assertEqual((output / "licenses" / name).read_text(), "Mock license\n")

    def test_device_and_simulator_archives_and_headers_stay_separate(self):
        self.bootstrap("--platform", "ios")
        self.bootstrap("--platform", "ios-simulator")
        output = self.root / ".build/dependencies"
        device = (output / "ios/lib/libcrypto.a").read_text()
        simulator = (output / "ios-simulator/lib/libcrypto.a").read_text()
        self.assertEqual(device, "ios64-xcrun\n")
        self.assertEqual(simulator, "iossimulator-arm64-xcrun\niossimulator-x86_64-xcrun\n")
        self.assertFalse((output / "lib/libcrypto.a").exists())
        for family in ["ios-arm64", "ios-simulator-arm64", "ios-simulator-x86_64"]:
            self.assertTrue((output / f"mobile/include/openssl/configuration-{family}.h").is_file())
        self.assertIn("TARGET_OS_SIMULATOR", (output / "mobile/include/openssl/configuration.h").read_text())
        # The host package receives the same mobile headers and no library of its own.
        host = self.root / "Packages/moonlight-apple-host/.build/native"
        self.assertEqual((host / "ios/include/openssl/configuration.h").read_text(),
                         (output / "mobile/include/openssl/configuration.h").read_text())
        self.assertTrue((host / "ios/include/openssl/configuration-ios-arm64.h").is_file())
        self.assertFalse((host / "ios/lib").exists())
        self.assertFalse((host / "macos").exists())
        self.assertEqual(len(self.calls("Configure")), 3)
        for args in self.calls("Configure"):
            for option in ["no-shared", "no-stdio", "no-posix-io", "no-ui-console", "no-autoload-config", "no-module", "--with-rand-seed=getrandom"]:
                self.assertIn(option, args)

    def test_mobile_patch_changes_cache_without_patching_macos_source(self):
        self.bootstrap()
        # The host package links the same macOS build; bootstrap never builds a second OpenSSL.
        host = self.root / "Packages/moonlight-apple-host/.build/native/macos"
        self.assertEqual((host / "lib/libcrypto.a").read_bytes(),
                         (self.root / ".build/dependencies/lib/libcrypto.a").read_bytes())
        self.assertTrue((host / "include/openssl/evp.h").is_file())
        sources = self.root / ".build/dependency-sources"
        original = (self.root / "stores.inc").read_text()
        self.assertEqual((sources / "openssl-3.6.4/providers/stores.inc").read_text(), original)
        self.bootstrap("--platform", "ios")
        mobile = sources / "ios-arm64/openssl-3.6.4/providers/stores.inc"
        self.assertNotIn('STORE("file",', mobile.read_text())
        self.assertEqual((sources / "openssl-3.6.4/providers/stores.inc").read_text(), original)
        self.assertEqual(len(self.calls("Configure")), 2)
        patch = self.root / "patches/openssl/mobile-no-file-store.patch"
        patch.write_text(patch.read_text() + "\n")
        self.bootstrap("--platform", "ios")
        self.assertEqual(len(self.calls("Configure")), 3)
        self.assertNotIn('STORE("file",', mobile.read_text())
        self.assertEqual((sources / "openssl-3.6.4/providers/stores.inc").read_text(), original)

    def test_mobile_patch_mismatch_stops_before_publishing_a_completed_slice(self):
        patch = self.root / "patches/openssl/mobile-no-file-store.patch"
        patch.write_text(patch.read_text().replace('STORE("file",', 'STORE("unexpected",'))
        result = subprocess.run(["/bin/bash", str(self.root / "scripts/bootstrap-dependencies.sh"),
                                 "--platform", "ios"], env=self.environment, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("patch does not apply", result.stderr)
        self.assertEqual(self.calls("Configure"), [])
        self.assertFalse((self.root / ".build/dependencies/ios-arm64/.swiftlight-native-version").exists())
        self.assertFalse((self.root / ".build/dependencies/ios/lib/libcrypto.a").exists())

    def test_sdk_change_or_missing_crypto_invalidates_only_selected_slice(self):
        self.bootstrap("--platform", "ios")
        self.bootstrap("--platform", "ios")
        self.assertEqual(len(self.calls("Configure")), 1)
        self.environment["SWIFTLIGHT_TEST_SDK"] = "27.0"
        self.bootstrap("--platform", "ios")
        self.assertEqual(len(self.calls("Configure")), 2)
        (self.root / ".build/dependencies/ios-arm64/lib/libcrypto.a").unlink()
        self.bootstrap("--platform", "ios")
        self.assertEqual(len(self.calls("Configure")), 3)

    def test_tvos_sdk_selection_publication_and_host_staging_remain_distinct(self):
        self.bootstrap("--platform", "tvos")
        self.bootstrap("--platform", "tvos-simulator")
        output = self.root / ".build/dependencies"
        for family, arches, sdk in [("tvos", ["arm64"], "appletvos"),
                                     ("tvos-simulator", ["arm64", "x86_64"], "appletvsimulator")]:
            expected_opus = "".join(str(output / f"{family}-{arch}") + "\n" for arch in arches)
            self.assertEqual((output / f"{family}/lib/libopus.a").read_text(), expected_opus)
            configurations = {next(arg.removeprefix("--prefix=") for arg in args if arg.startswith("--prefix=")): args
                              for args in self.calls("Configure")}
            expected_crypto = "".join(configurations[str(output / f"{family}-{arch}")][0] + "\n" for arch in arches)
            self.assertEqual((output / f"{family}/lib/libcrypto.a").read_text(), expected_crypto)
            self.assertEqual((output / f"{family}/lib/libssl.a").read_text(), expected_crypto)
            for arch in arches:
                self.assertTrue((output / f"mobile/include/openssl/configuration-{family}-{arch}.h").is_file())
                args = configurations[str(output / f"{family}-{arch}")]
                expected_target = {"tvos-arm64": "tvos64-xcrun",
                                   "tvos-simulator-arm64": "tvossimulator-arm64-xcrun",
                                   "tvos-simulator-x86_64": "tvossimulator-x86_64-xcrun"}[f"{family}-{arch}"]
                self.assertEqual(args[0], expected_target)
                self.assertIn("--config=" + str(self.root / "patches/openssl/tvos-targets.conf"), args)
                self.assertEqual(args[args.index("-isysroot") + 1], "/mock-sdk/" + sdk)
                self.assertTrue(any(arg.endswith("=17.0") and "tvos" in arg for arg in args),
                                "OpenSSL must receive the tvOS deployment floor, not an iOS flag")
                for option in ["no-shared", "no-stdio", "no-posix-io", "no-ui-console", "no-autoload-config", "no-module", "--with-rand-seed=getrandom"]:
                    self.assertIn(option, args)
                cmake = next(call for call in self.calls("cmake") if "-S" in call and
                             "-DCMAKE_INSTALL_PREFIX=" + str(output / f"{family}-{arch}") in call)
                for option in ["-DCMAKE_SYSTEM_NAME=tvOS", "-DCMAKE_OSX_SYSROOT=/mock-sdk/" + sdk,
                               "-DCMAKE_OSX_ARCHITECTURES=" + arch, "-DCMAKE_OSX_DEPLOYMENT_TARGET=17.0"]:
                    self.assertIn(option, cmake)
            for license in ["Opus.txt", "OpenSSL.txt"]:
                self.assertEqual((output / f"{family}/licenses/{license}").read_text(), "Mock license\n")
        self.assertEqual(len(self.calls("Configure")), 3)
        self.assertFalse((output / "lib/libcrypto.a").exists())
        self.assertFalse((output / "ios/lib").exists())
        host = self.root / "Packages/moonlight-apple-host/.build/native"
        self.assertEqual((host / "ios/include/openssl/configuration.h").read_bytes(),
                         (output / "mobile/include/openssl/configuration.h").read_bytes())
        for family in ["tvos-arm64", "tvos-simulator-arm64", "tvos-simulator-x86_64"]:
            self.assertTrue((host / f"ios/include/openssl/configuration-{family}.h").is_file())
        self.assertFalse((host / "tvos").exists())
        self.assertFalse((host / "ios/lib").exists())
        self.assertFalse((host / "macos").exists())

    def test_generated_dispatcher_uses_tv_before_generic_simulator_or_ios(self):
        self.bootstrap("--platform", "ios")
        self.bootstrap("--platform", "ios-simulator")
        include = self.root / ".build/dependencies/mobile/include"
        # The generated dispatcher is unmodified production output. Stand-in TV
        # per-slice headers isolate its selection logic even before --platform TV
        # exists; their marker has the same shape as the mock native installer.
        for family in ["tvos-arm64", "tvos-simulator-arm64", "tvos-simulator-x86_64"]:
            (include / f"openssl/configuration-{family}.h").write_text(
                "#define SWIFTLIGHT_TEST_CONFIGURATION " + json.dumps(family) + "\n")
        self.assert_all_mobile_headers_dispatch(include)
        self.assert_dispatch(include, family="unsupported", arch="arm64", simulator=True, ios=False, tv=False, succeeds=False)
        self.assert_dispatch(include, family="unsupported", arch="x86_64", simulator=False, ios=False, tv=True, succeeds=False)

    def test_all_builds_all_families_and_published_dispatcher_survives_last_family(self):
        self.bootstrap("--platform", "all")
        output = self.root / ".build/dependencies"
        for family in ["ios", "ios-simulator", "tvos", "tvos-simulator"]:
            for library in ["crypto", "ssl", "opus"]:
                self.assertTrue((output / f"{family}/lib/lib{library}.a").is_file(), f"missing {family}/{library}")
        self.assertTrue((output / "lib/libcrypto.a").is_file())
        self.assertEqual(len(self.calls("Configure")), 7)
        self.assert_all_mobile_headers_dispatch(output / "mobile/include")
        self.assert_all_mobile_headers_dispatch(self.root / "Packages/moonlight-apple-host/.build/native/ios/include")

    def test_tvos_cache_republication_and_sdk_invalidation_do_not_rebuild_ios(self):
        self.bootstrap("--platform", "ios")
        self.bootstrap("--platform", "tvos")
        output = self.root / ".build/dependencies"
        ios_archive = (output / "ios/lib/libcrypto.a").read_bytes()
        ios_stamp = (output / "ios-arm64/.swiftlight-native-version").read_bytes()
        self.assertEqual(len(self.calls("Configure")), 2)
        # Published artifacts can be restored from a verified slice cache. Their
        # disappearance must not cause an unrelated iOS build or accept a missing
        # public product just because a private stamp exists.
        shutil.rmtree(output / "tvos/lib")
        (output / "mobile/include/openssl/configuration-tvos-arm64.h").unlink()
        self.bootstrap("--platform", "tvos")
        self.assertEqual(len(self.calls("Configure")), 2)
        self.assertTrue((output / "tvos/lib/libcrypto.a").is_file())
        self.assertTrue((output / "mobile/include/openssl/configuration-tvos-arm64.h").is_file())
        self.environment["SWIFTLIGHT_TEST_SDK"] = "27.0"
        self.bootstrap("--platform", "tvos")
        self.assertEqual(len(self.calls("Configure")), 3)
        (output / "tvos-arm64/lib/libcrypto.a").unlink()
        self.bootstrap("--platform", "tvos")
        self.assertEqual(len(self.calls("Configure")), 4)
        self.environment["SWIFTLIGHT_TEST_SDK"] = "26.5"
        self.bootstrap("--platform", "ios")
        self.assertEqual(len(self.calls("Configure")), 4)
        self.assertEqual((output / "ios/lib/libcrypto.a").read_bytes(), ios_archive)
        self.assertEqual((output / "ios-arm64/.swiftlight-native-version").read_bytes(), ios_stamp)
        configured = [next(arg.removeprefix("--prefix=") for arg in call if arg.startswith("--prefix="))
                      for call in self.calls("Configure")]
        self.assertEqual([Path(prefix).name for prefix in configured], ["ios-arm64", "tvos-arm64", "tvos-arm64", "tvos-arm64"])

    def test_tvos_target_overlay_hash_invalidates_selected_tv_slice_only(self):
        overlay = self.root / "patches/openssl/tvos-targets.conf"
        self.assertTrue(overlay.is_file(), "TV Configure targets must come from the repository-owned overlay")
        self.bootstrap("--platform", "ios")
        self.bootstrap("--platform", "tvos")
        self.bootstrap("--platform", "tvos-simulator")
        output = self.root / ".build/dependencies"
        self.assertEqual(len(self.calls("Configure")), 4)
        untouched = [output / "ios-arm64/.swiftlight-native-version", output / "ios/lib/libcrypto.a",
                     output / "tvos-simulator-arm64/.swiftlight-native-version",
                     output / "tvos-simulator-x86_64/.swiftlight-native-version",
                     output / "tvos-simulator/lib/libcrypto.a"]
        before = {path: path.read_bytes() for path in untouched}
        device_stamp = (output / "tvos-arm64/.swiftlight-native-version").read_bytes()
        overlay.write_text(overlay.read_text() + "\n")
        self.bootstrap("--platform", "tvos")
        self.assertEqual(len(self.calls("Configure")), 5)
        latest = self.calls("Configure")[-1]
        self.assertIn("--prefix=" + str(output / "tvos-arm64"), latest)
        self.assertNotEqual((output / "tvos-arm64/.swiftlight-native-version").read_bytes(), device_stamp)
        for path, contents in before.items():
            self.assertEqual(path.read_bytes(), contents, f"Selected TV-device overlay rebuild changed {path.name}")
        self.bootstrap("--platform", "ios")
        self.bootstrap("--platform", "tvos")
        self.assertEqual(len(self.calls("Configure")), 5,
                         "iOS must not depend on the TV overlay, and the rebuilt TV slice must hit its cache")


if __name__ == "__main__":
    unittest.main()
