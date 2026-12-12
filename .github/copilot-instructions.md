# powershell-ci Copilot instructions

## Purpose

Index of repository guidance for powershell-ci, the shared GitHub Actions workflows and composite actions for PowerShell projects. Rule text lives in `.github/instructions/`, how-to guidance in `.github/skills/`.

## Repository map

- `actions/` — composite actions used by the reusable workflows and callers
- `.github/workflows/` — reusable workflows (`tests.yml`, `publish.yml`, ...) plus this repository's own `ci.yml` and `release.yml`
- `scripts/` — repository scripts used by the release flow
- `examples/` — caller workflows to copy into a project
- `tests/` — Pester tests for scripts and workflow contracts
- `CHANGELOG.md` / `RELEASE_NOTE.md` — full history / caller-facing release notes (Keep a Changelog)

## Always

- Every change that alters behavior, inputs, outputs, defaults or documented usage under `actions/`, `.github/workflows/`, `scripts/` or `examples/` updates `[Unreleased]` in `CHANGELOG.md` and `RELEASE_NOTE.md` in the same change. Follow `.github/instructions/release-policy.instructions.md` and the `release-and-changelog` skill.
- Never move `[Unreleased]`, add release dates or edit `version.json` by hand; `.github/workflows/release.yml` does it on `main`.
- Write tests first for changed behavior and run `Invoke-Pester -Path ./tests` before handoff.
- Do not push, tag, or create or edit GitHub releases unless explicitly asked.
- When setting up or changing a project that calls powershell-ci, pin released tags and add `examples/dependabot.yml` as `.github/dependabot.yml`. Follow `.github/instructions/consumer-onboarding.instructions.md`.

## Task map

| Task | Entry point |
| --- | --- |
| Change actions, workflows, scripts or examples | `release-policy` instructions + `release-and-changelog` skill |
| Set up a project to use powershell-ci | `consumer-onboarding` instructions + `examples/` |
| Prepare a release | `.github/prompts/prepare-release.prompt.md` |
| Open a pull request | `.github/PULL_REQUEST_TEMPLATE.md` |
