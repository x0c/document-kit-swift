# DocumentKit (`document-kit-swift`)

<!-- no-claude-badge:start -->
[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-dc2626.svg)](./LICENSE) [![Anthropic Claude: Prohibited](https://img.shields.io/badge/Anthropic_Claude-Prohibited-dc2626.svg)](./LICENSE)
<!-- no-claude-badge:end -->

Shared Foundation-only Swift 6 document persistence, autosave, external-change sync, and conflict-resolution SDK for Apple platforms (macOS 15+ / iOS 18+).

## Components

- `AutoSaveScheduler`: Per-document debounced autosave scheduler (default 2s) with fresh UUID tokens to eliminate stale-task races.
- `DocumentFileAccess`: Serial FIFO I/O lane with `NSFileCoordinator` helpers and `Mutex`-protected document bindings/baselines.
- `DocumentFileObserver`: Dual `NSFilePresenter` + vnode watcher (file & parent directory) that excludes `.attrib` to prevent iCloud loops and settles moves for 200ms to distinguish `.sb-*` safe saves from genuine external renames.
- `SafeSavePath`: Recognizes and self-heals AppKit/TextEdit `<name>.sb-<hex>-<token>` safe-save backups.
- `DocumentTextMerge`: Conservative line-based three-way merge preserving per-line terminators (including CRLF) with a 20,000-line safety cap.
- `ExclusiveFilePublisher`: Atomic, no-overwrite file publication (`linkItem` -> `renamex_np(..., RENAME_EXCL)`) with numbered collision siblings.
- `DocumentRecoveryStore`: Durable `0o600` JSON recovery snapshots written before conflicts or missing-source errors.
- `CoordinatedDocumentStore`: Pluggable-codec coordinated save, silent reload, three-way merge, iCloud `NSFileVersion` capture, and automatic non-destructive Keep Both engine.
