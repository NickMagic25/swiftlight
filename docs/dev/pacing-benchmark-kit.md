# Portable pacing preparation and analysis

Prepare the app and analyzer before a measurement session. The app is an explicit
optimized capture build; ordinary Release remains capture-disabled. The analyzer
is a prebuilt CPU executable that runs on a compatible Mac without Swift, Xcode,
the source checkout or OpenRig at measurement time.

- [App preparation, opt-in gates and manual Mac/iPhone/iPad collection](pacing-capture-app.md)
- [Versioned analyzer and campaign interface](pacing-analyzer-interface.md)
- [Measurement semantics, finite budgets and four-display requirements](pacing-measurement.md)

## Prepare from two checkouts

The draft toolkit and capture/analyzer changes have different source parents.
Use **two separate checkouts** at the exact revisions named by the reviewed Wiki:

- The capture/analyzer checkout contains `prepare-pacing-capture.py`,
  `prepare-pacing-analyzer.py` and this guide.
- The toolkit checkout contains `prepare-benchmark-kit.py`, `swiftlight_kit.py`
  and `docs/dev/benchmark-kit.md`.

Do not assume either checkout contains both components. From the capture/analyzer
checkout root, with its preparation prerequisites:

```sh
python3 scripts/prepare-pacing-capture.py --output artifacts/pacing-app --sdk macosx
python3 scripts/prepare-pacing-analyzer.py --output artifacts/pacing-analyzer
```

Then, from the **toolkit checkout** root, follow its `docs/dev/benchmark-kit.md`
preparation procedure. Supply `--pacing-analyzer` with the absolute path to the
**whole prepared analyzer directory in the capture checkout**, for example
`/path/to/capture-checkout/artifacts/pacing-analyzer`. Do not point it at the
executable alone or a same-named directory in the toolkit checkout. Native probe
variants and fixture/provenance prerequisites belong to the toolkit procedure.

Use new output directories. Keep the prepared payloads and their identity manifests
together when relocating them. Private preparation logs/build trees are separate
from those payloads. The unsigned app preparation is a compile check; owner-controlled
signing, install, host access and actual collection remain manual adapters. Record
the executable actually run after any signing or re-signing. iPhone/iPad developer
launch/environment and container-export requirements remain explicit in the app
guide; they are not implied to be source-free mobile workflows.

The separately prepared terminal toolkit imports immutable captures and supplies
versioned campaigns to the analyzer. Machine/display tokens, fixed-condition
digests and prepared-app identities must be explicit. Missing metadata, incomplete
windows or available contradictions produce Defer; compilation and checksums are
not physical presentation or matching evidence. No timed policy target or pacing
default is activated by these tools. A collection campaign is specific to one
device, display and source rate, with matching run kind/reference/conditions and
three separately labelled repetitions per compared mode. The
[per-trial recording guide](pacing-capture-app.md#enable-and-collect-one-whole-run)
explains the exact launch/import labels and unavailable-reference Defer path. The
current app supplies no independent reference calibration or native experimental
source-paced setting, so real Build is unreachable; Drop and Defer have the meanings
in [the disposition guide](pacing-capture-app.md#read-the-comparisons-disposition).

Keep the locally prepared kit private. Native probe build-provenance manifests may
contain absolute compiler/source paths; portability does not make a kit ZIP a
filtered sharing artifact. Use the toolkit's result-export procedure for sharing,
and retain local originals privately. A typed capture sharing derivative covers
only the production pacing snapshot, not arbitrary imported envelope fields; its
hash and transformation scope must remain distinct from the original import.

Capture-on/off cost still needs a matched measurement. Optimized compilation,
bounded capacities and synthetic control cases do not establish its size or a
VRR/performance benefit. Preserve zero/censored/known-discard/repeat partitions,
complete eligible windows and all declared limits in reported results.
