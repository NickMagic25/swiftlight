"""Semantic contract for the generated Swiftlight Xcode project and shared scheme.

Reads the project with macOS `plutil` and the scheme with the standard XML parser, and checks
behavior that a generator migration can silently change. Object identifiers are never assumed;
references are resolved through the project graph. SWIFTLIGHT_XCODEPROJ can point
to a second checkout for comparisons.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import unittest
import xml.etree.ElementTree as ElementTree


ROOT = Path(__file__).resolve().parents[2]
PROJECT = Path(os.environ.get("SWIFTLIGHT_XCODEPROJ", ROOT / "Swiftlight.xcodeproj"))
APP, UI_TESTS = "Swiftlight", "SwiftlightUITests"
NATIVE_FOLDERS = {"Sources/shared/SwiftlightApp", "Sources/desktop", "Sources/mobile", "Sources/tv"}
PACKAGE_OWNED = ("Packages/", "Sources/shared/SwiftlightCore", "Sources/shared/SwiftlightTransport",
                 "Sources/shared/CStreamBridge", "Sources/shared/SwiftlightVideo",
                 "Sources/shared/SwiftlightReplay")
PRODUCTS = {
    "SwiftlightCore": ".", "SwiftlightTransport": ".", "SwiftlightVideo": ".",
    "MoonlightControllerCore": "Packages/moonlight-apple-controllers",
    "MoonlightAppleControllers": "Packages/moonlight-apple-controllers",
    "MoonlightGameStreamHost": "Packages/moonlight-apple-host",
    "MoonlightGameStreamDiscovery": "Packages/moonlight-apple-host",
}
LICENSES = {"Swiftlight.txt", "MoonlightAppleVideo.txt", "PyroWave.txt", "moonlight-common-c.txt",
            "enet.txt", "nanors.txt", "OpenSSL.txt", "Opus.txt"}
APP_SETTINGS = {
    "SDKROOT": "auto",
    "SUPPORTED_PLATFORMS": "appletvos appletvsimulator iphoneos iphonesimulator macosx",
    "SUPPORTS_MACCATALYST": "NO",
    "SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD": "NO",
    "PRODUCT_BUNDLE_IDENTIFIER": "net.edrisil.swiftlight",
    "IPHONEOS_DEPLOYMENT_TARGET": "17.0",
    "TVOS_DEPLOYMENT_TARGET": "17.0",
    "TARGETED_DEVICE_FAMILY": "1,2",
    "TARGETED_DEVICE_FAMILY[sdk=appletv*]": "3",
    "INFOPLIST_FILE": "App/Info.plist",
    "INFOPLIST_FILE[sdk=iphone*]": "App/Mobile-Info.plist",
    "INFOPLIST_FILE[sdk=appletv*]": "App/TV-Info.plist",
    "ASSETCATALOG_COMPILER_APPICON_NAME[sdk=iphone*]": "AppIcon",
    "ARCHS[sdk=macosx*]": "arm64",
    "CODE_SIGN_STYLE": "Automatic",
    "CODE_SIGN_ENTITLEMENTS[sdk=macosx*]": "App/Swiftlight-macOS.entitlements",
    "ENABLE_APP_SANDBOX[sdk=macosx*]": "YES",
    "ENABLE_HARDENED_RUNTIME[sdk=macosx*]": "YES",
    "ENABLE_USER_SCRIPT_SANDBOXING": "NO",
}
LIBRARY_PATHS = {"iphoneos": "ios", "iphonesimulator": "ios-simulator",
                 "appletvos": "tvos", "appletvsimulator": "tvos-simulator"}


def tokens(value):
    return value.split() if isinstance(value, str) else list(value or [])


@unittest.skipUnless(sys.platform == "darwin", "requires macOS plutil")
class GeneratedProjectTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        pbxproj = PROJECT / "project.pbxproj"
        converted = subprocess.run(["plutil", "-convert", "json", "-o", "-", str(pbxproj)],
                                   capture_output=True, text=True)
        if converted.returncode:
            raise AssertionError(f"plutil could not read the project: {converted.stderr}")
        document = json.loads(converted.stdout)
        cls.objects = document["objects"]
        cls.project = cls.objects[document["rootObject"]]
        cls.paths = {}
        cls._index(cls.project["mainGroup"], "")
        cls.targets = {cls.objects[i]["name"]: cls.objects[i] for i in cls.project["targets"]}
        scheme = PROJECT / "xcshareddata/xcschemes/Swiftlight.xcscheme"
        cls.scheme = ElementTree.parse(scheme).getroot() if scheme.is_file() else None

    @classmethod
    def _index(cls, identifier, parent):
        item = cls.objects[identifier]
        own = item.get("path")
        if own is None:
            path = parent
        elif item.get("sourceTree") == "<group>":
            path = f"{parent}/{own}".lstrip("/")
        else:
            path = own
        cls.paths[identifier] = path
        for child in item.get("children", []):
            cls._index(child, path)

    def target(self, name):
        self.assertIn(name, self.targets)
        return self.targets[name]

    def settings(self, target, configuration):
        merged = {}
        for owner in (self.project, target):
            configurations = self.objects[owner["buildConfigurationList"]]["buildConfigurations"]
            named = [self.objects[i] for i in configurations if self.objects[i]["name"] == configuration]
            self.assertEqual(len(named), 1, f"{configuration} configuration")
            merged.update(named[0]["buildSettings"])
        return merged

    def phases(self, target, isa):
        return [self.objects[i] for i in target["buildPhases"] if self.objects[i]["isa"] == isa]

    def members(self, target):
        """Explicit build-file members of every phase: (path, build file)."""
        result = []
        for identifier in target["buildPhases"]:
            for build_file in self.objects[identifier].get("files", []):
                entry = self.objects[build_file]
                if "fileRef" in entry:
                    result.append((self.paths.get(entry["fileRef"]), entry))
        return result

    def synchronized(self, target):
        return {self.paths[i]: self.objects[i] for i in target.get("fileSystemSynchronizedGroups", [])}

    def test_one_multiplatform_app_and_ios_ui_test_bundle(self):
        self.assertEqual(set(self.targets), {APP, UI_TESTS})
        self.assertEqual(self.target(APP)["productType"], "com.apple.product-type.application")
        tests = self.target(UI_TESTS)
        self.assertEqual(tests["productType"], "com.apple.product-type.bundle.ui-testing")
        dependencies = {self.objects[self.objects[i]["target"]]["name"] for i in tests["dependencies"]}
        self.assertEqual(dependencies, {APP})
        for configuration in ("Debug", "Release"):
            values = self.settings(tests, configuration)
            self.assertEqual(values.get("TEST_TARGET_NAME"), APP)
            self.assertEqual(values.get("IPHONEOS_DEPLOYMENT_TARGET"), "26.0")
            self.assertEqual(values.get("SDKROOT"), "iphoneos")
            self.assertEqual(set(tokens(values.get("SUPPORTED_PLATFORMS"))), {"iphoneos", "iphonesimulator"})
        sources = {path for path, _ in self.members(tests)} | set(self.synchronized(tests))
        self.assertTrue(any(path and path.startswith("Tests/SwiftlightMobileUITests") for path in sources), sources)

    def test_signing_is_local_or_supplied_by_cloud(self):
        configs = self.objects[self.project["buildConfigurationList"]]["buildConfigurations"]
        for identifier in configs:
            config = self.objects[identifier]
            self.assertEqual(Path(self.paths[config["baseConfigurationReference"]]), Path("Signing.xcconfig"))
        for obj in self.objects.values():
            settings = obj.get("buildSettings", {})
            self.assertNotIn("DEVELOPMENT_TEAM", settings)
            self.assertNotIn("PROVISIONING_PROFILE_SPECIFIER", settings)
        attributes = self.project["attributes"]["TargetAttributes"]
        for target in attributes.values():
            self.assertIn(target.get("DevelopmentTeam"), (None, "$(CI_TEAM_ID)"))
        signing = (PROJECT.parent / "Signing.xcconfig").read_text()
        self.assertIn("DEVELOPMENT_TEAM = $(CI_TEAM_ID)", signing)
        self.assertIn('#include? "Local.xcconfig"', signing)

    def test_app_compiles_native_folders_but_not_package_modules(self):
        app = self.target(APP)
        roots = set(self.synchronized(app))
        self.assertEqual(roots, NATIVE_FOLDERS)
        sources = {self.paths.get(self.objects[f].get("fileRef"))
                   for phase in self.phases(app, "PBXSourcesBuildPhase") for f in phase["files"]}
        for path in roots | sources:
            self.assertFalse(path and path.startswith(PACKAGE_OWNED), f"package-owned source in app: {path}")

    def test_tv_readme_is_excluded_from_app_membership(self):
        app = self.target(APP)
        self.assertNotIn("Sources/tv/README.md", {path for path, _ in self.members(app)})
        tv = self.synchronized(app).get("Sources/tv")
        if tv is not None:
            exceptions = [self.objects[i] for i in tv.get("exceptions", [])]
            excluded = {name for item in exceptions if self.objects[item["target"]]["name"] == APP
                        for name in item.get("membershipExceptions", [])}
            self.assertIn("README.md", excluded)

    def test_local_package_products_are_linked(self):
        packages = {self.objects[i]["relativePath"] for i in self.project.get("packageReferences", [])}
        self.assertEqual(packages, set(PRODUCTS.values()))
        app = self.target(APP)
        dependencies = [self.objects[i] for i in app.get("packageProductDependencies", [])]
        self.assertEqual({item["productName"] for item in dependencies}, set(PRODUCTS))
        for item in dependencies:
            # A local product may omit its package; Xcode then resolves it by name across local packages.
            if "package" in item:
                self.assertEqual(self.objects[item["package"]]["relativePath"], PRODUCTS[item["productName"]])
        linked = {self.objects[self.objects[f]["productRef"]]["productName"]
                  for phase in self.phases(app, "PBXFrameworksBuildPhase") for f in phase["files"]
                  if "productRef" in self.objects[f]}
        self.assertEqual(linked, set(PRODUCTS))

    def test_app_sdk_conditions_and_optimization(self):
        app = self.target(APP)
        for configuration in ("Debug", "Release"):
            values = self.settings(app, configuration)
            for key, expected in APP_SETTINGS.items():
                with self.subTest(configuration=configuration, setting=key):
                    actual = values.get(key)
                    if key == "SUPPORTED_PLATFORMS":
                        self.assertEqual(set(tokens(actual)), set(expected.split()))
                    else:
                        self.assertEqual(actual, expected)
            for sdk, folder in LIBRARY_PATHS.items():
                with self.subTest(configuration=configuration, sdk=sdk):
                    self.assertIn(f"$(SRCROOT)/.build/dependencies/{folder}/lib",
                                  tokens(values.get(f"LIBRARY_SEARCH_PATHS[sdk={sdk}*]")))
            self.assertIn("@executable_path/../Frameworks", tokens(values.get("LD_RUNPATH_SEARCH_PATHS[sdk=macosx*]")))
            conditions = tokens(values.get("SWIFT_ACTIVE_COMPILATION_CONDITIONS"))
            if configuration == "Release":
                self.assertEqual(values.get("SWIFT_OPTIMIZATION_LEVEL"), "-O")
                self.assertEqual(values.get("SWIFT_COMPILATION_MODE"), "wholemodule")
                self.assertNotIn("DEBUG", conditions)
            else:
                self.assertEqual(values.get("SWIFT_OPTIMIZATION_LEVEL"), "-Onone")
                self.assertIn("DEBUG", conditions)

    def test_resources_keep_mobile_assets_ios_only(self):
        resources = {}
        for phase in self.phases(self.target(APP), "PBXResourcesBuildPhase"):
            for identifier in phase["files"]:
                entry = self.objects[identifier]
                resources[self.paths.get(entry.get("fileRef"))] = entry
        self.assertTrue({"App/MobileAssets.xcassets", "App/AppIcon.icns", "App/PrivacyInfo.xcprivacy"} <= set(resources))
        assets = resources["App/MobileAssets.xcassets"]
        filters = tokens(assets.get("platformFilters")) or tokens(assets.get("platformFilter"))
        self.assertEqual(filters, ["ios"])
        self.assertFalse(tokens(resources["App/AppIcon.icns"].get("platformFilters"))
                         or resources["App/AppIcon.icns"].get("platformFilter"))

    def test_license_phase_runs_after_resources(self):
        app = self.target(APP)
        order = [self.objects[i] for i in app["buildPhases"]]
        scripts = [phase for phase in order if phase["isa"] == "PBXShellScriptBuildPhase"
                   and "scripts/copy-app-licenses.sh" in phase.get("shellScript", "")]
        self.assertEqual(len(scripts), 1)
        script = scripts[0]
        resources = [i for i, phase in enumerate(order) if phase["isa"] == "PBXResourcesBuildPhase"]
        self.assertTrue(resources and order.index(script) > max(resources))
        self.assertIn("UNLOCALIZED_RESOURCES_FOLDER_PATH", script["shellScript"])
        self.assertNotEqual(script.get("runOnlyForDeploymentPostprocessing"), "1")
        self.assertIn("$(SRCROOT)/scripts/copy-app-licenses.sh", script.get("inputPaths", []))
        outputs = script.get("outputPaths", [])
        self.assertTrue(all("/Licenses/" in path for path in outputs), outputs)
        self.assertEqual({path.rsplit("/", 1)[-1] for path in outputs}, LICENSES)

    def test_shared_scheme_actions(self):
        if self.scheme is None:
            self.fail("shared Swiftlight scheme is missing from xcshareddata/xcschemes")
        names = {target["name"]: identifier for identifier in self.project["targets"]
                 for target in [self.objects[identifier]]}
        for reference in self.scheme.iter("BuildableReference"):
            with self.subTest(buildable=reference.get("BlueprintName")):
                self.assertEqual(names.get(reference.get("BlueprintName")), reference.get("BlueprintIdentifier"))
                self.assertEqual(reference.get("ReferencedContainer"), "container:Swiftlight.xcodeproj")
        entries = [entry for entry in self.scheme.iter("BuildActionEntry")
                   if entry.find("BuildableReference").get("BlueprintName") == APP]
        self.assertEqual(len(entries), 1)
        for flag in ("buildForTesting", "buildForRunning", "buildForProfiling", "buildForArchiving", "buildForAnalyzing"):
            self.assertEqual(entries[0].get(flag), "YES", flag)
        configurations = {action: self.scheme.find(action).get("buildConfiguration") for action in
                          ("TestAction", "LaunchAction", "ProfileAction", "AnalyzeAction", "ArchiveAction")}
        self.assertEqual(configurations, {"TestAction": "Debug", "LaunchAction": "Release", "ProfileAction": "Release",
                                          "AnalyzeAction": "Debug", "ArchiveAction": "Release"})
        testables = [(item.get("skipped"), item.find("BuildableReference").get("BlueprintName"))
                     for item in self.scheme.find("TestAction").iter("TestableReference")]
        self.assertEqual(testables, [("NO", UI_TESTS)])
        for action in ("LaunchAction", "ProfileAction"):
            runnable = self.scheme.find(f"{action}/BuildableProductRunnable/BuildableReference")
            self.assertEqual(runnable.get("BlueprintName"), APP, action)
        launch = self.scheme.find("LaunchAction")
        self.assertEqual(launch.get("checkedAllocationsOption"), "1")
        self.assertEqual(launch.get("showGraphicsOverview"), "Yes")
        metal = launch.find("MetalAPIValidationSettings")
        self.assertEqual(launch.get("enableGPUValidationMode"), "1")
        self.assertEqual(metal.get("isEnabled"), "No")


if __name__ == "__main__":
    unittest.main()
