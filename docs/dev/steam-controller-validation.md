# Steam Controller physical retest

Use this procedure to answer the two open physical questions for the native macOS Steam Controller path:

1. Does a Witcher 3 event that should rumble reach the 2026 Steam Controller through Vibepollo and Swiftlight?
2. With a Home Button Override, does a single Steam/Home press during capture reach the host as Guide while Swiftlight stays in the foreground, and does local Home behavior return after capture?

Record results for one exact Swiftlight build. A direct Puck pulse, a successful build or signature check, and earlier test counts are not results of this procedure.

## Rumble path and what the client can observe

| Step | Where | Observable here |
| --- | --- | --- |
| Host emits feedback | Vibepollo, game, Steam Input | Host only. Use host-side logs or behavior. Swiftlight cannot see it. |
| Client receives the callback | `StreamBridge.c` `SF_RUMBLE` → `StreamTransport` `.rumble` → `ClientModel.handle` (current stream generation only) | `callbacks start` and `stop` for the slot |
| Slot is routed | `ControllerHub.rumble`: native Steam slot → HID link; otherwise GameController haptics | `route steam-hid`, `gc-haptics`, `no-stream` (no captured stream input), `no-output` (no output route for the slot) |
| Queue hop to the HID link | `MacSteamControllerReader.rumble`, on the HID queue | `hid delivered` (link found), `dropped` (link gone or capture stopped) |
| Output report written | `SteamControllerRumble` → `IOHIDDeviceSetReport` 0x80, refreshed every 40 ms while held (500 ms hold) | `writes nonzero` and `stop`, their `failed` counts and the last IOReturn code |

These counts cover only common-c's standard `rumble` callback. Trigger rumble (`SF_RUMBLE_TRIGGERS`, played on GameController trigger actuators), motion-rate requests, LED updates and adaptive-trigger callbacks are separate events and never appear in these standard-rumble counts.

Missing client lines do not show that the host sent nothing. Without diagnostics enabled, Swiftlight logs successful feedback nowhere. With them enabled, a missing `callbacks` line means no standard rumble callback reached this stream only when three conditions hold: the log capture is known to work (for example, the attachment line or an earlier summary appeared), at least one summary window (about a second) has passed since the event, and the 600-line limit notice has not been logged. Even then, confirm on the host whether feedback was emitted.

## Enable the rumble diagnostics

The diagnostics are off by default. When they're disabled, they take no lock and log nothing; the only remaining work is a check of each output report for nonzero bytes. No performance difference has been measured. Enable them for one launch with the `SWIFTLIGHT_RUMBLE_DIAGNOSTICS=1` environment variable. They require a Swiftlight build that contains `RumbleDiagnostics.swift`. The tested preview at `e7b1b87` does not contain it.

1. Quit Swiftlight. Use the signed build that is under test. Launching it with `open` keeps its Input Monitoring identity. A rebuilt or re-signed app may need Input Monitoring granted again, followed by a relaunch.
2. In Terminal, start the log stream:

   ```sh
   /usr/bin/log stream --style compact --level info \
     --predicate 'subsystem == "net.edrisil.swiftlight" AND (category == "RumbleDiagnostics" OR category == "SteamController")'
   ```

3. In a second Terminal window, launch the app (replace the path with the build under test):

   ```sh
   open -n --env SWIFTLIGHT_RUMBLE_DIAGNOSTICS=1 /path/to/Swiftlight.app
   ```

Use `/usr/bin/log`: in zsh, a bare `log` runs the shell's builtin and fails with `too many arguments`. Summaries are logged at notice level, so you can also read them later, for example with `/usr/bin/log show --last 30m --style compact --predicate '…same predicate…'`. The `SteamController` category's attachment line ("Native Steam Controller attached at player index 0, requested family …") is info level. It is visible in the stream above, and in `log show` only with `--info`.

### Reading a summary

Each slot with activity gets one line, at most one second after its first event in a window:

```text
rumble slot 0: callbacks start 3 stop 3 peak low 47% high 22%; route steam-hid 6 gc-haptics 0 no-stream 0 no-output 0; hid delivered 6 dropped 0; writes nonzero 31 failed 0, stop 3 failed 0
```

- `callbacks start` counts nonzero callbacks; `stop` counts zero-strength callbacks. `peak` is the strongest motor value in the window, as a percentage.
- `slot other` covers player indices above 3, plus HID activity for a connection that has had no routed callback.
- Connection numbers are internal counters that restart with each stream (each HID reader). They are never logged. Summaries are aggregate one-second windows that can span a pause or a stream change, not per-event identities.
- `writes nonzero` includes the 40 ms refreshes, so it normally exceeds `start`. A failure appends `last IOReturn 0x…`.
- Bounds: one line per active slot per second, and nothing while idle. After 600 summary lines the process logs one limit notice and stops summarizing; relaunch to trace again. Lines contain only slot numbers, counts, percentages, route categories and IOReturn codes. They contain no device, host, app or input data. They are never added to diagnostic exports.

Releasing capture (focus loss or **Control–Option–Shift–Z**) pauses controller input: the controller stays attached to the stream with the same player slot, type and capabilities, and its held controls, touches and gyro are released at the host. Rumble that arrives while input is paused is not played and is counted as `no-output`, so keep the stream captured while testing rumble. Only ending the stream detaches the controller.

| Observation | First failing boundary |
| --- | --- |
| No `callbacks` line (with a working capture, a full window, and below the limit) while the host shows it emitted feedback | Between host and client callback (host translation, forwarding, protocol) |
| `callbacks` for slot 1–3 or `other`, but the attachment line says player index 0 | Host/client slot mismatch |
| `no-output` or `no-stream` | Routing: no native Steam slot or haptics for that index (`no-output`), or capture not active (`no-stream`) |
| `steam-hid` but `dropped` | HID link removed before delivery (reconnect or stream end) |
| `writes nonzero` with `failed` | macOS/Puck rejected the output report (see the IOReturn code) |
| `writes nonzero` without failures, nothing felt | Controller or Puck did not act on an accepted report |

## Procedure

### A. Record the setup

Record the exact Swiftlight commit or build, its signature identity, the macOS version, how the controller is connected (Puck, cable or Bluetooth), the installed Vibepollo version, and these host settings: **Forward controller rumble**, in-game vibration, and Steam Input for The Witcher 3. Read the Vibepollo version from the installed host, not from its source.

### B. Rumble with Auto Detect (native Steam profile)

1. In Swiftlight, set **Stream Settings → Controllers → Preferred host controller** to **Auto Detect**. Start the log stream and launch with diagnostics.
2. Stream The Witcher 3. Confirm the attachment line (player index and requested family) and that the host detects a Steam Controller.
3. While streaming, run a host-side Steam controller vibration test. Record whether you feel it, and note the summary lines that follow.
4. Reproduce one specific, repeatable in-game event that should rumble. Note which event and where. Record whether you feel it, and the summary lines.

### C. Xbox comparison

1. End the stream. Set the preferred host controller to **Xbox**. Reconnect, then relaunch The Witcher 3 on the host.
2. Repeat the host vibration test and the same in-game event. Record what you feel and the summary lines.
3. If Xbox rumbles but native Steam does not, determine on the host which Steam Controller feedback report Witcher produces.

Handoff context, not verified against the installed host: Vibepollo's controller policy at commit [`227cd5e`](https://github.com/Nonary/Vibepollo/blob/227cd5ef792e80fdbaf23a281bd705a392ad67be/src/platform/windows/vhf_gamepad_policy.cpp#L492-L545) synthesizes standard rumble for native Steam Controller reports 0x80–0x82, and synthesizes no feedback for 0x83–0x85. Public reverse-engineering notes ([dissector](https://github.com/iczero/steam-controller-stuff/blob/83c46d7c5711f7497f83336526755fbf50d0c5af/dissector.lua#L311-L320)) map Steam's Identify Controller ping to a haptic script carried in report 0x85. If the installed host matches that source, an effect sent only as 0x83–0x85 would never reach Swiftlight's standard rumble callback, so the diagnostics would show no `start` callbacks. Swiftlight now advertises native haptics (capability 0x800) on the Steam profile and writes 0x80–0x85 reports to the controller unchanged (see E below). For those reports the host sends the native report rather than standard rumble, so a missing `start` callback alone does not mean nothing arrived. Confirm the installed Vibepollo version and which report the game or Steam actually sends.

### D. Steam/Home with Home Button Override

Tester report, received 2026-12-12, verbatim: "I did some testing on the rebuild app last night, the steam home button worked as expected in games". This is tester-reported success for the original in-game Home symptom. It did not record the exact build identity, an explicit host Guide observation, or whether local Home behavior returned after capture. Use the steps below to fill in those details; they don't replace that result.

1. In **System Settings → Game Controllers → Home Button Overrides**, add the exact Swiftlight build under test, the same app bundle you launch. Record that the override is present.
2. Stream with input captured. During active gameplay, single-press Steam/Home once. Record whether Swiftlight stays in the foreground, and whether the host receives Guide (for example, the host Steam overlay opens).
3. Release capture with **Control–Option–Shift–Z** (the stream stays connected and the controller stays attached). Press Steam/Home and record whether normal local Home behavior (Apple's Game Overlay or the local default) returns. Repeat after disconnecting with **Control–Option–Shift–Q**.

### E. Controller functions carried by Vibepollo

Use the Auto Detect (Steam) profile. Repeat on each link you have: Puck, cable, Bluetooth.

1. **Native haptics.** In Steam's controller settings on the host, run **Identify** (a Ping). Record whether the controller vibrates.
2. **Motion.** Open a gyro test, such as Steam's controller calibration page or a game with gyro aiming. Record whether rotating the controller moves the view, and whether the view stops when you put the controller down.
3. **Battery.** Record whether Steam shows a battery level for the controller and whether it changes when you plug it in.
4. **Settings relay (Bluetooth only).** Change a device setting in Steam, such as haptic intensity, and record whether the controller's behaviour changes. Over Puck or cable, Steam's change is not relayed. That is expected.
5. **Attributes.** Record whether Steam shows the controller's real firmware information rather than placeholder values. Do not copy serial numbers into the record.

### F. iPhone and iPad

1. On a fresh install, open **Stream Settings → Controllers → Steam Controller**. Record that no Bluetooth prompt appeared before you tapped **Connect Controller**.
2. Tap Connect. Record whether iOS asked to pair, and what you had to do on the controller. Record the page state you reached.
3. Stream with the controller connected and repeat E1–E5.
4. Note whether the controller also appears in iOS **Settings → Bluetooth**, and whether input ever arrived twice.
5. Switch away from the app and back. Record whether the controller reconnected without a prompt, and roughly how long it took.
6. Tap **Disconnect**, relaunch the app, and record that it stays disconnected until you tap Connect again.

## Result template

Copy this template into the slice record, one copy per build.

```text
Swiftlight build/commit:            Signature identity:
macOS version:                      Controller link: Puck / cable / BLE
Vibepollo version (installed):
Forward controller rumble: on/off   Witcher vibration: on/off   Steam Input (Witcher): on/off
Diagnostics enabled: yes/no         Attachment line (index, family):

Profile   | Test                  | Felt? | Host emitted? (how known) | Callback slot/start/stop | Route        | HID delivered/dropped | Writes nonzero/failed (IOReturn)
Auto/Steam| Host vibration test   |       |                           |                          |              |                       |
Auto/Steam| Witcher event: ______ |       |                           |                          |              |                       |
Xbox      | Host vibration test   |       |                           |                          |              |                       |
Xbox      | Witcher event: ______ |       |                           |                          |              |                       |

Home override present for this build: yes/no
During capture, single Steam press: Swiftlight stayed foreground yes/no; host received Guide yes/no (evidence: ____)
After capture, Steam press: local Home behavior returned yes/no
Notes / unexpected behavior:
```

Write "unknown" for anything that wasn't observed, rather than inferring it from missing log lines.

## G. Focus loss keeps the controller attached

The controller belongs to the stream until the stream ends; losing focus only pauses its input. This replaces the earlier behavior, where focus loss removed the controller and recapture could bring it back as a different type.

1. Stream with a Steam Controller (Puck, USB or Bluetooth) and confirm the host shows it as a Steam Controller (for example, in Steam's controller settings).
2. Hold a trigger or a button, touch a pad and move the controller, then click another app's window (focus loss). The host must release the control, the touch and the gyro, and still list the same Steam Controller.
3. While Swiftlight is unfocused, press buttons and move the controller: nothing reaches the game.
4. Click back into the stream. A control still held from before does nothing until released and pressed again; then input, gyro and pads work. The host still shows the same Steam Controller, not an Xbox 360 controller, without reconnecting the stream. In Steam, run **Identify → Ping** for the controller: it vibrates as before the focus loss.
5. Repeat with **Control–Option–Shift–Z** instead of clicking away, and several times in a row.
6. Disconnect the stream (**Control–Option–Shift–Q**): the host removes the controller.

```text
Focus loss: control/touch/gyro released yes/no; same Steam Controller listed yes/no
While unfocused: input reached the game yes/no
After refocus: same Steam Controller yes/no; held control ignored until re-pressed yes/no; gyro works yes/no; Ping vibrates yes/no
Shortcut release and repeat: same results yes/no
Disconnect removed the controller yes/no
```

While a stream is connected, Swiftlight keeps a natively connected Steam Controller in its native mode for the whole stream, including while the window is unfocused. Two local limits follow until the stream ends:
- The controller does not drive the local desktop as a mouse and keyboard ("lizard mode").
- It does not navigate Swiftlight's own menus, because the stream owns it.

Disconnect the stream to get both back. This is intentional: the controller stays attached to the host with the same identity.

If the stream's input queue keeps rejecting the gyro stop that a pause sends (about 6.5 s of retries), Swiftlight ends the local stream with a message saying controller input could not be released. The game keeps running on the host; reconnect to continue. This avoids leaving the host turning the camera at the last gyro rate while the stream looks paused.
