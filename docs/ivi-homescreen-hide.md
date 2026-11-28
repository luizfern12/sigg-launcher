# ivi-homescreen hide/show (Step 2 present gate)

## Supported
- **Wayland EGL backend only** (`shell/backend/wayland_egl`). Vulkan/DRM backends do not implement the present gate; `FlutterView::Hide()` is refused when `CanParkVsync()` is false.
- Requires a usable vsync provider / vsync parking (`IVI_WL_VSYNC != 0`, `wp_presentation` usable as required by backend). Hide refusal is side-effect free.
- No foreign-toplevel integration yet (Step 3).

## Design

### Suspend reasons
`shell/view/flutter_view.cc` holds independent suspend reasons via `ivi::SuspendReasons` (`kAppHidden`, `kOutputDisconnected`, ...). Vsync parking is derived from "any reason set" (`SetReason` -> `backend->SetVsyncParked(parked)`). Hide/show only manipulates `kAppHidden`.

### Present gate
`shell/backend/present_gate.h` defines `backend::PresentGate` (mutex+condvar, `closed_`, `active_`).
- `TryEnter()/ScopedPresent`: raster thread, brief lock, increments `active_` when open.
- `Close(timeout_ms=200)`: platform thread sets `closed_`, waits for `active_==0` with timeout; keeps gate closed on timeout. Returns `{timed_out, wait_ms, executing_at_close}`.
- `Open()`: platform thread clears `closed_`; idempotent.

`FlutterView::HideWithResult()` (platform thread): checks `CanParkVsync()`, sets `kAppHidden`, closes present gate (after parking via SetReason path as implemented), logs timeout but keeps gate closed. Returns `{parked, gate_timed_out}` over `sigg_launcher/window` hide channel.

`FlutterView::Show()` (platform thread): no-op if not app-hidden. Opens present gate whenever `kAppHidden` clears, before `SetReason(kAppHidden,false)`, regardless of other suspend reasons. If other reasons keep view parked, returns with gate open. When unparked, posts `FlutterEngineScheduleFrame()`.

### EGL integration
`shell/backend/wayland_egl/wayland_egl.cc`:
- `present_with_info`: gate checked before `RequestPresentationFeedback()`. Skipped present calls `MarkPresentSkippedByGate()`, `presentation_->Discard()`, increments diag counter, returns `true` without swap/feedback/commit.
- `PresentLayers`: single `ScopedPresent` entered before feedback/commit; held across fast path (`BlitBackingStoreToWindow`) and general composited swap at end of function. Skipped present does same no-swap/no-feedback/no-commit return.
- `BlitBackingStoreToWindow` swaps but is only called from `PresentLayers` fast path under the already-held gate scope.

### Damage-history invalidation
Wayland EGL uses buffer age / partial repaint (`m_damage_history`, `m_existing_damage_map`, `populate_existing_damage`). A gate-skipped present means frame damage was not pushed and swap did not happen; history may omit the skipped frame, risking stale regions after reopen.

Fix: `MarkPresentSkippedByGate()` sets `m_skipped_since_open` (raster). `InvalidateDamageHistoryIfSkipped()` (platform, Show) exchanges it and sets `m_damage_invalidate_requested`; it does **not** clear history. `ConsumeDamageInvalidationRequest()` (raster, start of `populate_existing_damage`) clears `m_damage_history` and sets `m_damage_invalidate_remaining = kDamageInvalidatePresents` (4, age-4 fallback / typical <=4 swapchain depth assumption). While remaining > 0, populate reports full-surface existing damage; successful swaps decrement remaining. `SIGG_DISABLE_DAMAGE_INVALIDATE=1` disables invalidation for A/B diag.

Thread ownership: `m_damage_history`, `m_existing_damage_map`, `m_damage_invalidate_remaining` raster-only; `m_skipped_since_open` raster set / platform exchange; `m_damage_invalidate_requested` platform set / raster consume.

### Diag (drop-able)
`IVI_HIDE_DIAG=1`/`SIGG_HIDE_PROBE=1` counters: swaps, presents, batons, gate_skipped, gate_close, gate_timeout, gate_wait_ms, gate_exec_at_close. `SIGG_HIDE_MARK_STDERR=1` emits `[HideMark]` markers to stderr for phase awk. Gate-only probe: `SIGG_GATE_ONLY_PROBE=1` closes gate without parking vsync. Stress: `SIGG_HIDE_STRESS=N`. Build identity: `[Build] sha=... built=... gate=present_gate diag=hide_probe`.

## Commit-path classification

| Path | file:line | Scope decision | Notes |
|---|---:|---|---|
| `present_with_info` | `shell/backend/wayland_egl/wayland_egl.cc:~360+` | In scope / gated | Gate before feedback; no swap/commit/feedback on skip. |
| `PresentLayers` fast path | `shell/backend/wayland_egl/wayland_egl.cc:1254,1218` | In scope / gated | Under PresentLayers ScopedPresent. |
| `PresentLayers` general path | `shell/backend/wayland_egl/wayland_egl.cc:1474` | In scope / gated | Same ScopedPresent scope; comment documents no nested TryEnter. |
| Base-surface placeholder / resize | `shell/wayland/window.cc:200,579-581` | Out of scope for Step 2 gate | Window/resize bookkeeping; not Flutter EGL present swap. Evaluate in Step 3/commit audit. |
| Cursor commits | `shell/wayland/display.cc` cursor paths | Out of scope for Step 2 gate | Cursor plane/protocol; not app EGL buffer swap. |
| `shell/view/compositor_surface.cc:216` | compositor surface | Out of scope for Step 2 gate | Needs targeted audit; not in EGL present callback path. |
| `PresentLayerDirect` name | n/a | N/A | No symbol in this tree; audited 1474 swap is inside PresentLayers. |

## Status

| Item | Result | Notes |
|---|---|---|
| PresentGate unit tests | built/unit-tested x86_64 PASS | `test/unit_test/present_gate-test/test_case_present_gate.cc` |
| EGL gate before feedback/swap | built/unit-tested x86_64 PASS | present_with_info + PresentLayers |
| FlutterView Hide/Show gate coupling | built/unit-tested x86_64 PASS | gate opens on any kAppHidden clear |
| Damage-history invalidation | built/unit-tested x86_64 PASS | raster-consumed atomic request; not EGL-isolated unit test |
| Diag/build markers | built/unit-tested x86_64 PASS | drop-able commits |
| Old smoke run (pre-gate binary) | invalid: binary lacked the gate | strings count 0 for gate/HideMark/Build; hidden-phase attach observed but not attributable to gate |
| Aarch64 build/package | PASS | CI `sigg-pi-build` run `46171687166` (f3085656), artifact `ivi-step2-f3085656.tar.gz`, sha256 `bfbdd109f67f9a213c9ed884eee09fa72e944b645add03b4f4778f09532ac11b`, Pi `[Build] sha=f3085656 built=Nov 28 2026 17:41:46 gate=present_gate diag=hide_probe` |
| Pi smoke A | PASS | `runA-smoke.log`: hide-complete/show-call markers present; `[HideProbe] show->first-present ms=20`; no homescreen left running |
| Pi stress B | PASS (gate evidence) | `runB-stress.log`: `cycles_done=50 stress_complete=1 stress_handler_exceptions=0 hidden_attach=0 hidden_commit=0 gate_skipped_sum=4` (gate_skipped from diag counter, not wayland attach/commit). Timeout-killed after completion; no homescreen left running |
| Pi gate-only C1 | PASS | `runC1-gate.log`: `open attach_with_buffer=1072 commit=1073`, `closed attach_with_buffer=0 commit=0`; gate close/open markers present; screenshot `/tmp/step2-autopilot/shots/runC1-shot.png` |
| Pi gate-only C2 (SIGG_DISABLE_DAMAGE_INVALIDATE=1) | PASS | `runC2-gate-nodi.log`: `open attach_with_buffer=1044 commit=1045`, `closed attach_with_buffer=0 commit=0`; screenshot `/tmp/step2-autopilot/shots/runC2-shot.png` |
| Pi no-vsync refusal D | PASS | `IVI_WL_VSYNC=0`: `[WaylandEglBackend] wp_presentation unusable...`; `[FlutterView] view 0: hide refused; this backend cannot park vsync...`; no hide-complete/gate-closed |

## Diag fix (f3085656)
- Fixed stress stall cause: recursive `std::function run_cycle` captured by value while empty (`hide_probe.cc` old :244) caused empty-call in gap handler. Replaced with `shared_ptr<StressRunner>`; timer handlers post to platform strand; handler bodies try/catch log `[HideProbe] stress handler exception`.
- `stress_cycle` set before `Hide()` and cleared after `Show()` so view emits `cycle K hide-complete/show-call`.
- `ArmShowToFirstPresent()` called before `Show()` in `DoShow()` and stress path; Run A now logs `show->first-present ms=N`.
- Local x86_64 build PASS; `ctest` 100% (41/41).
