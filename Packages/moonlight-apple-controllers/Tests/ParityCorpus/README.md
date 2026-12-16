# Swift/C parity corpus

Each `*.scenario` is declared once and replayed by two runners against the same Swift engine:

- the Swift runner, `Tests/MoonlightControllersCTests/ParityCorpusTests.swift`, over the Swift API
  (`ControllerManager`, `ControllerSession`, a Swift `NativeSteamControllerSource`, Core values);
- the C runner, `examples/CScenarioClient/main.c`, over the C facade (`moonlight_controllers.h`),
  a plain C program on its own `CFRunLoop` on the physical main thread.

Both write a normalized log; each is compared with the scenario's `*.golden`. Lines beginning with
`[c] ` record C-facade-only behavior (handle validity, retire/dispose, statuses) and are expected
only from the C runner. Steps written `c: …` exist only in the C facade (handles, notifications,
manager destroy, wrong-thread and reentrant calls, calls on a released owner) and the Swift runner
skips them; every other step has a real Swift form, and the Swift runner fails on a step it cannot
perform. Both runners therefore replay every scenario, and the Swift runner compares its log with
the golden's engine lines (all lines but `[c] `).

`@runners c` marks a row whose subject is C-facade behavior; `@runners both` one whose subject is
engine or Core behavior. A row whose golden has no engine line at all (currently r21) has nothing
for the Swift API to match: it must give `@swift-not-applicable <reason>`, and the Swift suite
reports it in a cancelled test with that reason instead of counting it as a pass.

Attachments are named `A1`, `A2`… and peripherals `U1`, `U2`… in order of first appearance.

The C runner checks two lifetime rules on every row: a session's options context is disposed once
and only after its sink's retire (`[c] options S dispose`), and a GATT dispose never runs inside a
GATT frame or twice. With `check-turns` it also flags a dispose that runs before a block queued
during the fire or retire that preceded it; that check is exact only when no facade turn is already
queued at that moment, so only scenarios arranged for it (r21) enable it.

No scenario touches a real controller, GameController device, IOHID, CoreBluetooth or a
permission prompt: sources are scripted, managers observe no GameController devices.

## Step language (one step per line, `#` comments)

| Step | Meaning |
| --- | --- |
| `manager [retry]` | Create the manager (no GameController devices); `retry` uses three 10 ms neutralization retries. |
| `begin S [nosource]` | Begin session S with a scripted custom source (or none). |
| `ready S` / `pause S` / `resume S` / `end S` | Session operations. |
| `query S` | Log whether S is active and quiescent. |
| `src S connected C TRANSPORT` / `src S input C BTN` / `src S removed C` / `src S battery C STATE PCT` | Publish from S's source (BTN: `none`, `a`, `ab`). |
| `src S input-thread C BTN` / `src S stop-complete` / `src S stop-complete-thread` | Background-thread ingress. |
| `src S motion C` / `src S attributes C` | Publish two motion samples / attributes (firmware time, build id); the C runner overwrites the borrowed buffers on return. BTN `lpad` touches the left pad. |
| `src S complete-in-stop` | The source completes its stop from inside `stop`. |
| `sink S arrival R…` / `sink S state R` / `sink S on-arrival end` / `sink S on-state end` | Sink answers and hooks (R: accepted, blocked, unsupported, failed). |
| `feedback S slot N KIND ARGS` / `feedback S att A KIND ARGS` | KIND: `rumble L H`, `settings CMD`, `haptic HEX`, `motion SENSOR HZ`, `light R G B`. |
| `drain` / `wait MS` | Run the main run loop until idle / for MS milliseconds. |
| `c: release S`, `c: destroy`, `c: notify S N`, `c: cancel N`, `c: cancel-in-fire N1 N2`, `c: present-call S`, `c: thread-call S`, `c: stale S`, `c: check-turns` | C-facade-only steps. |
| `flow new AUTH` / `flow ev EVENT ARGS` / `flow destroy` / `c: flow small CAPACITY` | Core Bluetooth flow owner; `small` offers a too-small command buffer. |
| `report BTN` / `battery-report STATE PCT` / `imu 42\|45\|47\|short` / `haptic-size ID` / `haptic-valid HEX\|-` | Core parsers and checks. |
| `link new C` / `link notify T` / `link written OK T` / `link read HEX\|nil T` / `link output OK T` / `link tick T` / `link rumble L H T` / `link haptic HEX T` / `link settings CMD HEX\|- T` / `link motion SENSOR HZ` / `link resume EPOCH` / `link restore` / `link destroy` | Core BLE link owner with a scripted GATT. |
| `link destroy-in-gatt` / `link flow-destroy-in-gatt` | Destroy (Swift: release) the link or the flow inside the next GATT callback. |

## Row map (design §7 and Addendum A)

| Requirement | Rows |
| --- | --- |
| §7 rows 1–2, 4–7, 9, 16 | r01, r02, r04, r05, r06, r07, r09, r16 |
| §7 row 3 (end inside arrival / state) | r03, r22 |
| §7 rows 8, 10, 11, 12, 14, 15, 18 | r08, r10, r11, r12, r14, r15, r05b |
| §7 row 13 (removed inside final releases) | r13; the nested `.hapticsRoute` half needs a GameController device and is not in the corpus |
| §7 row 17 (BLE) | r17, u04 (Core flow); the iOS central has no corpus row (it needs CoreBluetooth) |
| A: notifications (notify while active, fire after quiescence, cancel in another fire) | r11, r12, r18, r21 |
| A: callback-frame disposal | r20 |
| A: sink touch, motion, battery, attributes | r19 |
| A: Core utility routes | u01, u02, u03, u04, r17 |
