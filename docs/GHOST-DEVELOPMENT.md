# Ghost development policy — Scan3D pilot

Established 2026-12-01. Pilot baseline: `747c6c7e3875340617fca32c3a47f6fc02e91d65`. Baseline CI status and physical installation have not been independently confirmed; the recovery branch is a source snapshot, not a certified release.

## Tracks
- `main`: stable release track; no direct experimental changes.
- `ghost`: isolated experiments using synthetic or explicitly approved test data. No production data, credentials or release publishing.
- `beta`: reviewed candidates promoted by pull request from Ghost after passing relevant checks.
- `recovery/2026-12-01-baseline`: source snapshot; keep unchanged. Create additional recovery snapshots for verified releases with build manifests and restoration tests.

## Promotion gates
1. Verify source commit and reproduce baseline tests; record toolchain and configuration.
2. Research alternatives, establish root cause and measurable acceptance criteria. Keep experiment-specific branches small and reversible.
3. Compare baseline and candidate on the same fixtures; record failures and tradeoffs, including CPU, memory, thermal load, accuracy and latency as relevant.
4. Require regression, integration, security and compatibility checks; no promotion based on simulated results alone. Ghost-to-beta and beta-to-main use pull requests with passing applicable checks. Do not bypass existing branch protections.
5. Produce commit-linked build manifests and SHA-256 of actual artifacts; sign through authorized channels only. Record native iOS and Windows build status separately.
6. For camera/LiDAR changes, require physical iPhone 14 Pro Max verification before declaring stable; check focus, rotation, freeze recovery, tracking, save/reopen and scan quality. For Windows changes, verify installation and relevant workflows on Windows. Never equate unit tests with physical verification.
7. Confirm data migration and rollback, retain prior known-good artifacts and document residual limitations. No paid services without user approval.

## Initial Ghost experiments
- Establish actual app baseline and test coverage; resolve missing 0.6.6 provenance before claiming CameraCore 0.6.7 integration.
- Compare camera frame backpressure, session lifecycle and watchdog recovery; avoid simultaneous competing camera sessions.
- Evaluate subject tracking, orientation mapping and LiDAR confidence filtering; validate against repeatable physical fixtures.
- Evaluate saved-scan integrity, reconstruction and validated mesh export. Keep iPhone capture and Windows processing independently testable.

## Evidence record
For each experiment record hypothesis, baseline/candidate SHA, test fixtures, commands, actual results, artifact checksums, physical test status, decision and rollback path. Distinguish proposed, simulated, software-tested, built, signed, installed and physically verified.

This document defines policy; it does not itself enforce branch rules, create CI jobs, install an app or establish a verified stable release.
