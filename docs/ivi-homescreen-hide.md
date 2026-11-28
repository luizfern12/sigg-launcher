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

## Step 3: wlr-foreign-toplevel minimize/restore (sigg-hide-v2)

Builds on Step 2 present gate. Goal: visual hide on Wayland/labwc by minimizing our own toplevel via `zwlr_foreign_toplevel_manager_v1`, while keeping parking+gate semantics.

### Design
- Protocol: vendored `wlr-foreign-toplevel-management-unstable-v1.xml` (swaywm/wlr-protocols, MIT/X11), scanner-generated with `EMIT_INTERFACE_TABLES`.
- `ForeignToplevelClient` (`shell/wayland/foreign_toplevel_client*.cc`): binds manager on registry, tracks handles/app_id/title/minimized/activated/fullscreen/maximized. `state` updates pending flags; `done` commits atomically and fires confirm only when own handle minimized==wanted. FindOwn requires synced initial pass; returns `ok/not-found(toplevel-not-found)/ambiguous/not-synced`. No "only one toplevel" fallback.
- Initial sync: Display ctor, after registry roundtrips and before `StartEvents()`, performs one blocking `wl_display_roundtrip` when manager is bound, then `MarkSynced()` (no reactor competition). Unbound manager marks synced.
- Threading: Wayland reactor `Display::ioc_` is `App::primary_ioc_`, different from platform TaskRunner strand. Hide start platform strand -> reactor post for FindOwn/minimize/confirm. Confirm/timeout reactor -> platform strand post for rollback/Show/MethodResult reply. Wayland requests only on reactor; `wl_display_flush` after minimize/restore/activate.
- Async channel: `sigg_launcher/window` hide/show return async replies on platform strand exactly once (`OnceFlag`). Hide: refuse if !CanParkVsync (`not-parked`), find own handle, set_minimized, wait `done` confirm (1s steady_timer reactor), then HideWithResult/park+gate. Timeout/failure: open gate, clear kAppHidden, unpark, schedule frame, send unset_minimized, reply `minimize-failed`. Show: restore+activate (keyboard seat; if no seat skip activate, log, activated=false), always Show() even if unconfirmed; reply restored/activated/unconfirmed.
- Diag probe reuses same view entry points.

### Status

| Item | Result | Notes |
|---|---|---|
| PresentGate unit tests | built/unit-tested x86_64 PASS | `test/unit_test/present_gate-test/test_case_present_gate.cc` |
| EGL gate before feedback/swap | built/unit-tested x86_64 PASS | present_with_info + PresentLayers |
| FlutterView Hide/Show gate coupling | built/unit-tested x86_64 PASS | gate opens on any kAppHidden clear |
| Damage-history invalidation | built/unit-tested x86_64 PASS | raster-consumed atomic request; not EGL-isolated unit test |
| Diag/build markers | built/unit-tested x86_64 PASS | drop-able commits |
| Foreign toplevel confirm unit tests | built/unit-tested x86_64 PASS | state-before-done, done confirms, timeout once, late event ignored |
| Step 2 Pi validation (present gate) | PASS | CI run `46171687166` / f3085656; A-D PASS as recorded below |
| Step 3 Aarch64 build/package | pending | CI on fork sigg-hide-v2 |
| Pi E1 smoke | pending | minimize confirmed, 0/0 hidden attach/commit, restore+frames |
| Pi E2 stress x20 | pending | 20/20, 0 hidden attach/commit, no minimize-failed |
| Pi E3 IVI_WL_VSYNC=0 | pending | not-parked, no minimize request |
| Pi E4 two instances | pending | ambiguous/refusal rollback if safe |

## Step 2 validation details (f3085656)

## Diag fix (f3085656)
- Fixed stress stall cause: recursive `std::function run_cycle` captured by value while empty (`hide_probe.cc` old :244) caused empty-call in gap handler. Replaced with `shared_ptr<StressRunner>`; timer handlers post to platform strand; handler bodies try/catch log `[HideProbe] stress handler exception`.
- `stress_cycle` set before `Hide()` and cleared after `Show()` so view emits `cycle K hide-complete/show-call`.
- `ArmShowToFirstPresent()` called before `Show()` in `DoShow()` and stress path; Run A now logs `show->first-present ms=N`.
- Local x86_64 build PASS; `ctest` 100% (41/41).
