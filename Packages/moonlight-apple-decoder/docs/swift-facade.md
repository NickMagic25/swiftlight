# Swift facade (`MoonlightAppleDecoder`)

`swift/MoonlightAppleDecoder` wraps the C ABI 2 engine for Swift consumers. It
imports only the `MoonlightAppleVideo` C module and calls the same engine as C
consumers. Public types require macOS 14, iOS 17 or tvOS 17.

## Synchronization

- Any thread may call any facade method. A facade-owned handle gate pins the
  native handle for each call. No lock is held across a C call or a user callback.
- `submit`, `waitForCapacity`, `drain`, `reset` and `close` called from inside a
  decoder callback throw `.reentrantCall`. The facade detects this through its own
  thread-local callback depth, before any pin, state change or wait. `metrics()`
  is callback-safe and returns nil once closing.
- The callback depth is per thread but process-wide across decoders, like the C
  engine's: calling decoder B (or creating a decoder) from inside decoder A's
  callback also throws `.reentrantCall`. Hand such work to another queue.
- `drain`/`reset` racing another operation throw `.busy`. Nothing happened: the
  decoder stays open and the generation is unchanged.
- `close()` atomically claims `closing` plus its own pin and joins other facade
  calls. A competing close gets `.closed`; it does not take a second closing pin.
  `waitForCapacity` waits in slices of at most 10 ms and re-checks `closing`, so
  a capacity waiter never blocks close.
- `waitForCapacity(timeout:)` converts its `Duration` totally and never traps:
  zero or negative polls once; a positive value is truncated to whole
  nanoseconds; `UInt64.max` nanoseconds or more (about 584 years, including
  `.seconds(Int64.max)`) waits indefinitely, as the C ABI's `UINT64_MAX` does.
- After `close()` returns normally, no callback runs later. `.busy` or
  `.reentrantCall` means close did nothing. Any other error still destroyed the
  decoder (the C destroy rule).

## Completion and ownership

- Each accepted access unit gets exactly one terminal `onCompletion`, including
  after the wrapper is abandoned. A thrown `submit` or `.wouldBlock` consumed
  nothing; the per-submit `context` is dropped.
- Completions run on any thread, possibly inline before `submit` returns. They are
  copied with `mav_completion_copy`. The optional stage tail is read with
  `mav_completion_get_decode_trace`; an absent or partial tail gives `trace == nil`.
- `DecodedVideoFrame` outputs are retained before the callback returns and stay
  valid after reset, close and decoder retirement.

## Retirement

The native decoder holds a retained core (`passRetained` context). The core is
released only after destroy returns something other than `WOULD_BLOCK` or
`REENTRANT_CALL`. Dropping the last wrapper reference retires the decoder:

- On a normal thread, retirement is synchronous.
- Inside a decoder callback, retirement is deferred to a facade retirement queue.
  That queue waits for the requesting callback frame to return and never waits
  inside it. The queue is shared: a user callback that never returns stalls
  every later deferred retirement in the process.
- Busy destroy results retry with capped backoff. Once the retry budget is spent,
  the core is intentionally leaked and accounted for in
  `VideoDecoder.abandonedLeakCount`; it is never freed while referenced.

Only a successful explicit `close()` or a completed retirement guarantees that
no callback runs later.

## Frame contract

`VideoFrame` exposes read-only `width`, `height`, `bitDepth`, `color`,
`contentRect` and `storage`. `VideoFrameStorage.pixelBuffer` carries a retained
`CVPixelBuffer`. `.gpuPlanes` carries a `GPUFrameLease` with three plane textures,
their `MTLDevice` and `Chroma`. Renderers hold the frame (and therefore its lease)
through command-buffer completion. Swift spellings map `mav_color` validity flags
to `has*` booleans, and `mav_gpu_frame` chroma values 1/3 to `Chroma.yuv420` /
`.yuv444`.

## Validation

`swift test` runs decoder corpus rows 1–14 and frame-contract rows 1–3 in one
serialized suite. They run against the production engine source, compiled with a
symbol-renamed, test-only fake backend (`MAVFakeEngine`). The fake backend can
also emit a `mav_gpu_frame` whose planes are runtime-conforming stand-in objects,
so the package `GPUFrameLease` adoption, lifetime past `close()` and single
release run without a GPU. These tests do not establish VideoToolbox hardware
decode, Metal output or visible presentation; the hardware-gated F3 test covers a
real-texture lease.
