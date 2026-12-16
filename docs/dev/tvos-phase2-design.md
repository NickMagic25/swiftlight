# Apple TV Phase 2: controller-first design

Status: **design proposal, not implemented.** This document and its [mockups, focus maps and flows](tvos-phase2/mockups.html) describe the Apple TV experience that Phase 2 of [issue #25](https://github.com/NickMagic25/swiftlight/issues/25) should build. Nothing here has run on an Apple TV, a simulator or a display. The current tvOS destination is still the Phase 1 compile foundation (`Sources/tv/TVContentView.swift`), which says streaming is unavailable.

Baseline: branch `codex/reusable-apple-libraries` at `e7285f6` (draft #24), which includes the Phase 1 compile foundation (#28) and its test follow-up (#30).

## 1. Goals and non-goals

Goals:

- A person sitting on a couch can find a computer, pair it, pick a game, stream it and leave the stream **with only a game controller**.
- The Siri Remote also works for everything outside a stream and is a companion during a stream: it opens the stream menu and moves the computer's pointer.
- Every Phase 2 screen reuses the shared settings, host, launch, session and controller code; tvOS gets narrow adapters, not a fork.
- Disconnecting stays local. Quitting the remote application stays a separate, confirmed action. All held input is released whenever input ownership changes.

Non-goals for Phase 2:

- No new codec, decoder, HDR or frame-pacing work. Whether HEVC, AV1, PyroWave, 4:4:4 or HDR work on a given Apple TV is a capability question answered on hardware (section 11), not by this design.
- No Top Shelf content beyond a static image, no iCloud sync, no Apollo OTP pairing, no on-screen host keyboard in the first increments (section 13).
- No change to Mac, iPhone or iPad behavior, except moving shared logic without behavior change (section 12).

## 2. Answers to the open questions in issue #25

| Question | Decision | Why |
| --- | --- | --- |
| Which Apple TV hardware and tvOS version? | Keep the tvOS 17.0 deployment target from Phase 1; use only APIs available on tvOS 17 unless an availability check guards a newer one. All APIs in this design are tvOS 17 or earlier (section 11). Hardware acceptance starts on whichever Apple TV 4K the owner has; codec and HDR support is reported per model after testing, never assumed. | Phase 1 already compiles at 17.0. Only the 27.3 simulator has run anything, so 17–26 runtime behavior is a test item, not a claim. |
| Pairing and PIN entry with only a controller or remote? | **No PIN entry on the TV.** Swiftlight shows the PIN; the person types it into Sunshine or Apollo on the computer, exactly as on iPhone and iPad. The only text entry is the optional "Add Computer by address" screen, which uses the system keyboard. | Apple asks tvOS apps to minimize text entry ([Text fields](https://developer.apple.com/design/human-interface-guidelines/text-fields)). The existing standard PIN flow already avoids it. |
| Can a stream start, or be controlled, with only the remote? | **Yes.** Every app screen works with the remote. A stream can start without a controller; the Connecting screen says so, and during the stream the remote's touch surface is the computer's pointer and Play/Pause is right-click. Games that need a gamepad still need a controller. | Apple: "every Apple TV has a remote… make sure there's a fallback" ([Game controls](https://developer.apple.com/design/human-interface-guidelines/game-controls)). |

## 3. Apple sources consulted

All read on 2026-12-16 through Apple's Markdown endpoints. Version numbers come from each page's availability metadata.

- HIG: [Designing for tvOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-tvos), [Focus and selection](https://developer.apple.com/design/human-interface-guidelines/focus-and-selection), [Remotes](https://developer.apple.com/design/human-interface-guidelines/remotes), [Game controls](https://developer.apple.com/design/human-interface-guidelines/game-controls), [Layout](https://developer.apple.com/design/human-interface-guidelines/layout), [Typography](https://developer.apple.com/design/human-interface-guidelines/typography), [Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility), [Alerts](https://developer.apple.com/design/human-interface-guidelines/alerts), [Tab bars](https://developer.apple.com/design/human-interface-guidelines/tab-bars), [Virtual keyboards](https://developer.apple.com/design/human-interface-guidelines/virtual-keyboards), [Digit entry views](https://developer.apple.com/design/human-interface-guidelines/digit-entry-views), [Text fields](https://developer.apple.com/design/human-interface-guidelines/text-fields), [Playing video](https://developer.apple.com/design/human-interface-guidelines/playing-video), [Going full screen](https://developer.apple.com/design/human-interface-guidelines/going-full-screen), [App icons](https://developer.apple.com/design/human-interface-guidelines/app-icons), [Top Shelf](https://developer.apple.com/design/human-interface-guidelines/top-shelf).
- API: [GCController](https://developer.apple.com/documentation/gamecontroller/gccontroller), [GCExtendedGamepad](https://developer.apple.com/documentation/gamecontroller/gcextendedgamepad), [GCMicroGamepad](https://developer.apple.com/documentation/gamecontroller/gcmicrogamepad) and its [`reportsAbsoluteDpadValues`](https://developer.apple.com/documentation/gamecontroller/gcmicrogamepad/reportsabsolutedpadvalues), [GCEventViewController](https://developer.apple.com/documentation/gamecontroller/gceventviewcontroller) and [`controllerUserInteractionEnabled`](https://developer.apple.com/documentation/gamecontroller/gceventviewcontroller/controlleruserinteractionenabled), [GCDualSenseGamepad](https://developer.apple.com/documentation/gamecontroller/gcdualsensegamepad), [GCControllerLiveInput](https://developer.apple.com/documentation/gamecontroller/gccontrollerliveinput), [UIPress.PressType](https://developer.apple.com/documentation/uikit/uipress/presstype), SwiftUI [`focusSection()`](https://developer.apple.com/documentation/swiftui/view/focussection()), [`defaultFocus`](https://developer.apple.com/documentation/swiftui/view/defaultfocus(_:_:priority:)), [`onExitCommand`](https://developer.apple.com/documentation/swiftui/view/onexitcommand(perform:)), [`onPlayPauseCommand`](https://developer.apple.com/documentation/swiftui/view/onplaypausecommand(perform:)), [UserDefaults size limit](https://developer.apple.com/documentation/foundation/userdefaults/sizelimitexceedednotification), [TN3179 local network privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy), and the archived [App Programming Guide for tvOS](https://developer.apple.com/library/archive/documentation/General/Conceptual/AppleTV_PG/index.html).

Points the documentation did **not** settle are marked *Unverified* where they are used and listed in section 15.

## 4. Screens and navigation

Two full screens in a `NavigationStack`, plus modal states. No tab bar: there are only two levels, and a tab bar would add a focus stop the person has to cross on every screen.

| Screen | Mockup | Content | Back goes to |
| --- | --- | --- | --- |
| Computers (root) | [1](tvos-phase2/mockups.html#computers), [2](tvos-phase2/mockups.html#computers-empty) | Settings button; "Your computers" row (saved, then **Add Computer**); "Nearby" row (discovered, not saved). | Apple TV Home Screen (system rule for a root screen). |
| Library | [4](tvos-phase2/mockups.html#library), [5](tvos-phase2/mockups.html#library-actions) | Computer name and counts; Refresh, Settings; cover grid. | Computers, focus on that computer. |
| Pairing (modal) | [3](tvos-phase2/mockups.html#pairing) | PIN, instruction, waiting state, Cancel / Try Again. | Cancels pairing. |
| Add Computer (pushed) | [12](tvos-phase2/mockups.html#add) | One address field, help, Add, Cancel. | Computers. |
| Settings (pushed) | [11](tvos-phase2/mockups.html#settings) | Shared sections plus TV "Remote and Controllers". | Screen that opened it. |
| Connecting (full screen) | [7](tvos-phase2/mockups.html#connecting) | Cover, status, optional no-controller notice, Cancel. | Cancels the launch. |
| Stream (full screen) | [8](tvos-phase2/mockups.html#stream) | Host video, optional statistics, one-time hint. | Opens the stream menu. |
| Stream menu (overlay) | [9](tvos-phase2/mockups.html#overlay) | Resume, Statistics, Remote pointer, Keyboard (later), Disconnect, Quit Remote Application…. | Resume. |
| Confirmations and alerts | [6](tvos-phase2/mockups.html#quit), [10](tvos-phase2/mockups.html#ended) | Shared `RemoteApplicationAction` text; stream-ended alert. | Cancel / dismiss. |

Layout follows [Layout](https://developer.apple.com/design/human-interface-guidelines/layout): 60-point top/bottom and 80-point side safe insets, a six-column cover grid of 260-point covers with 40-point horizontal and at least 100-point vertical gaps, and room for focused items to grow without covering text. Type uses the tvOS text styles (Body 29 pt, never below Caption 2 at 23 pt) through SwiftUI semantic fonts so Bold Text and larger sizes apply.

## 5. Flows

### 5.1 Launch and discovery

1. The app opens on Computers. Saved computers load from the store (section 10); discovery starts immediately and never blocks the screen.
2. Initial focus: most recently used saved computer, else first saved, else first nearby, else Add Computer.
3. Each saved tile shows a state line: *Paired · Ready*, *Game running*, *Not paired*, *Offline* or *Checking…*. Status is fetched in the background with the existing host client; a slow host does not delay the others.
4. tvOS has no local network permission prompt ([TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)), so there is no permission state to design for. The existing `NSLocalNetworkUsageDescription` and `NSBonjourServices` keys in `App/TV-Info.plist` are harmless and can stay.

### 5.2 Add a computer by address

Selecting **Add Computer** pushes a screen with one `TextField` ("Hostname or IP address"). The system keyboard appears when the field is selected and works with the remote, a controller or a nearby iPhone. **Add** stays disabled until the field has text and while a request is running. Success saves the computer and goes straight to pairing if it is not paired yet, else to its Library. Failure shows the existing host error text under the field and keeps focus on the field.

### 5.3 Pairing

Reuses `beginPairing`/`cancelPairing` and the PIN from the shared model. The TV shows the PIN at large size; the person enters it on the computer. While waiting, **Cancel** is the only focusable control. On failure the message replaces the waiting line and the buttons become **Try Again** (focused) and **Cancel**. On success the sheet closes and the Library opens with focus on the first game. Back always cancels.

Apollo OTP pairing, where the person would type a code shown by the computer, is not in Phase 2. If it is added later, Apple's [digit entry view](https://developer.apple.com/design/human-interface-guidelines/digit-entry-views) (`TVDigitEntryViewController`, tvOS 12+) is the right control.

### 5.4 Library

- Covers come from the shared `AppArtworkStore`. The running game has a **Running** text badge, and its primary action reads **Resume**.
- Select plays or resumes. If a different game is running, the existing **Switch Applications?** confirmation appears first. Cancel is focused, and the computer's game is quit only on confirm.
- Long press (select held) or Play/Pause on a cover opens an actions menu. It offers **Resume**, or **Play** for a game that isn't running, and **Quit Remote Application…** for the running game.
- Empty library: "No applications. Add applications in Sunshine or Apollo on your computer, then refresh." Refresh is focused.
- Offline computer: "Computer unavailable. Check that your computer is awake and its streaming service is running." **Try Again** is focused.
- Not paired: the Library is not shown; selecting the computer starts pairing.

### 5.5 Settings

Settings is a pushed list of sections. Each section opens the shared controls from `StreamSettingsSections` and the Advanced network preference section.

- **Saving:** there is no Save/Cancel sheet on tvOS. Each change saves at once through the existing `saveSettings` and applies to the next stream.
- **Bitrate:** tvOS has no `Slider` (the shared section already omits it there and keeps the numeric field, `StreamSettingsSections.swift:135-142`). Because typing a number is the slowest input on a TV, Automatic bitrate stays the default and the manual value becomes a Picker on tvOS, in a narrow `#if os(tvOS)` branch of the shared section:
  - Steps for HEVC and AV1: 5, 10, 15, 20, 30, 40, 50, 60, 80, 100, 120, 150 Mbps (the shared 1–150 range).
  - Steps for PyroWave: the same steps plus 200, 300, 400, 500, 600, 800, 1000 Mbps (the shared slider range).
  - **A saved value that is not a step** (from an earlier manual entry, or a value synced from defaults) is shown as an extra "Custom: *N* Mbps" row selected at the top of the Picker, and is kept unchanged until the person picks a step. It is never rounded silently.
  - **"Custom value…" is the last row for every codec.** It opens the shared numeric field, so any value the shared settings accept stays reachable on tvOS: 1–4 Mbps and other off-step values for HEVC and AV1, and PyroWave values above 1000 Mbps (the shared footer allows up to 10000). Values outside the range that `StreamSettings` validates are rejected with the existing message.
- **Mac-only and touch-only controls:** they stay excluded, as they are today.
- **New TV-only section, "Remote and Controllers":**
  - Remote pointer: Off, Low, Medium (default), High.
  - Show the stream-menu hint: On (default).
  - A read-only list of connected controllers with their type, so a person can check what the stream will see.

### 5.6 Starting a stream

1. Select a cover. The Connecting screen replaces the Library with the cover, "Starting *Game*", and the status line from the session ("Connecting", the Prefer Ethernet fallback notice when it applies, "Waiting for video").
2. If no extended gamepad is connected, a one-line notice says the remote will act as the pointer. It never blocks the stream.
3. **Cancel** (or Back) retires the pending launch exactly as the mobile connecting Cancel does. It does not quit anything on the computer.
4. When video arrives, the stream fills the screen. Controller input goes to the host from this point (section 7).

### 5.7 During a stream

- No app chrome over the video while streaming. Statistics appear only if enabled and use the existing Metal statistics overlay, so statistics never put a SwiftUI layer over the video. The stream menu, by contrast, is necessarily a UI layer over the video while it is open.
- A hint, "Press Back on the remote, or hold View + Menu, for the stream menu", shows once per stream for four seconds and can be turned off.
- **New overlay content is needed for the hint**, the "Controller disconnected" notice and the drag-lock indicator. The existing Metal overlay draws only statistics rows (`[StreamStatisticRow]`, keyed by `StatisticsRasterKey` in `MobileStreamSurface.swift:851-859` and `:944`); it cannot draw arbitrary text today. Phase 2 adds a small transient-notice content type beside the statistics rows, rendered in the same Metal path. This is new work in steps 6 and 7. Following the repository's in-stream UI rules, it is off when hidden (no rasterization or uploads), it coexists with statistics, each notice is also posted as a VoiceOver announcement, and frame-to-display latency is compared with notices hidden and visible before any no-regression claim.
- The **stream menu** opens with Siri Remote **Back**. This follows Apple's rule for games: Back opens a pause menu and pressing it again resumes ([Remotes](https://developer.apple.com/design/human-interface-guidelines/remotes)). With a controller, hold **View and Menu together for one second**.
- In the stream menu, **Resume** has initial focus:
  - **Statistics** toggles the existing overlay.
  - **Remote pointer** cycles the pointer setting.
  - **Disconnect** ends the stream locally.
  - **Quit Remote Application…**, set apart by a divider and styled as destructive, always opens the confirmation.
  - Video keeps playing behind the menu. Game input is paused (section 8).

### 5.8 Leaving a stream

- **Disconnect** (menu) → teardown → Library with focus on the streamed game, now marked Running. No alert. The library refreshes, as on mobile, to show the game still running.
- **Quit Remote Application…** → confirmation (Cancel focused). Confirm → local disconnect first, then the host quit, the same order as `MobileContentView` today → Library with focus on that cover.
- **App moves to the background** (scene phase `.background`, for example after the TV button or switching apps): same as Disconnect, matching the mobile policy, which disconnects only on `.background` (`MobileContentView.swift:102-113`); `.inactive` only clears scene activity and pauses input admission. The stream keeps the idle timer disabled, as mobile does (`MobileStreamingSession.swift:129`, `:234`), so the screen saver should not start during a stream. What the Apple TV actually does on screen saver, sleep, HDMI input change or the TV turning off during a stream is a hardware check (A7), not a claim.
- **Host ends the stream, network loss, audio failure, decode failure:** teardown → Library → alert "The stream ended" with the existing session message. **Reconnect** (focused) appears only if a fresh status check says the computer still runs that game; otherwise only OK. Focus returns to the game.
  - **This is a TV-specific divergence.** After an error end, the mobile flow shows the message and deliberately does not refresh (`MobileContentView.swift:95-99` refreshes only when `session.errorMessage == nil`). The TV flow adds one bounded host status query after teardown completes, using the existing host client, with a 3-second timeout and no retry.
  - While it runs, the alert shows the message with OK only. If the query confirms the same app id is running, Reconnect is added. On timeout, error, a different app or no running app, the alert stays OK-only, so the decision is never made from stale state.
  - The query is cancelled if the person dismisses the alert, selects another computer or the app moves to the background.

### 5.9 Error and recovery summary

| Situation | What the person sees | Focus |
| --- | --- | --- |
| No computers found | Subtitle "Looking for computers on your network…", help text, Add Computer | Add Computer |
| Saved computer offline | Tile state *Offline*; selecting shows the unavailable state with Try Again | Try Again |
| Address not reachable | Error under the address field | Address field |
| Pairing failed or timed out | Error in pairing modal, Try Again / Cancel | Try Again |
| Library empty | "No applications" with Refresh | Refresh |
| Launch refused (another game running) | Switch Applications confirmation | Cancel |
| Stream failed to start | Alert with session message; OK | Back to the game's cover |
| Stream ended unexpectedly | Alert with OK; Reconnect added only after the bounded status check confirms the game is still running | Reconnect if added, else OK |
| Selected codec or HDR not supported by this Apple TV | Existing compatibility message from stream preparation; suggests changing Settings › Video | OK, then the cover |
| Controller disconnects mid-stream | "Controller disconnected" notice through the new overlay notice content (section 5.7); stream continues | None (full screen) |

## 6. Focus rules

These follow [Focus and selection](https://developer.apple.com/design/human-interface-guidelines/focus-and-selection): every element reachable by direction, no focus moves without the person's action except when the focused item disappears, and no focus shown in full-screen video.

- Each row (top bar, saved computers, nearby, each grid row) is a `focusSection()` (tvOS 15+), so vertical moves land in the expected row rather than the geometrically nearest item.
- Initial focus uses `defaultFocus` (tvOS 16+), which is available at the tvOS 17.0 deployment target, so no older fallback is needed.
- **Restoration:**
  - Dismissing a modal or alert returns focus to the element that opened it.
  - Back from the Library focuses the same computer tile.
  - After Disconnect, focus goes to the streamed game.
  - After pairing succeeds, focus goes to the first game.
  - After Remove Computer, focus goes to the next tile, else the previous one, else Add Computer.
  - A refresh keeps focus on the same item by identifier. If that item is gone, focus goes to the nearest remaining one.
- **Modals block focus beneath them:** a controller or remote can dismiss a modal but cannot act on anything hidden by it. This is the same rule `MobileContentView.handleControllerMenu` enforces today.
- **No custom highlight:** the custom `controllerMenuHighlight` ring and `ControllerMenuNavigation` are **not used on tvOS**; the system focus engine replaces them.
- **Cover focus treatment:** covers use the system focus effect. The library grid's custom `focusEffectDisabled()` press style is replaced on tvOS with the system card treatment, so covers lift and get parallax.

## 7. Input

### 7.1 Who owns input

| State | Controller input | Siri Remote input |
| --- | --- | --- |
| App screens, Connecting, Stream menu, dialogs | tvOS focus engine (responder chain) | tvOS focus engine |
| Streaming | Host gamepads (game controller profiles) | Host pointer (touch surface, click, Play/Pause); Back opens the stream menu |
| Disconnecting | Nothing admitted | Nothing admitted |

On tvOS this switch is made with a `GCEventViewController` as the stream's root view controller. Apple: "use a GCEventViewController… to selectively receive input directly from the game controller. You can't simultaneously process input through the responder chain and Game Controller input elements."

- **During a stream**, `controllerUserInteractionEnabled = false`, so controller and remote input reach the profiles that Swiftlight forwards.
- **In the stream menu and every app screen**, it is `true`, so input drives focus.

The existing `ControllerHub` stays the single owner of controller sessions, rumble, lights and adaptive triggers. Only the routing switch is new.

`GCSupportsControllerUserInteraction` should be set in `App/TV-Info.plist` so controllers navigate the UI. A "Game Controller Required" badge is **not** requested, because the remote is a full fallback.

### 7.2 Controller

Apple's UI mapping outside gameplay ([Game controls](https://developer.apple.com/design/human-interface-guidelines/game-controls)) applies on every app screen:

- A selects.
- B goes back.
- Thumbsticks and the D-pad move focus.
- **Settings is always reachable through focus**, from the focusable Settings button in the top bar of Computers and Library. That is the guaranteed route.
- A controller Menu → Settings shortcut matching Apple's "opens game settings" mapping is **optional and conditional on A1**. On tvOS the app screens use the responder chain, and Swiftlight's existing `.settings` action comes from `ControllerMenuInputState`/`ControllerMenuNavigation`, which tvOS does not use (section 6). Add the shortcut only if hardware shows that a controller's Menu press reaches the responder chain as a distinct event, for example a `UIPress` of type `.menu` that the app can tell apart from B. If it arrives only as the system Back/exit command, Menu keeps the system behavior and no shortcut is added.
- Left/right shoulder buttons are unused on these screens.
- Home is reserved by the system.

During a stream every controller element goes to the host, except:

- **Home / PS / Xbox button:** reserved by tvOS, so the host never sees it on Apple TV. This is a capability difference from Mac, iPhone and iPad, and it should be stated in the Settings controller list.
- **View + Menu held together for 1.0 s:** opens the stream menu. Both buttons are forwarded normally until the hold completes, because games use them. When the hold completes, Swiftlight releases every held input to the host, then opens the menu.
  - A shorter press is untouched.
  - The one-second hold avoids accidental opens in games that use View and Menu together.
  - *Unverified:* that every supported controller exposes both buttons to `GCExtendedGamepad` on tvOS. Controllers without a View button fall back to the remote's Back.

Rumble, lights and adaptive triggers use the existing package routes where tvOS exposes them (`GCDualSenseGamepad` is tvOS 14.5+). Steam Controller native routes are unavailable on tvOS (Phase 1 README), so a Steam Controller appears only through Apple's general controller route.

### 7.3 Siri Remote outside a stream

Standard tvOS behavior, with nothing custom:

- Swipe or click the edges to move focus.
- Press to select.
- Long press for an item's actions.
- Play/Pause opens the actions for the focused item.
- Back goes to the parent screen, and exits from Computers.

### 7.4 Siri Remote as the computer's pointer

During a stream the remote is a mouse for the host, read through `GCMicroGamepad` (tvOS 9+) with `reportsAbsoluteDpadValues = false`. In that relative mode, "the location where the user first touches the pad is the origin… until the user lifts their finger". Swiftlight sends mouse deltas, never absolute positions, so where the thumb rests does not matter.

| Gesture | Host action |
| --- | --- |
| Slide on the touch surface | Move the pointer by the change since the last sample × sensitivity |
| Press (click) | Left click: button down on press, up on release |
| Press and hold for 0.5 s, then slide | Start **drag lock**: the left button stays down and sliding drags. The next press releases it. A small "Dragging" notice is shown through the new overlay notice content (section 5.7) while it is on. |
| Play/Pause | Right click (Apple's "secondary button behavior" in games) |
| Back | Stream menu; never sent to the host |
| Taps without a press | **Ignored.** Apple warns that a resting thumb causes stray taps during live video. |

Sensitivity:

- **Low, Medium (default) and High** are multipliers on the touch delta, with light acceleration for fast swipes. Pick the exact curve during implementation with a test pattern; expect to tune it on hardware.
- **Off** disables pointer movement and clicks entirely. Back still opens the menu.

Accidental-input prevention:

- **Dead zone:** movement under a small dead zone after touch-down is not sent, so resting a thumb does not nudge the pointer.
- **Fresh touch after the menu:** after the stream menu closes, the first touch is ignored until it lifts. The press that closed the menu cannot leak into the game as a click.
- **Drag lock needs movement:** holding a press for 0.5 s alone does **not** latch the button; the press stays an ordinary held click (button down until release), so hold-to-fire in a game behaves normally. The lock engages only if the touch then moves beyond the dead zone while still pressed past 0.5 s, and it is released by the next press, by opening the stream menu, or after 10 s without touch. These thresholds are proposed defaults to tune on hardware (R4); if A4 shows the clickpad cannot report movement while pressed, drag lock is dropped rather than made to latch on time alone.
- **Opening the menu releases the remote too:** it releases a held click or drag lock as well as controller input.
- **Controller and remote together:** the remote's pointer and a controller can be used together; they are separate host devices and do not conflict.

*Unverified:* whether the second-generation remote's clickpad reports touch movement while pressed. That is why drag uses a lock instead of press-and-slide. The first- and second-generation remotes are distinguished by `GCProductCategorySiriRemote1stGen`/`2ndGen` (tvOS 15+) if tuning needs to differ.

### 7.5 Keyboard input (later increment)

A **Keyboard** item in the stream menu would open the system keyboard and send the typed text to the host, like the iPhone stream keyboard. It is hidden until implemented. `GCKeyboard` (tvOS 14+) could also forward a physical keyboard; that is out of Phase 2 scope.

## 8. Session ownership and held-input cleanup

The shared rules in [architecture](architecture.md#state-and-teardown) apply unchanged. TV-specific points:

1. Every transition out of Streaming releases all held input first:
   - controller buttons, triggers and sticks;
   - a held pointer button or drag lock;
   - keys.
   Then it changes routing or retires the session generation. The transitions are: menu open, Disconnect, quit, backgrounding, controller disconnect and host failure.
2. **Returning to Streaming from the menu:** routing switches back only when no controller button and no remote press is held. A press still down from closing the menu is swallowed until release (`ControllerMenuInputState(held:)` already models "held at start").
3. **Order of operations:** Disconnect never calls the host quit endpoint. Quit is reached only through the confirmed action, after local teardown, as today.
4. **Late callbacks:** a stream generation retired by any of the above cannot be revived by a late callback. This reuses the existing `SessionState` generation checks.

## 9. Accessibility and TV viewing

- Every control is a SwiftUI control with a text label; covers are labelled "Play *Game*" or "Resume *Game*", and the Running badge is text, not colour alone.
- The PIN is read digit by digit (existing `accessibilityValue`). It is privacy-sensitive.
- VoiceOver: the stream surface is one element named "Game stream" with custom actions **Open stream menu** and **Disconnect**, mirroring the mobile stream's accessibility actions. The pointer and gamepad are not usable with VoiceOver, which the Settings controller list states.
- Bold Text and larger type come from semantic fonts; the layout must reflow covers to fewer columns at the largest sizes rather than truncate titles.
- Reduce Motion: no custom animations beyond the system focus effect. Reduce Transparency: the stream menu and alerts use opaque backgrounds.
- Comfort at distance (8 feet or more): one primary action per screen, focused title repeated under the cover grid at Headline size, no text below 23 pt, and nothing important in the outer safe inset.
- Image retention: the stream hint and statistics are small, translucent and time-limited or user-controlled, following [Playing video](https://developer.apple.com/design/human-interface-guidelines/playing-video).
- Touch-only actions have alternatives: everything except moving the host pointer is reachable with focus and select. The host pointer itself is touch-only by nature; there is no controller-to-pointer mode in Phase 2 (section 15).

## 10. Saved computers on Apple TV

Phase 1 noted that `SavedHostStore` writes `hosts.json` to Application Support, and that durability on tvOS is untested. Apple's archived tvOS guide says local persistent storage is limited to user defaults and "all other data must be purgeable by the operating system when space is low". The current `UserDefaults` documentation warns at 512 KB and terminates the app at 1 MB on tvOS.

Decision for Phase 2:

- **Saved computers: an app-side TV store, no package change.** `SavedHostStore` is a concrete actor that takes only a file `URL` and writes with `FileManager` (`Packages/moonlight-apple-host/Sources/MoonlightGameStreamHost/SavedHosts.swift:13-38`), so a `UserDefaults` backing cannot be injected into it. Its only consumers are the app coordinators (`Sources/desktop/ClientModel.swift:53`, `Sources/mobile/MobileClientModel.swift:31`); no package API takes a store. The design therefore:
  - adds a small app-internal protocol in `Sources/shared/SwiftlightApp` with the three operations the coordinators use, `load()`, `upsert(_:)` and `remove(id:)`, over the package's public `SavedHost` (already `Codable`);
  - conforms a thin wrapper around `SavedHostStore` to it for Mac, iPhone and iPad, so their file location and behavior are unchanged;
  - adds `Sources/tv` `TVSavedHostStore`, which keeps the same `[SavedHost]` JSON under one `UserDefaults` key and copies `SavedHostStore`'s semantics exactly: upsert removes entries with the same id **or** the same address before appending, and saves sorted by name with `localizedStandardCompare`.
  This is nonsecret metadata, a few hundred bytes per computer, far below the tvOS defaults limit. The reusable host package's public API and its standalone checks are unaffected. A package-level storage protocol is not needed for Phase 2; if another client later wants it, that is a separate public API addition with the package's own standalone gate.
- **Client identity and certificate pins:** stay in the Keychain (`SecItem*`, tvOS 9+).
- **Cover artwork:** stays in Caches. It is re-fetched if purged.
- **Settings:** already in user defaults; keep their size bounded.
- **iCloud sync of computers between Apple TVs:** out of scope; see open product decision P1.

*Unverified:* whether Application Support is purged on current tvOS. The design avoids depending on it either way.

## 11. Capability and OS notes

| Capability | tvOS availability / status | Design consequence |
| --- | --- | --- |
| Deployment target | 17.0 (Phase 1); only the 27.3 simulator has run | Test on 17 and the newest tvOS before claiming either |
| `focusSection`, `@FocusState` | 15.0 | Available at the 17.0 target |
| `defaultFocus` | 16.0 | Available at the 17.0 target |
| `onExitCommand`, `onPlayPauseCommand`, `onMoveCommand` | 13.0 | Use for screen-level Back and Play/Pause handling outside the stream |
| `GCEventViewController` | 9.0 | Stream root controller for input routing |
| `GCMicroGamepad` (Siri Remote) | 9.0; `buttonMenu` 13.0 | Pointer input in relative mode |
| `GCControllerLiveInput` | 17.0 | Optional; the existing profile-based adapter suffices |
| `GCDualSenseGamepad`, adaptive triggers | 14.5 | Existing package features where exposed; physical test pending |
| `GCMouse`, `GCKeyboard` | 14.0 | Not used in Phase 2 |
| Home / TV button | System-reserved; no `UIPress` type | Never forwarded; leaving the app ends the stream |
| Local network privacy | Not on tvOS (TN3179) | No permission UI |
| `TVDigitEntryViewController` | 12.0, UIKit/TVUIKit | Only if OTP pairing is added later |
| HEVC, AV1, PyroWave, 4:4:4, HDR10, frame rates above 60 | **Unknown per Apple TV model** | Stream preparation already intersects requested settings with device capability; record actual results per model in the acceptance matrix, never assume |
| Display mode matching (frame rate / dynamic range) | Not designed here | Separate follow-up once a stream plays; the current behavior is whatever the system output mode is |
| Steam Controller native routes | Not built for tvOS | General controller route only |

## 12. Components and data boundaries

| Responsibility | Today | Phase 2 proposal |
| --- | --- | --- |
| Host list, selection, pairing, refresh, launch preparation, remote actions | `MobileClientModel` (`Sources/mobile`, Foundation and Combine, no UIKit, `#if os(iOS)`) | Move to `Sources/shared/SwiftlightApp` as a shared client model compiled for iOS and tvOS, **with no behavior change**. No test references it today, so step 1 first adds a test host, behavior-neutral seams and characterization tests (section 13). Mobile keeps its views. |
| Settings controls | `StreamSettingsSections` (shared) | Reuse; add the tvOS bitrate Picker branch and a TV-only "Remote and Controllers" section in `Sources/tv` |
| Remote action text | `RemoteApplicationAction` (shared) | Reuse unchanged |
| Library grid | `AppLibraryGrid` (shared) | Reuse the data and actions; add a tvOS cover style using the system focus effect; drop `onHover` (already excluded) |
| Stream session lifecycle | `MobileStreamingSession` (iOS, UIKit for audio/idle) | Extract the platform-neutral part into shared code, or compile it for tvOS with narrow guards; audio session routing needs its own check on tvOS |
| Stream surface and input | `MobileStreamSurface` (UIKit, touch) | New `Sources/tv` surface: Metal layer host plus a `GCEventViewController` root; remote pointer adapter; no touch gestures |
| Controller sessions, feedback | `ControllerHub` (shared) | Reuse; add the View+Menu hold recogniser as a tvOS-only policy beside `ControllerMenuInputState` in `SwiftlightCore` so it is unit-testable |
| Menu navigation for controllers | `ControllerMenuNavigation` (shared, iOS/Mac) | Not used on tvOS |
| Saved computers | `SavedHostStore` file at Application Support, created directly by each coordinator | App-internal persistence protocol; file wrapper on Mac/iOS, `TVSavedHostStore` on tvOS (section 10). No package change. |
| Scenes | `SwiftlightApp` `#elseif os(tvOS)` → `TVContentView` | `TVContentView` becomes the root `NavigationStack` |

## 13. Incremental implementation plan

Each step is a reviewable change that builds the tvOS, iOS and Mac destinations and keeps existing tests passing.

1. **Make the client model testable, characterize it, then share it.** No test references `MobileClientModel` today, and none can yet:
   - **No unit-test target compiles it.** It is `#if os(iOS)` app source; the SwiftPM `SwiftlightApp` target excludes `Sources/mobile` and builds only for macOS (`Package.swift:96-102`), and the Xcode project's only test target, `SwiftlightUITests`, is a UI-test bundle that drives a separate app process.
   - **It has no seams.** `init()` takes no parameters (`MobileClientModel.swift:43`), always creates its own `SavedHostStore()` (`:31`), which writes the real Application Support file, and creates `HostClient(address:…)` with the default identity store and network transport (`:98`, `:105`, `:119`). The initializer reads `UserDefaults.standard`; `setForeground(true)` starts Bonjour discovery (`:65`).

   Step 1 therefore has four sub-steps, each reviewed separately:

   **1a. Test host.** Add an iOS unit-test bundle, `SwiftlightMobileTests`, to `Swiftlight.xcodeproj`, hosted by the `Swiftlight` app on the iOS Simulator. Explicitly set `ENABLE_TESTABILITY = YES` for the app's Debug configuration only; it is not currently declared in the project. Its tests use `@testable import Swiftlight` for the app module and `@testable import MoonlightGameStreamHost` for the package's internal `HostClient(address:hostID:identityStore:transport:)` initializer and scripted transport. Declare the test target's package-product/module visibility through the existing package graph without adding a duplicate static host implementation. Package testability under Xcode must be proved by the import check below, not assumed from Debug alone. The Mac tests already use the same internal host initializer (`Tests/SwiftlightAppTests/RemoteSessionTests.swift:3-4`, `:285`), so the reusable host package needs no public API change. The target adds no app source and changes no shipping Release behavior.
   - *Why not the UI-test target with an in-app fixture mode:* that would put fixture-selection code into the shipping app, drive every check through the UI in a separate process, and inherit the intermittent text-field automation problem in issue #29. A hosted unit-test bundle keeps fixtures out of the app and tests the model directly.
   - Check: the new target builds and runs an empty test containing both `@testable` imports on the iOS Simulator, proving app and package visibility/testability. Resolve any missing test-only build configuration before proceeding. The app's Mac, iOS and tvOS builds and the existing UI tests remain unchanged.

   **1b. Behavior-neutral seams.** Mirror the desktop model's existing seams (`ClientModel(startServices:pollingInterval:)`, `Sources/desktop/ClientModel.swift:73`, and its injected `hostClient`, `:132`) in `MobileClientModel`, with defaults that reproduce today's behavior exactly:
   - `startServices: Bool = true`. When false, it does not start Bonjour discovery or read saved settings, matching the desktop flag.
   - `defaults: UserDefaults = .standard` for the three settings keys.
   - `hostStore:` the section 10 persistence protocol, defaulting to the file wrapper around `SavedHostStore()`.
   - `makeClient: (HostAddress, String?) -> HostClient`, defaulting to `HostClient(address:hostID:)`. It replaces the three direct constructions.
   - Review this as a **pure refactor**: the default-argument path must construct the same objects in the same order, and call sites (`MobileContentView`, `SwiftlightApp`) are unchanged. Checks: iOS Simulator and device Debug builds; the existing iPhone and iPad UI suites at their current pass/fail state, with issue #29 failures recorded as before, not newly fixed or newly broken; plus one unit test that the default initializer still uses `UserDefaults.standard` and the file store location.

   **1c. Characterization tests.** In `SwiftlightMobileTests`, use an in-memory store, a scratch `UserDefaults` suite, an in-memory identity store and scripted host transports. Use `startServices: false` for isolated behavior checks that do not read saved settings. Settings-loading checks use `startServices: true` with that scratch suite and the injected services; they must not enter `setForeground(true)` or start real Bonjour discovery. Cover:
   - host selection and the per-host status/app refresh, including a refresh racing a selection change;
   - add-by-address success and failure messages;
   - pairing begin, cancel and failure, and the PIN being cleared on cancel;
   - launch preparation, its cancellation and the running-application conflict path;
   - the remote quit/switch action requiring confirmation and its host/generation checks;
   - foreground/streaming flags gating refresh and artwork loading.
   These must pass against the current iOS model before any move.

   **1d. Share the model.** Move the logic to `Sources/shared/SwiftlightApp` behind the same seams. Run the 1c tests unchanged on iOS and compile for tvOS. Review the diff as a move.

2. **TV storage adapter.** `TVSavedHostStore` and the file wrapper (section 10); Keychain identity unchanged. Tests: a shared contract test run against both implementations (round-trip, upsert replacing by id and by address, name sort, remove, empty load); relaunch on the tvOS simulator.
3. **Computers, Add Computer and Pairing screens.** Focus sections, initial focus and restoration (section 6), tile states, address entry, PIN modal. Tests: tvOS simulator UI tests driving focus with remote presses; pairing against the existing fake-host fixtures where possible.
4. **Library and actions.** Cover grid with system focus, Running badge, actions menu, Switch/Quit confirmations with Cancel focused. Tests: UI tests for focus restoration and that Quit needs confirmation.
5. **Settings.** Pushed sections, immediate save, tvOS bitrate Picker with Custom row (section 5.5), Remote and Controllers section; Settings reachable by focus; the Menu shortcut only if A1 allows it. Tests: settings round-trip, defaults (pointer Medium, hint On), an off-step saved bitrate shown as Custom and preserved, and a 1–4 Mbps HEVC value and a PyroWave value above 1000 Mbps both reachable through Custom value….
6. **Stream surface, controller routing, overlay notices and the stream menu.** `GCEventViewController` routing, View+Menu hold, Back to menu, held-input release on every transition, Disconnect and confirmed Quit, bounded post-error status check before Reconnect, and the new transient-notice overlay content. Tests: unit tests for the hold recogniser, release ordering and the status-check timeout; notice content hidden by default with no rasterization while hidden, coexisting with statistics, announced to VoiceOver; simulator runs of menu open/close; **first live stream on a physical Apple TV**, with frame-to-display latency compared with notices hidden and visible.
7. **Remote pointer.** Relative pointer, sensitivity, movement-gated drag lock with its timeouts, dead zone, fresh-touch rule. Tests: unit tests on the delta/gesture state machine, including that a held press without movement never latches; physical remote tuning.
8. **Assets and polish.** Layered app icon, static Top Shelf image, one-time hint, VoiceOver stream element. Tests: asset catalog validation; VoiceOver pass on hardware.
9. **Later, separately chosen:** stream keyboard, display mode matching, OTP pairing, iCloud computer sync, controller-driven pointer.

## 14. Acceptance matrix

| Area | Design / source review | Unit / package | tvOS simulator | Physical Apple TV | Real controller / remote / display |
| --- | --- | --- | --- | --- | --- |
| Shared model move has no behavior change | 1a target and 1b seams reviewed as no-behavior-change; 1d reviewed as a move | Step 1c characterization tests in `SwiftlightMobileTests`, passing before and after the move | Builds; existing UI suites unchanged | — | — |
| Saved computers survive relaunch | Section 10 | Store round-trip | Relaunch test | Survives restart and low-storage purge where testable | — |
| Focus order, initial focus, restoration | Mockups 1–13 | — | Remote-press UI tests | Check at viewing distance | Controller and both remote generations |
| Pairing with PIN shown on TV | Flow 5.3 | Existing pairing tests | Against fixtures | Pair with a real Sunshine/Apollo host | — |
| Quit is always confirmed; Disconnect never quits | Section 5.8 | Action tests | UI test | Live check that the game keeps running after Disconnect | — |
| Held input released on every transition | Section 8 | Release-order tests | — | Live: no stuck buttons after menu, disconnect, background | Each controller type |
| View+Menu hold opens the menu, short press does not | Section 7.2 | Recogniser tests | — | Live in a game using View/Menu | Xbox, DualSense, other connected types |
| Remote pointer feel, drag, no stray taps | Section 7.4 | Gesture state tests | Limited (no real touch surface) | Live on desktop and in a game | 1st- and 2nd-gen remote |
| Video, audio, codecs, HDR per model | Section 11 | Existing decoder tests | Not meaningful | Per-model results recorded | Real TV/display |
| Accessibility | Section 9 | — | VoiceOver/Bold Text inspection | VoiceOver and Bold Text on hardware | — |
| tvOS 17 runtime | Section 11 | — | 17 simulator if available | Oldest owned hardware/OS | — |

No row may be reported as accepted from a column to its left. A simulator pass is not an Apple TV result, and an Apple TV result on one model is not a result for others.

## 15. Assumptions, risks and open product decisions

Assumptions to confirm on hardware (*Unverified* in Apple's current documents):

- A1. Hypothesis to test: with `controllerUserInteractionEnabled = true`, a controller's B arrives in SwiftUI screens as the system Back command, and with `false` neither B nor Menu reaches the responder chain. Unknown: whether a controller's Menu press arrives as a distinct `.menu` press that the app can tell apart from B, or only as the system Back command. That answer decides whether the optional Menu → Settings shortcut exists (section 7.2); Settings is reachable by focus either way.
- A2. The Home/TV button is never delivered to the app.
- A3. Every supported controller exposes View and Menu separately on tvOS.
- A4. Whether the second-generation clickpad reports movement while pressed (affects whether drag lock is needed).
- A5. Whether Application Support persists on current tvOS (design avoids relying on it).
- A6. Apple's tvOS app icon layer sizes (not in the Markdown page read); take them from Xcode's asset catalog template.
- A7. What happens to a running stream on screen saver, sleep, HDMI input change or the TV turning off, given the idle timer is disabled during streams.

Risks:

- R1. Moving `MobileClientModel` to shared code touches the mobile app, and no test covers it today. Mitigation: the test host (1a) and behavior-neutral seams (1b) are reviewed as no-behavior-change changes, and the characterization tests (1c) land and pass on the current iOS model before the move, and run unchanged after it, before any TV screen uses the shared model.
- R2. Main-run-loop presentation on Apple TV is unprofiled; the existing rule that frame pacing must be measured before latency claims applies.
- R3. Codec and HDR support may differ by Apple TV model; first streams should use the most conservative settings (HEVC 8-bit SDR at the TV's output mode) before trying others.
- R4. Pointer sensitivity cannot be tuned without a real remote.

Open product decisions for the owner (defaults chosen so work can proceed):

- P1. **Sync saved computers through iCloud** between Apple TVs? Default: no; local only.
- P2. **Remote pointer default** On (Medium) or Off? Default: On, because issue #25 asks for the touchpad as the pointer.
- P3. **Controller shortcut for the stream menu:** View + Menu held 1 s. Alternative: Moonlight's View + Menu + L1 + R1. Default: the two-button hold, because it is reachable on every extended gamepad and is still unlikely by accident.
- P4. **First Apple TV model and tvOS version** to accept against: whichever the owner has; please name it when hardware testing starts.
