---
name: workflow-map
version: "1.1"
last_updated: 2026-12-05
tags: [workflows, iso, build]
description: "Use when you need to understand how the Bluefin ISO builder workflows fit together or update workflow documentation for this repository."
metadata:
  type: reference
---

# ISO workflow map

## When to Use

Use this skill when you need to understand the repository's workflow topology, the LTS safety guardrails, or the role of a specific GitHub Actions workflow.

## When NOT to Use

Do not use this skill for implementation changes that belong in the workflow files themselves; use it for orientation and documentation only.

## Core Process

1. Read the workflow files and the repo's AGENTS guidance before changing behavior.
2. Use the workflow roles below to identify the correct workflow for the task at hand.
3. Keep the repo's LTS and promotion guardrails documented whenever the workflow behavior changes.

## Common Rationalizations

- "I already know the workflow layout." The repo's LTS caveats and testing workflow boundaries are easy to misread without the documentation.
- "The workflow name is obvious, so I can skip the map." That is how cross-workflow mistakes happen.

## Red Flags

- Re-enabling LTS scheduling without reviewing the documented breakage
- Treating `build-iso-lts-hwe-testing.yml` as a general testing workflow
- Forgetting that `promote-iso.yml` is manual and should not overwrite production during the LTS outage

## Verification

- [ ] The workflow file I changed is documented here.
- [ ] The repo's LTS safety guardrails are still accurate.
- [ ] The workflow map still matches the current `.github/workflows/` directory.

## Workflow roles

- `build-iso-stable.yml` — builds the stable ISO variants.
- `build-iso-lts.yml` — builds the LTS ISO variants; this workflow is intentionally left without a schedule because the LTS base image currently breaks Anaconda.
- `build-iso-lts-hwe.yml` — builds the LTS-HWE production variants.
- `build-iso-lts-hwe-testing.yml` — the only authorized workflow for `lts-hwe-testing` tags.
- `build-iso-lts-gnome-setup-testing.yml` — builds the LTS live ISO with the gnome-setup installer (not Anaconda) on its own, manual and weekly, into the testing bucket only as `bluefin-lts-gnome-setup-testing-x86_64.iso`; never promoted. See `lts-gnome-setup-iso/SKILL.md`.
- `build-iso-all.yml` — orchestrates the stable and LTS-HWE variants.
- `reusable-build-iso-anaconda.yml` — contains the shared matrix, build, torrent, and prerelease logic.
- `promote-iso.yml` — promotes testing artifacts into the production R2 bucket and GitHub release.
- `pull-request.yml` — runs build validation without uploading artifacts.
- `validate-renovate.yml` — validates the Renovate configuration.
- `skill-drift.yml` — warns when implementation changes land without a matching skill update.

## Operational notes

- The reusable build job runs `ublue-os/remove-unwanted-software` with `extra-squeeze` before dependency installation and checkout on both amd64 and arm64. Keep it at the start of the job because Titanoboa expands the source image's OSTree layers onto the runner. This provides disk headroom; it does not establish that a failed build ran out of space.
- `iso-smoke-test.yml` grants only the current runner user read/write access to `/dev/kvm` with a named-user ACL before each smoke invocation. Keep the device's owner/group and other-user permissions intact; the unchanged smoke harness retains its `kvm:tcg` accelerator selection.
- The cleanup action is pinned to the untagged `695eb75bc387dbcd9685a8e72d23439d8686cba6` commit from 2025-10-10. Do not label it `v10`: that was an upstream branch name, not a release tag. The released `v9` does not expose `extra-squeeze`; verify both tag provenance and inputs before changing the pin.
- `just check` and pre-commit validate formatting and syntax, not ISO build or installation success. Inspect the individual CI jobs: arm64 build failures are tolerated while upstream manifests are incomplete, and Stable E2E jobs are skipped if their prerequisite build fails.
- LTS non-HWE production promotion is disabled while the LTS build remains broken.
- Only `variant: stable` promotion is safe until the LTS issue is resolved.
- Flatpak lists are assembled at build time from `projectbluefin/common`'s `*system-flatpaks.Brewfile` files.
- Stable ISO artifacts are named `bluefin-classic-stable-x86_64.iso` (`main`) and `bluefin-classic-nvidia-stable-x86_64.iso` (`nvidia-open`) in `reusable-build-iso-anaconda.yml`, while still building from `ghcr.io/ublue-os/bluefin:stable` and `ghcr.io/ublue-os/bluefin-nvidia-open:stable`.
- Stable promotion matches only `bluefin-classic-stable-*` and `bluefin-classic-nvidia-stable-*` in the R2 filter (ISO, checksum, torrent, and manifest) and `bluefin-classic-stable-*.iso.torrent*` / `bluefin-classic-nvidia-stable-*.iso.torrent*` in prerelease asset selection. Pre-rename `bluefin-stable-*` and `bluefin-nvidia-open-stable-*` testing objects are excluded because they are older than the production legacy ISOs, and `rclone copy` leaves those legacy production objects untouched.
