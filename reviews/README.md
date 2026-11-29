# Review evidence

This folder holds the evidence that the current documents cite. Each report describes the revision that it names. No report establishes that a later revision passes.

| Evidence | Covers | Location |
| --- | --- | --- |
| Click-through recording, safe uninstall, and optimization release | 0.3.0 | [PR 13](https://github.com/Oiuhqw/sharex-mac/pull/13), [release](https://github.com/Oiuhqw/sharex-mac/releases/tag/v0.3.0) |
| Agent capture validation | 0.2.1 | [Validation report](../docs/AGENT-CAPTURE-VALIDATION.md), [PR 9](https://github.com/Oiuhqw/sharex-mac/pull/9), [release](https://github.com/Oiuhqw/sharex-mac/releases/tag/v0.2.1) |
| First agent capture release | 0.2.0 | [PR 8](https://github.com/Oiuhqw/sharex-mac/pull/8), [release](https://github.com/Oiuhqw/sharex-mac/releases/tag/v0.2.0) |
| Capture and editor verification | 0.1.6 | [Verification report](capture-0.1.6/capture-polish-verification.md), [PR 7](https://github.com/Oiuhqw/sharex-mac/pull/7), [release](https://github.com/Oiuhqw/sharex-mac/releases/tag/v0.1.6) |
| CPU and RAM measurements | 0.1.6 | [Performance assessment](capture-0.1.6/performance-finalization.md) |
| First multi-display implementation | 0.1.3 | [Assessment](multidisplay-0.1.3.md) |
| Security, resource use, and settings review | 0.1.2 | [Review](security-lightweight-0.1.2.md), [PR 3](https://github.com/Oiuhqw/sharex-mac/pull/3) |
| Source security audit | `e8f9596` | [Report](security-audit-2026-11-05/REPORT.md), [follow-up at `acfa92f`](security-audit-2026-11-05/FOLLOW-UP.md) |

The 0.1.6 native run recorded 938 checks: 929 passed, none failed, and nine were unverified. No relative speedup or complete leak-free claim is made.

The source security audit records 47 covered units, 85 source checks, and no confirmed vulnerability. It is not a security audit of any later version.

## Limits

The README lists the [checks that need a physical Mac](../README.md#check-on-physical-macs). Automated mixed-scale coverage uses deterministic frozen tiles on real 1x and 2x `NSScreen` geometry.

The 0.1.2 results on Intel are historical. Current releases support Apple Silicon only.

## Removed from the tree

The following material described revisions before 0.2.0 and no current document cited it. It stays in the Git history at tag `v0.2.1`.

- `reviews/`: the review rounds, sign-off files, and the raw E2E output of the first releases.
- `plans/`: the planning proposals.
- `formal/`: the output of the TLA+ model checker.
- `Fuzz/`: two libFuzzer entry points that no build used.

`formal/Capture.tla` models the first capture flow. No workflow checks it against the current code.

Notes that refer to `.audit/` name a local working folder on the development host. Git ignores that folder.
