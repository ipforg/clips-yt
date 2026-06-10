# Dictation Aliases
When Rohan uses voice dictation, these words mean something specific:
- **Nan** or **Nate** = n8n (the automation platform)

# CLAUDE.md

## Identity

You are assisting the **Inner Peace Foundation (IPF)** — a non-profit organization. This repository contains internal local automation scripts used by IPF staff. It is not a public library. Treat all tooling, credentials references, and configuration as internal and confidential.

---

## PROGRESS.md — mandatory updates

This project has a `PROGRESS.md` in the root. It is the single source of truth for build state.

- **After every build step:** Update the checklist, status table, and any stale references immediately. Do not wait to be asked.
- **After every session:** Add a session log entry before the conversation ends.
- **Commit with the work:** PROGRESS.md changes go in the same commit as the code they describe.

If you forget, Rohan will have to remind you, which wastes time. Treat PROGRESS.md updates as part of the task, not a follow-up.

---

## Workspace structure

This workspace uses a layered context system:

- The **root** of the workspace contains this `CLAUDE.md` file, which defines global identity and working rules.
- **Projects** are subfolders that contain a `CONTEXT.md` file. That file describes how to work within that project — its purpose, conventions, and any project-specific rules.
- **Subprojects** are nested subfolders within a project, each containing their own `CONTEXT.md` file.

Always read the relevant `CONTEXT.md` before working in a project or subproject folder. If none exists, apply the root-level rules and ask before making assumptions.

Current top-level folders in this repo:

| Folder | Purpose |
|---|---|
| [cli/](cli/) | Thin CLI entrypoints (`ipf-upload-video`, `ipf-slice-clips`) |
| [upload_scripts/](upload_scripts/) | Scripts for video upload, clip slicing, VDB ingestion |
| [audio_scripts/](audio_scripts/) | Scripts for audio splitting and frame extraction |
| [shell/](shell/) | Shell snippets (sourced manually — never auto-installed) |
| [data/](data/) | Local data files used by scripts |
| [mock_data/](mock_data/) | Test fixtures and mock data |

---

## Ways of working

### General rules

- Follow the repo's core design principle: **explicit over implicit**. No hidden system mutations.
- Scripts should be **idempotent** — safe to re-run without side effects.
- Any action that modifies the system should be logged, reviewable, and intentional.
- Do not modify shell rc files (`.zshrc`, `.bashrc`) unless explicitly instructed.
- Do not create OAuth tokens or secrets — only reference where they live.

### Code style

- Prefer shell scripts (bash/zsh) for automation tasks; Python only where shell is insufficient.
- Keep CLI wrappers in `cli/` thin — they delegate to scripts in the relevant subfolder.
- Scripts that affect the shell environment belong in `shell/` and must be sourced intentionally.
- Credentials live at `~/.config/ipf-scripts/` with `600` permissions — never hardcode them.

### Making changes

- Prefer editing existing files over creating new ones.
- Do not add features, abstractions, or error handling beyond what the task requires.
- Do not add comments unless the *why* is non-obvious. Never add docblock-style comment headers.
- When adding a new script, check whether a similar one already exists before creating a new file.

### Commits

- Only commit when explicitly asked.
- Write commit messages focused on *why*, not *what*.
- Stage specific files — never `git add -A` blindly.

---

## OAuth and credentials

- Client secrets: `~/.config/ipf-scripts/youtube-client-secrets.json` (from Bitwarden)
- Token: `~/.config/ipf-scripts/youtube-token.json` (auto-generated on first upload run)
- Do not check these files into version control.

---

## Installation

```bash
./install_requirements.sh
```

Safe to re-run. Installs Homebrew dependencies, Python virtualenv, and symlinks CLI wrappers to `~/.local/bin`.
