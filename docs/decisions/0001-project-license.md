# 0001 — D0: license for LSM's own code

Date: 2026-12-06. Status: decided.

## Context

Every source file needs an `SPDX-License-Identifier`. LSM's own code (guest agent, host bridge, protocol, scripts) had
no license. The projects LSM reads and borrows from most are copyleft: Stambha (GPL-2.0-or-later), reims-vgpu
(GPL-2.0-or-later OR LGPL-3.0-or-later), QEMU and Linux (GPL-2.0).

## Options

1. **`MIT OR Apache-2.0`** (Rust convention). Maximum reuse by anyone, closed forks allowed. Code from Stambha or reims
   cannot be copied in.
2. **Permissive by default, GPL-2.0-or-later per component** where a component needs GPL code. Works, but needs
   per-directory tracking and one-way rules (permissive → GPL only).
3. **AGPL-3.0-or-later.** Also covers modified versions run as a network service (window streaming is an obvious
   hosted business). Incompatible with GPL-2.0-only code; Stambha cannot take AGPL code back; many companies ban AGPL.
4. **GPL-2.0-only.** Cannot combine with Apache-2.0-only, GPLv3 or LGPLv3 libraries (some Rust crates are Apache-2.0
   only).
5. **GPL-2.0-or-later.**

## Choice

**GPL-2.0-or-later** for all of LSM's own code. `LICENSE` holds the GPLv2 text (FSF's current version).

## Why

- Code moves freely in both directions with Stambha and reims, the projects most likely to be borrowed from (Q1, a
  reims port, translator work).
- "-or-later" keeps Apache-2.0-only and (L)GPLv3 dependencies usable (combined under GPLv3 terms); GPL-2.0-only would
  not.
- The main losers under GPL are closed commercial clones and permissive projects such as WSM (Apache-2.0); neither is a
  goal. As copyright holder, the author can still contribute their own code to permissive projects.
- The guest agent may use Apple's frameworks: GPL's system-library exception covers OS components.

## Consequences

- Code copied from another project keeps that project's license in its SPDX line (e.g. BSD code from FreeBSD in kexts).
  It must be GPL-2.0-or-later compatible, or live in a separate program.
- Relicensing later needs every contributor's agreement, so decide again before accepting outside contributions if a
  change is ever wanted.
- The "engines stay behind the protocol" rule (AGENTS.md) is now about architecture, not licensing.
