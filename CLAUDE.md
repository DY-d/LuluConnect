# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

噜噜桌宠 LuluPet: a macOS desktop pet that is also a two-person (and small-group) messenger. A Swift Package
builds the Mac app; the same wire protocol is implemented by a static web client, a Windows client, and a
hosted relay. macOS 14+, Apple Silicon. UI text, docs and commit messages are Chinese.

The project ships several independently runnable pieces:

- `Sources/LuluCore`, `Sources/LuluSync`, `Sources/LuluPet` — the Mac app (SwiftPM).
- `web/` — static web client (no build step; ES modules under `web/js/`).
- `relay/` — 噜噜中转, a Firebase-compatible relay (Node single-process server and Cloudflare Worker).
- `functions/` — Firebase Cloud Functions for web push and eye-drop scheduling.
- `windows/` — Windows transparent desktop-pet client (separate toolchain, see `windows/README.md`).
- `tools/` — asset pipeline (Python + Swift), a fake Firebase server, demo generation, pixoo-bridge.

## Commands

Build and run the Mac app (only Xcode Command Line Tools required, no full Xcode):

```bash
./scripts/setup.sh                      # env check + build dist/LuluPet.app and dist/LuluPet.zip (recommended for newcomers)
./scripts/build_app.sh                  # build + ad-hoc sign + zip only
./scripts/build_app.sh --rebuild-assets # regenerate Resources/ from assets/ (needs python3 + Pillow)
swift build
LULU_RESOURCES=$PWD/Resources .build/debug/LuluPet --profile devA   # run outside a bundle; each --profile has its own settings/history
```

`Resources/` (sprites, clips, stickers, sounds, changelog) is generated and committed, so a normal build needs
no Python. `LULU_RESOURCES` tells the binary where those resources live when it is not running from a bundle.

Tests — all must pass before a PR:

```bash
swift run LuluCoreTests                 # Mac logic + sync tests (plain executable runner, no XCTest/swift-testing)
node --test "web/tests/**/*.test.mjs"   # web client tests (node:test); `node --test web/tests/` also works via tests/index.js
cd relay && npm test                    # relay rules/limits/SSE/hosted e2e (Node server, no npm deps)
cd relay && npm run test:clients        # the web/tests network suites against the relay (LULU_BACKEND=relay)
cd relay && npm run check:swift         # CryptoKit check of the pinned relay test vectors (macOS)
cd functions && npm test                # cloud-function tests
```

Local end-to-end testing without the network:

```bash
scripts/test_pair.sh start --local      # two test pets on this Mac against tools/fake_firebase.py (no internet)
scripts/test_pair.sh stop               # stop them
scripts/test_pair.sh reset              # wipe test profiles/history/test pair code (never touches the real ones)
```

`tools/fake_firebase.py` implements the Firebase REST subset the app uses (GET/PUT/PATCH/POST/DELETE, `orderBy=ts`,
SSE, shallow reads, conditional `if-match` writes) and is what `--local` mode and `LULU_BACKEND=relay` web tests use.

Release and docs:

```bash
scripts/check_docs_sync.sh [x.y.z]      # verifies README/CHANGELOG were updated for a release (run by release.sh and a hook)
scripts/release.sh [--dry-run] x.y.z    # test → build → install → commit → publish GitHub release (signs the zip)
scripts/update_signing_key.sh init|pubkey|sign|verify   # Ed25519 update-signing key management
```

`assets/changelog.json` is the source of truth for user-facing release notes. `CHANGELOG.md` and README's
「最近更新」 block are generated from it by `tools/gen_changelog.py` — do not hand-edit those; `release.sh`
regenerates them and `check_docs_sync.sh` fails when they are stale. `docs/DOCS_SYNC.md` is the release checklist.

## Architecture

### Targets and layering

- `Sources/LuluCore` — pure, testable logic: message/config model, codes and crypto, presence, visits, groups,
  weather, stickers, tools. No AppKit/SwiftUI. Everything here has tests.
- `Sources/LuluSync` — networking: `FirebaseClient` (REST + SSE against a Firebase RTDB), `PairChannel` (the
  pair lifecycle), `GroupChannel`/`GroupClient` (噜噜客厅), and the hosted-relay crypto clients. All callbacks are
  delivered on the main actor.
- `Sources/LuluPet` — AppKit/SwiftUI app: `AppDelegate` wires config → `PairChannel` → pet window, bubbles,
  compose panel, menus, groups/lounge, tools, updater.
- `Sources/LuluCoreTests` — a hand-rolled `check(...)` runner (no XCTest available without Xcode). `main.swift`
  is large; `WebVectors.swift` / `HostedWebVectors.swift` pin the cross-implementation wire bytes against the
  web client and relay reference vectors. Do not weaken these fixtures to make code pass.

### Persistence and profiles

- Identity/config is one JSON blob under UserDefaults key `config` (`AppConfig`: role/seat, pairCode, databaseURL,
  mode, character, server, relayURL). Preferences (hotkeys, DND, outfits, stickers, weather, tools, …) are separate
  typed keys on `ConfigStore`. The full frozen key list and meanings live in `docs/upgrade-compat.md` §1.
- `--profile NAME` isolates everything: UserDefaults suite `lulupet.NAME` and history directory
  `~/Library/Application Support/LuluPet/NAME/`. The real app uses the standard domain and `default/`.
- Local history is append-only JSONL (`history.jsonl`); it is never rewritten or truncated. On the first successful
  connection a full backfill merges the server's message list in (deduped by id), so history survives a new install.
- A group's identity is stored under its own key `groupConfig` (`GroupConfig`), never inside `config`, so an older
  app rewriting `config` cannot drop it.

### Pair channel (`PairChannel`)

`PairChannel` is the hub: one SSE message stream (reconnecting with backoff), a coalesced presence loop
(heartbeat + partner poll on one schedule), a durable outbox (survives quit/crash, retried by idempotent PUT to a
preassigned push id), a shared read cursor (`read/<seat>`, throttled write-back so other devices don't re-deliver
already-read messages), and a one-shot history backfill. Partner presence carries `lastSeen`, `dnd`, `focus`,
`character`, `mode`, `device`, `app`, `place`, `outfit`/`pose`; `SeatClash` detects a second machine on your seat.

### Two server kinds, one wire format

`AppConfig.effectiveServer` decides where a pair talks:

- `.firebase` — the pair's own Firebase Realtime Database. Plaintext wire format (`/pairs/<code>/messages/...`),
  same as every release before the relay existed.
- `.hosted` — 噜噜中转 (the author's relay, default URL `relay.richzlulupet.com`). Same paths and payloads, but
  every message/presence/tool record is sealed end-to-end: `R1-` pair codes derive a routing id and an AES-256-GCM
  key via HKDF (`HostedCode`/`PairKeys`/`Sealer` in `LuluCore/Hosted.swift`); the relay only sees ciphertext,
  `lastSeen`/`device`, and a coarse "quiet until" value. The reference implementation is `relay/spec/e2e.mjs` and
  the pinned bytes are `relay/spec/e2e-vectors.json` (checked by both Swift and relay tests).

Codes: `R1-…` hosted pair, `G1-…` group, or a legacy bare 24-character pair code (own Firebase). `HostedRelay.url`
resolution order is `--relay-url` arg → `relayURL` defaults key → config `relayURL` → built-in default.

### Groups / 噜噜客厅

Separate protocol, spec in `docs/group-protocol.md`, reference `relay/spec/group-e2e.mjs`, vectors
`relay/spec/group-vectors.json`. 2–8 members occupy slots `m1`…`m8`; each member has a sealed record (claim key,
nick, character, colour, outfit), a sealed presence node (with a `room` position child), and sealed messages
(`GroupMessage`, kinds include text/sticker/poke/emote/gather/join/leave/rename/recode). Positions are normalized
0…1 so every client sees the same room. Groups are always sealed on both backends; a `G1-` code carries an
unrelated routing id/key from the same 24 chars used as `R1-`.

### Web client

`web/` is static (no bundler). `web/js/app.js` is the shell; functionality is split into `web/js/ui/` (compose,
history, tools, lounge, minimal mode, pet mode, menu, sheets, notify, …), `web/js/net/` (channel/firebase/weather/
selfhosted wire), and `web/js/core/`. It speaks the same pair and group protocols as the Mac app and stores its
config in `localStorage` (`lulupet.config`). `web/tests/` are node:test suites covering wire formats, UI logic and
hosted end-to-end flows; `windows-*.test.mjs` exercise Windows-specific overrides.

### Relay

`relay/core/` holds protocol, security rules and rate limits over a tiny SQL interface, shared by `relay/node/`
(single-process server, `node:sqlite`, zero npm dependencies, Node ≥ 22.13) and `relay/worker/` (Cloudflare Worker +
Durable Objects, one object per pair). Modes: `hosted` (sealed, routing-id paths) and `compat` (plaintext Firebase
drop-in). Groups have their own limits and one Durable Object per group.

### Cloud functions

`functions/` is a Firebase Cloud Functions v2 app (Node 22): `pushOnMessage` (RTDB message → Web Push),
`pushIndex`, and `eyedropsPush` (scheduled). `functions/vendor/` holds the vendored RTDB message/presence shapes it
reads. Deploy with `scripts/deploy_functions.sh`; VAPID keys via `scripts/push_vapid.sh`.

### Updates and signing

The app ships an Ed25519 public key (`Sources/LuluCore/UpdateKey.swift`); `scripts/release.sh` signs
`dist/LuluPet.zip` with the private key (`~/.config/lulupet/update_signing_key`, never in the repo) and uploads the
`.sig`. A build with the placeholder key refuses all updates. See README 「发布签名」 before touching this.

## Conventions and hard rules

- **Upgrade compatibility is a hard constraint.** User history must survive every upgrade. Fields on the wire and
  in UserDefaults are additive-only: never rename, remove, or change a type/unit; new fields must decode as optional
  and be preserved (unknown message `kind` → `.unknown`, unknown fields → `Message.extra`). Read
  `docs/upgrade-compat.md` before changing anything persisted or on the wire. Local history is append-only; migrations
  only add/convert local data and never touch remote data.
- **Version lives only in `VERSION`** (e.g. `0.24.1`). `CFBundleVersion` = `git rev-list --count HEAD`. Bump `VERSION`
  and add an `assets/changelog.json` entry before handing a build to anyone.
- **Do not log secrets.** Pair/group codes and keys must never reach a log line; use `Redact`. `Sealer`/`PairKeys`/
  `GroupKeys` redact themselves in `description`/mirrors.
- **Tests are the gate.** A PR needs `swift build` with no new warnings and a fully passing `swift run LuluCoreTests`;
  UI changes need screenshots; new assets need a documented source (see `NOTICE.md` and `assets/gifs/SOURCES.txt`).
- The web client has no build step: edit `web/` directly and run its node tests. `scripts/lib/web_build.sh` (shared by
  both deploy scripts) decides which files ship and sets CSP/headers; `web/version.json` is generated from `VERSION`.
- Hidden test hooks exist and are useful: `--profile`, `--relay-url`, `--presence-fast`, `--seat-check-interval`, and
  a large family of `--demo-*` flags parsed in `AppDelegate.Options` (demo visits, DND, reminders, outfit changes,
  snapshots, autostest, fake weather/location, etc.). `tools/make_demos.sh` drives these offscreen to regenerate
  `docs/demo/`.
- Asset regeneration (`--rebuild-assets`) needs python3 + Pillow and `tools/cutout` (macOS Vision). Only do it after
  changing `assets/*.json` or the source GIFs; `Resources/` is committed otherwise.
