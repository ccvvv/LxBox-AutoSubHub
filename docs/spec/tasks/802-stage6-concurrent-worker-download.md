# 802 — Stage 6 concurrent worker download probe

| Field | Value |
|-------|-------|
| Status | In progress — implementation pushed to test branch; CI/device verification pending |
| Start date | 2026-12-23 |
| End date | — |
| Commits | — |
| Related specs | AutoSubHub diagnostic pipeline |

## Problem

Stage 6 currently serially switches the live Android VPN selector for each candidate, downloads only 1 MiB, and starts timing before DNS/connection/TLS setup. The diagnostics tab duplicates the service implementation. This makes the stage slow, couples concurrent work to one global selector, and does not implement the requested 5 MiB payload gate.

The existing native `probeGetUrl(tag)` path is not a substitute: its response-body contract is capped at 1 MiB, so it cannot prove a complete 5 MiB download.

## Goals

- Keep Stage 1–5 behavior and concurrency unchanged (`TCP=300`, other stages `20`).
- Stage 6 uses one isolated probe sing-box core with up to 10 independent workers.
- Each worker has its own selector and loopback HTTP proxy inbound; inbound routing is pinned to that worker selector.
- A worker processes one node at a time, selects that node on its own selector, verifies egress through its own proxy, downloads, then releases its client before taking another node.
- Workers are bounded by the number of eligible nodes (1–10); completion immediately frees a worker for the next node.
- Download exactly 5 MiB (5 × 1024 × 1024 bytes). Start the speed stopwatch on the first received body byte, excluding DNS, TCP and TLS setup.
- Enforce a 10-second hard wall-clock deadline from request start. Fewer than 5 MiB by the deadline is failure and never passes Stage 6.
- Calculate speed from the full 5 MiB and the first-byte-to-completion interval; apply the existing Stage 6 speed threshold.
- A node failure releases only that worker's connection and does not stop other workers.
- Unify the diagnostics tab and pipeline callback on the same Stage 6 runner.
- Preserve the candidate snapshot across 1000-node batches; do not stop/restart the probe core between Stage 5 and Stage 6.
- Do not alter Stage 1–5, their concurrency, candidate selection, receipt upload, or formal release branch.

## Implementation

Implementation now present on `autohub-integration` (CI/device verification pending):

- The probe config emits up to 10 worker-specific selector outbounds, loopback mixed inbounds, and leading inbound-to-selector route rules.
- The isolated native `ProbeSession` exposes a run-scoped selector RPC through its own `CommandClient`; no Clash API and no live VPN selector are involved.
- The shared Stage 6 runner uses bounded worker loops, per-task HTTP clients, direct-vs-proxy egress attribution, 5 MiB streaming, first-byte timing, and a 10-second hard timeout.
- The pipeline callback and diagnostics tab now call the same runner; the probe core remains alive between 1000-node batches.

1. Extend the candidate probe config with up to 10 loopback mixed-proxy inbounds, one selector outbound per worker containing the candidate node tags, and inbound-specific route rules targeting the matching selector.
2. Add a run-scoped native probe selector command that calls the existing probe CommandClient `selectOutbound(selectorTag, nodeTag)`; do not use the live VPN CommandClient or global selector.
3. Add a shared Stage 6 worker runner. Use one worker loop per selector, one HTTP client per active task, proxy only through that worker's loopback inbound, per-task egress verification, bounded streaming, exact byte accounting, and forced client close in all terminal paths.
4. Rework the batch callback so Stage 6 runs while the independent probe core remains active. Restore the user's VPN configuration/selection only where this task actually changed it; this worker path must not switch the user's VPN selector or start a second Android VPN.
5. Replace the duplicate sequential diagnostics-tab implementation with the shared runner.
6. Keep Stage 6 reporting separate from Stage 5 proxy-download results and preserve the existing handoff rule: only nodes that passed all five upstream gates enter Stage 6.

## Files

- `app/lib/services/autohub_candidate_config_builder.dart`
- `app/lib/services/autohub_candidate_runtime.dart`
- `app/lib/services/autohub_tun_stage_runner.dart` (rename only if necessary; avoid broad unrelated refactor)
- `app/lib/screens/diagnostics/autohub_tun_probe_tab.dart`
- `app/lib/screens/diagnostics/autohub_pipeline_tab.dart`
- `app/lib/vpn/cc_channel.dart` and `app/lib/vpn/cc_channel/models_probe.dart`
- `app/android/app/src/main/kotlin/com/leadaxe/lxbox/vpn/BgCcMethods.kt`
- `app/android/app/src/main/kotlin/com/leadaxe/lxbox/vpn/ProbeSession.kt`
- Focused tests for config construction, worker bounds, byte threshold, first-byte timing, timeout, and per-worker isolation.

## Risks and edge cases

- The probe core currently rejects starting while the live VPN service is running. Preserve this guard; Stage 6 must use the already-running probe session rather than trying to start a second core.
- Worker selector tags, inbound tags, route rules, and ports must be unique and internally consistent.
- A worker must never process two nodes concurrently; different workers must never share a selector or inbound.
- Port binding conflicts or a failed selector command are infrastructure/node failures and must not silently fall back to the live VPN route.
- HTTP status must be successful and all 5 MiB must be received; a partial body, redirect failure, early EOF, or timeout fails.
- Egress verification must use the same worker proxy before and after download; a mismatch discards that node's measurement without corrupting another worker's result.
- The current 1 MiB-capped `probeGetUrl` response API must not be used for the 5 MiB body.
- Do not claim emulator/device verification before an operator test.

## Verification

- Add focused tests for worker count clamping (0, 1, 9, 10, >10), unique worker selector/inbound/port wiring, and route-to-selector mapping.
- Add tests for exact 5 MiB pass, partial-body failure, first-byte timing, 10-second hard timeout, cancellation/cleanup, and independent worker continuation.
- Run affected Dart and Kotlin checks through CI; do not run a local APK build.
- Build a single arm64 APK from this feature branch with CI `build-fast` for operator testing. Do not merge into the formal/release branch.
- Device acceptance: confirm 10 active workers when at least 10 nodes are eligible, fewer workers for smaller pools, no selector cross-talk, accurate per-node egress attribution, and no Stage 1–5 behavior changes.

## Docs to update

- `CHANGELOG.md`: [deferred till release].
- `docs/ARCHITECTURE.md`: update the diagnostic pipeline/Stage 6 flow after implementation is verified.
