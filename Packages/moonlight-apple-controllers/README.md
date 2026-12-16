# moonlight-apple-controllers

A standalone Swift package of game controller input for Moonlight streaming
clients on Apple platforms. Swiftlight is its first consumer. Other Swift apps
use the same implementation by depending on this package; they don't need
Swiftlight's root manifest, modules or bootstrapped native libraries.

The package is being extracted from Swiftlight in stages (issue #18). It
contains what is implemented and used today, with no stand-in APIs.

## Products

| Product | Contents | Imports |
| --- | --- | --- |
| `MoonlightControllerCore` | Controller values and held-input admission; session values (`ControllerDevice`, `ControllerPresentation`, `ControllerTouch`, `ControllerDelivery`); the 2026 Steam Controller report parser, IMU, battery, haptic, settings and attribute codecs; the motion rate gate; the bounded output queue; the DualSense HID report codec (trigger-only output framing with Bluetooth CRC, touch-record parsing and tracking, typed effects as factory blocks); the iOS Bluetooth LE connection flow, callback ownership and restore drains; and the Bluetooth LE link protocol over an injected GATT | Foundation only |
| `MoonlightControllersC` (static, optional) | A thin C interface over the two products above, with the hand-written header `Sources/CMoonlightControllers/include/moonlight_controllers.h`; see [C interface](#c-interface-optional) | the two products above |
| `MoonlightAppleControllers` | `ControllerManager` and `ControllerSession` (device ownership, slots, admission, pause/resume baselines, neutralization debt, feedback routing) over a client `ControllerSink`; `GameControllerDevices` and `ExtendedGamepadInput` for GameController devices; the native Steam Controller sources: `MacSteamControllerReader` (IOKit HID, macOS) and `SteamControllerBluetoothCentral` (CoreBluetooth, iOS); the opt-in DualSense HID link (IOKit HID, macOS only) | GameController, CoreHaptics, IOKit (macOS), CoreBluetooth (iOS), `MoonlightControllerCore` |

`ControllerButtons` raw values equal the GameStream button bits Moonlight hosts
use, so a transport can carry `rawValue` unchanged. Bits above `y` carry extended
controls: the back paddles (`paddle1`...`paddle4`) and `misc` (Share, Capture, Mute
or similar), from the native adapters and from GameController profiles that report
them. `ControllerInputState` quantizes the normalized
GameController values it is given by truncation toward zero and adds no dead zone
of its own. The Steam report parser is separate: it applies the source mapping's
own trigger threshold and stick centring (below) before producing a state.

`Admission` keeps the controls that were held when a route was acquired filtered
until each one returns to rest: a button until it is released, a trigger until it
reads zero, and a stick until both of its axes read zero. A fresh control passes
immediately.

The Steam types keep their existing constants and behavior: report IDs and
lengths, the 0.13 trigger threshold and stick centring, the 40 ms output retry
doubling to 1 s, retirement after three failures, a 500 ms rumble hold, at most
32 outputs and 16 settings frames, and a 0.5 s restore drain.

## Sessions

A client creates one `ControllerManager` on the main actor and begins a
`ControllerSession` for each stream with its own `ControllerSink`:

```swift
let manager = ControllerManager()
let session = manager.begin(sink: mySink, presentation: { device in .complete(device) },
                            nativeSource: { publish in MacSteamControllerReader(publish: publish) })
session.transportReady()     // starts native capture; nothing starts before this
session.pause()              // focus loss: attached, neutralized, admission closed
session.resume()             // held controls stay filtered until released
session.end()                // closes now; await session.waitUntilQuiescent() for cleanup
```

- **Ownership.** Constructing a manager observes nothing and starts no capture
  that could prompt for permission. A session keeps its manager alive until it
  ends, and the client must end it explicitly: `end()` (or beginning a
  replacement) is what stops capture; dropping the handles does not. A handle
  whose session has ended or been replaced does nothing.
- **Identity.** `ControllerDevice` names the physical route (`.gameController` or
  `.nativeSteam(transport)`), kind, features and controls. It is not a host
  controller family: what the host is told is the client's choice, through the
  `presentation` policy and its own sink. Each accepted arrival also gets a
  `ControllerAttachment`, an opaque handle (in `Event.attached`, or
  `session.attachment(slot:)`). Slots are recycled; attachments are not.
  `session.feedback(to:_:)` returns `.detached` once that attachment has left,
  even if an indistinguishable controller now has its slot.
- **GameController routes.** Controls and actuators come from what the framework
  reports for the connected controller, never from its name. An Xbox profile adds
  Share as `misc` and an Elite's back paddles (directly addressable only on its
  default profile), each only where GameController reports the element; while
  streaming, every mapped element is claimed from the system's gestures (Share's
  screenshot gesture included) and given back afterwards. `features` has `rumble`
  when the controller has haptics, and `triggerRumble` only when its actuator
  localities include both triggers. `kind` is the framework's product category or
  vendor name; a Nintendo kind says nothing about which Nintendo controller it is
  or what it supports.
- **Arrival.** A controller is part of the session only once the sink accepts its
  arrival: until then it is in no `slots` mask and receives no state. A `blocked`
  or `failed` arrival is retried within the bounded retry below (a native one also
  with its next report). An `unsupported` one is not offered again while that
  controller stays. Controls held when the arrival is accepted stay filtered until
  released.
- **Delivery.** Every sink call returns `ControllerDelivery`: `accepted`,
  `blocked` (try again; for example a full input queue), `unsupported` or `failed`.
  Whatever the host should hold but the sink did not accept stays owed: a state
  (a press, a release, a pause's neutral, a removal), a touch, a gyro zero (at
  pause or after the host stops the gyro), or `releaseHeldInput` during a pause.
  The manager offers it again on its own, without waiting for the controller to
  change (sources skip unchanged reports, and GameController reports changes
  only), with bounded backoff (about 6.5 s by default) that starts with the first
  unsettled obligation. If something is still owed after the last retry, the sink
  hears `inputCleanupFailed()` once for that session. A resume, end or replacement
  session never fails for an earlier session's debt. Gyro debt follows what the
  host accepted, not what the controller does now: once the host has taken a
  moving sample it integrates that rate until it accepts a zero, so a later
  rejected sample never erases the stop owed at pause, removal, end or a gyro
  stop. A newer accepted gyro sample settles an older owed zero (the host then
  has a current rate); an accelerometer sample never does.
- **Callbacks.** The sink is never called while one of its calls (or `onEvent`,
  or the local input handler) is running. From inside a call the client may pause,
  resume, end or replace the session, request feedback or a rate, ask for a retry,
  or cause a hotplug refresh. The action applies at once: admission, the input
  epoch, retirement and attachment identity change immediately. The deliveries
  it needs (a neutral state, a gyro zero, a removal, an arrival, an ended
  session's final releases) follow after the running call has returned and its
  result has been recorded, offered from the state current then. Cleanup
  therefore always follows the event it supersedes, whichever order the consumer
  admitted them in. While a delivery waits, `owesNeutralization` may read true and
  `retryOwedNeutralization()` offers nothing itself. Waiting is not a rejection: it
  never starts or spends the bounded retry. A client that re-enters from every call
  is settled in a few passes, then left to the bounded retry. The newest state and
  rate request win: an accepted moving gyro settles an older owed zero only while
  the gyro is still admitted. A report's state and pad contacts are recorded before
  any call, so a rate request cannot lose a physical release. Lifecycle facts are
  not input: an accepted arrival commits exactly one attachment. An arrival being
  offered keeps its slot, and a replacement that takes over a departed
  controller's slot gets its own arrival. The wire names a contact by slot and
  finger only, so a slot whose departed contacts still owe the client their ends
  is not given to another controller until those ends are accepted. A connected
  controller turned away because every slot was taken is admitted, on a later
  main-actor turn, once accepted ends free a slot, if it is still connected. A native report counts only while the
  epoch its source published it in is still current, through every call made
  while it is handled (a takeover's GameController removal, the arrival itself);
  a report with no current provenance waits for the current baseline. Each
  published attachment gets exactly one `.removed`, across input pauses and
  resumes. Only `end()` or a replacement session retires them.
- **Ownership.** Each session keeps a ledger of what its client may hold: every
  slot whose arrival it accepted, a moving gyro it accepted, and every departure
  it is still owed. A call's result is recorded there even when the client ended
  or replaced the session from inside that call. The final releases are built
  from that ledger once the running call has returned, and go only to that
  session's client, never to a newer one: each departure still owed (with its
  `.removed`), then every slot's release, with a gyro zero where the host took
  motion. A source returned by the factory belongs to its session from before the
  factory runs, even if the factory ended the session. An ended session is
  quiescent once its final releases are offered and every source it took has
  finished its cleanup; the manager then keeps nothing of its client. Local-input
  work (seeding a handler the client set from its own callback) that a settling
  pass leaves continues on a later main-actor turn for the newest handler, bounded
  per turn and apart from the host's retry.
- **Feedback.** `session.feedback(slot:_:)` reports local admission, not a
  physical effect: `accepted(route)` means the request was valid for that
  controller's route and was handed to it. On a GameController route, two-motor
  `rumble` plays the low-frequency motor on the left handle actuator and the
  high-frequency motor on the right when the controller reports both handles;
  otherwise its default actuator plays the stronger motor. `triggerRumble` plays
  on the trigger actuators and is `unsupported` where the route has none.
  CoreHaptics can refuse one way of handing an effect to the system's controller
  daemon while accepting another, so the manager tries each `HapticRoute` in turn
  (looping pattern player, event player, AHAP data) on a fresh engine. Each
  actuator keeps the route that works for it; the route a controller's other
  actuator learned is only where an actuator not yet known starts, and every route
  not yet tried for it is tried once before it is given up. A cached engine that no
  longer starts is replaced; an actuator for which every route failed is asked
  nothing more until its controller leaves. A request paused, ended or replaced
  while it runs neither starts nor stops anything more: what a later request
  started stays its own. The last two routes play up to 30 s per request. `onEvent`
  reports `hapticsFailed` (route and CoreHaptics error code) and `hapticsRoute`
  changes. Requests the route cannot carry are
  `unsupported` (Steam settings writes on USB or Puck links); malformed ones are
  `invalid` (a haptic report of the wrong id or length, a settings write the
  protocol does not define, an empty `setValues`). While paused, new effects
  return `paused`; stops (zero rumble, haptic stop reports) still apply.
- **Stop.** `end()` retires the session before any client code runs, tells the
  native source to stop, and offers each controller's final release once, from
  the session's ledger (see Ownership). Calling
  `end()` again, including from a sink callback, does nothing, and nothing the
  client does from a callback reaches the ended session. Debt still owed ends
  with the session: after `end()` the client releases or tears down its own
  transport, which still holds whatever the sink accepted. The native source
  finishes on its own queue: it restores the controller (effects stopped, lizard
  mode back on) and delivers its last callback before `stop(completion:)`
  completes. On iOS that includes waiting (at most 0.5 s) for every write of
  every link that capture started to complete, including a link retired before
  the stop (a report gap, the background disconnect, another capture's start);
  one controller disconnecting ends only the waits on that controller. `waitUntilQuiescent()` returns after that. It never waits
  on the main actor, and a cancelled waiter returns at once while cleanup
  continues.
- **Diagnostics.** `MacSteamControllerReader` reports `ControllerDiagnostic`
  values: route and status facts only, never identifiers, report bytes or input
  values. Logging, export and environment switches belong to the client.

### What the consumer provides

- **Bluetooth:** `SteamControllerBluetoothFlow` returns commands (create the
  manager, retrieve, scan, connect, schedule a timer, remember a controller) that
  the consumer's CoreBluetooth adapter performs. `SteamControllerBluetoothOwnership`
  says which callbacks belong to the current attempt. `SteamControllerRestoreDrains`
  says when to disconnect and when a deferred retry may connect. Permission prompts,
  timers, background policy and all page wording belong to the consumer.
  `display` is a status value, not text.
- **Link I/O:** `SteamControllerBLELink` talks to the controller through a
  `SteamControllerGATT` the consumer implements, and publishes
  `SteamControllerLinkEvent`s. Call it, and deliver GATT completions, on one serial
  queue; call `tick(now:)` about every 40 ms.
- **Sessions:** a `ControllerSink` (the host wire format), the presentation
  policy, and when to begin, pause, resume and end. For iOS Bluetooth, a
  `SteamControllerBluetoothStore` for the remembered controller.
- **Host wire format, menus, emulation preferences, permission requests and
  failure presentation** belong to the consuming application.

## DualSense and DualShock 4 on the GameController route

This is the route on iPhone and iPad, on a Mac whose client did not opt in to the
DualSense HID link, and for any DualSense the link does not serve (below).
Implemented through public GameController API only:

- **Touchpad click** as `ControllerButtons.touchpad`, from the profile's
  `touchpadButton`.
- **Touch contacts** only from surfaces that report explicit contact state
  (`GCControllerTouchpad.touchState` in the profile's `touchpads`), up to two,
  as surface 0. The typed DualSense/DualShock location pads report positions
  without contact state, so they produce no contacts; a profile that lists no
  such surface has no `touchSurface` feature. Whether a physical controller's
  profile lists one is not established here.
- **Light** (`ControllerFeedback.light`) where the controller exposes
  `GCDeviceLight`; its own color is restored when the session ends or it leaves.
- **Adaptive triggers** (`ControllerFeedback.adaptiveTriggers`) as Apple's typed
  off, feedback, weapon and vibration modes. A host's raw block
  (`ControllerFeedback.dualSenseTriggers`) is decoded with
  `AdaptiveTriggerEffect.dualSense`: off, feedback (including simple 0x01),
  weapon and vibration exactly; a block with no Apple equivalent (for example
  simple weapon 0x02, Click) turns that trigger off rather than being
  approximated. A setter call is a request: the controller's actual response is
  not observed.

## DualSense on macOS: its own HID interface

A client opts in with `ControllerManager(platformDualSenseHID: true)`; the
default is false, so a manager built for tests or another client never opens a
device. During a session the manager then opens the DualSense's HID interface
beside its GameController view, without seizing it (`kIOHIDOptionsTypeNone`):
GameController remains responsible for the other input, and the controller
still reaches the host once, through one slot.

- **Which controller.** GameController names no HID interface, so a view is
  linked only when it is the one DualSense view not already linked and exactly
  one non-synthetic USB or Bluetooth interface is not already held. When the remaining
  views and interfaces cannot be matched unambiguously, the view stays on the
  GameController route; the session reports `unmatched`, `openFailed`,
  `outputFailed` or `removed` through `Event.dualSenseNative`, without device
  identity.
- **Adaptive triggers.** While the link accepts writes it owns that controller's
  triggers for both feedback APIs: a raw block is written exactly as relayed
  (calibration and unknown modes never), and a typed effect is written as the
  controller's own factory block, quantized only to the block's levels and
  zones; a typed effect the block cannot hold is `unsupported`. Output sets only
  the trigger fields (USB report 0x02; Bluetooth 0x31 with sequence, tag and
  CRC), so rumble, lights and audio stay with GameController. A refused write is
  reported and moves both APIs to the GameController route. Pause, end and
  departure turn off only what the link engaged, before it closes.
- **Touch contacts.** Two contacts from the extended input report's records
  (USB 0x01 of 64 bytes or more, Bluetooth 0x31 with a valid CRC; Bluetooth's
  simple report carries none), with real down/up state, so the arrival includes
  `touchSurface`. A finger replaced under the same record ends before the new one
  begins, even across a refused end. What the interface shows when it is linked,
  or when input resumes, is the held baseline, and contacts it published before
  a pause or resume are not delivered after it.
- **Touchpad click** stays the GameController button, separate from contacts.
- **Not established by the package:** whether a sandboxed app may open the
  interface on a given system, whether the system's own light or haptics writes
  leave an engaged trigger effect alone, and other physical behaviour. A
  delivery's `accepted` is local queue admission, not host receipt.

## Not yet in the package

Nothing in this package stands in for these:

- DualSense native waveform haptics, speaker audio and microphone: no public,
  distributable Apple route is established, so there is no renderer or capability.
- DualSense contacts and exact trigger blocks on iPhone and iPad: there is no
  native link there, so the GameController route above applies.
- Nintendo Switch 2 Pro specifics (GL/GR, C, HD Rumble 2). If the OS exposes the
  controller as a `GCController`, it takes the generic route with only the
  features its objects report; that exposure is unverified.
- Physical-controller qualification results. The package implements what
  GameController reports for a route; which controllers, OS versions and
  connections report what is recorded with the consumer's device tests.

## Platforms

Package minima are macOS 14, iOS 17 and tvOS 17, matching Swiftlight's shared
modules. macOS, iPhone and iPad are the tested clients. On tvOS every product
compiles, and the tests run on the tvOS Simulator. Controllers arrive only through
GameController there: the native Steam Controller sources (the macOS HID reader and
the iOS Bluetooth LE central) are not built, and the C facade returns
`MCL_UNSUPPORTED_PLATFORM` for them. These minima are not a statement of tested
hardware support.

## Concurrency

Values and state machines are `Sendable` and do no scheduling of their own: the
consumer supplies `now` and runs the timers they ask for. `SteamControllerBLELink`
is a class confined to its owner's serial queue. `ExtendedGamepadInput` reads
GameController elements and should be called on the queue that delivers that
controller's value-changed handlers.

`ControllerManager`, `ControllerSession` and `ControllerSink` are main-actor
isolated; the manager sets GameController handler queues to main while it owns a
controller and restores them after. The native sources run on their own serial
queues and publish events that the manager carries to the main actor, dropping
any from an ended session or an earlier admission epoch.

## C interface (optional)

`MoonlightControllersC` is a static library for C clients. It adds no behavior: every
call reaches the same `ControllerManager`, `ControllerSession`, native sources and Core
values that Swift clients use. Swift clients do not need it.

- **ABI.** `moonlight_controllers.h` is written by hand and versioned: `MCL_ABI_VERSION`
  is 1, `mcl_abi_version()` must equal it, and every struct a client passes in carries
  `struct_size` and `version` (`MCL_VERSION_MISMATCH` otherwise). `scripts/check-c-header.py`
  compares its prototypes with the Swift compiler's generated ones.
- **Threads.** Every call is made on the main thread; from any other thread it returns
  `MCL_WRONG_THREAD` and touches nothing. The exceptions are `mcl_source_publish` and
  `mcl_source_stop_complete`, which a custom source calls from its own workers; they copy
  their payload before returning and keep the source's order. A call made from inside the
  presentation callback returns `MCL_REENTRANT_CALL`.
- **Handles.** Handles are 64-bit ids that are never reused. A released or unknown handle
  is `MCL_INVALID_HANDLE`, and no output is written. An ended session still allows release,
  the quiescence query and its notifications; other operations return `MCL_ENDED`, and
  feedback returns `MCL_OK` with outcome `MCL_FEEDBACK_ENDED`.
  - `mcl_manager_destroy` is `MCL_BUSY` while a session of the manager is still cleaning
    up or still holds a notification. It revokes ended handles that were not released, and
    it never ends a session.
- **Contexts.** Each callback context a successful call takes is released exactly once, on
  a later main-queue turn after its last callback has returned. That covers sink `retire`,
  the session options' `dispose` (after that retire; the presentation policy and source
  factory are never called after it), the manager's `dispose`, notification `dispose`,
  custom source `dispose`, GATT `dispose` and the Bluetooth LE client `dispose`. A
  notification cancelled or fired during a turn is disposed on a later turn, never in the
  turn that cancelled or fired it. Where a dispose is optional and NULL, its header comment
  names the point after which the context is no longer used.
- **Frames.** Reentrancy and frame tracking are process-wide: any ordinary call from inside
  a presentation policy is `MCL_REENTRANT_CALL`, and `mcl_manager_destroy` is `MCL_BUSY`
  inside any client callback of that manager. Custom-source calls and the presentation
  policy are not counted toward a session's retirement; neither can run once the session
  is quiescent, which retirement requires.
- **Scope.**
  - The C1 calls cover the manager, sessions, sinks, feedback, events, notifications, the
    macOS HID source and the macOS input-access query and request.
  - The C2 calls cover a custom source vtable.
  - The C3 calls cover the iOS Bluetooth LE central; on other platforms they return
    `MCL_UNSUPPORTED_PLATFORM`.
  - Core utilities: the Steam report, battery and IMU parsers, haptic report checks, the
    Bluetooth LE connection flow, and the Bluetooth LE link over a client GATT vtable.
  - Not in ABI 1: the macOS DualSense HID link. A C manager does not open it (Swift's
    `platformDualSenseHID` opt-in has no C counterpart), and there is no raw DualSense
    trigger feedback. C clients use the GameController route for a DualSense, with typed
    adaptive triggers; the native route and its status events never occur.

`scripts/build-c-library.sh` builds the library and checks the header. It then links
`examples/CScenarioClient` with plain clang and runs it:

```sh
clang -target arm64-apple-macos14.0 main.o libMoonlightControllersC.a \
  -L"$(xcrun --sdk macosx --show-sdk-path)/usr/lib/swift" -o CScenarioClient
```

The archive's autolink entries name the system frameworks and the OS Swift runtime, so the
linked binary depends only on the OS. With `--xcframework`, the script also packages macOS,
iOS and iOS simulator archives into an XCFramework; it signs and installs nothing.

`Tests/ParityCorpus` declares controller scenarios once, with golden logs. Two runners
replay them and compare against the same goldens: `ParityCorpusTests` through the Swift
API, and the C client through this interface, on its own main-thread `CFRunLoop`. Steps
that only the C interface has (handle validity, destroy, notifications, reentrancy, wrong
thread) are marked `c:` and the Swift runner skips them; it compares every row's engine
lines, and a row with none is reported as not applicable rather than passed. The corpus
README maps its rows to the design's rows and Addendum A. Every source in the corpus is
scripted.

## Build and test

```sh
swift test
cd examples/StandaloneSwiftClient && swift run
scripts/build-c-library.sh        # optional C interface and C client
```

The example is an independent client that depends on this package by relative
path and uses only its public API, including a session with its own sink and an
injected native source. It uses a GameController snapshot gamepad, an in-memory
GATT and that injected source, so it needs no hardware and claims no hardware
result.

From a Swiftlight checkout, `scripts/validate-controller-package.sh` copies only
this directory outside the checkout and runs these commands there with fresh
caches, after checking that the package declares no dependencies and imports no
Swiftlight module. `scripts/validate-ci.sh` runs it.

## License and provenance

GPL-3.0, the same license as Swiftlight (see `LICENSE`). Source files keep their
own SPDX and provenance headers:

- `SteamControllerReport.swift`: report layout and mapping adapted from
  [Nonary/moonlight-qt](https://github.com/Nonary/moonlight-qt/tree/41784d6c09c79f0cf03aea57dcb3a7262916f47e/app/streaming/input/steamcontroller)
  revision `41784d6c`, GPL-3.0-or-later.
- `SteamControllerFeatures.swift`: IMU, battery, haptic, settings and attribute
  contracts adapted from
  [Nonary/moonlight-qt](https://github.com/Nonary/moonlight-qt/tree/61cff94a0af7d3f2db7cb8819cba5f15e8619156/app/streaming/input/steamcontroller)
  revision `61cff94a`, GPL-3.0-or-later.
- `SteamControllerBLELink.swift`: Bluetooth LE GATT layout following SDL's iOS
  HID backend,
  [libsdl-org/SDL `src/hidapi/ios/hid.m`](https://github.com/libsdl-org/SDL/blob/9a8de4ad52eb405b8a42fb15ed78b64d435c37e0/src/hidapi/ios/hid.m)
  revision `9a8de4ad`, zlib license; `SteamControllerBluetoothCentral.swift`
  follows the same file for discovery and pairing.
- `GameControllerSensors` (in `SteamControllerFeatures.swift`) and
  `GameControllerDevices.swift`: GameController motion axes, units and the
  gyroscope requirement follow SDL's Apple joystick backend,
  [`src/joystick/apple/SDL_mfijoystick.m`](https://github.com/libsdl-org/SDL/blob/9a8de4ad52eb405b8a42fb15ed78b64d435c37e0/src/joystick/apple/SDL_mfijoystick.m)
  at the same revision, zlib license.

No SDL code is compiled into the package.
