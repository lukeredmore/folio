# Folio

[![macOS 26+](https://img.shields.io/badge/macOS-26%2B%20(Apple%20Silicon)-000000?logo=apple&logoColor=white)](https://github.com/lukeredmore/folio/releases/latest)
[![Latest Release](https://img.shields.io/github/v/release/lukeredmore/folio?include_prereleases&label=release)](https://github.com/lukeredmore/folio/releases/latest)
[![Engine: Rust + Swift](https://img.shields.io/badge/engine-Rust%20%2B%20Swift%20%2B%20WASI-orange)](core/folio_engine/README.md)

**Folio** is a fast, native live-WYSIWYG Markdown & $\text{LaTeX}$ editor for macOS and Zed, powered by a shared Rust layout engine (`folio_engine`). Move your cursor onto any formatted line to edit raw Markdown or $\text{LaTeX}$ directly; move off the line to see clean typography, rendered math, diagrams, and tables inline.

## Highlights

- **Active-Line Syntax Folding:** Clean live preview with zero mode-switching—headings, bold/italic, links, task checkboxes, blockquotes, and code fences fold automatically off the active line.
- **Native OpenType $\text{LaTeX}$ & Academic Writing:** Inline `$ ... $` and display `$$ ... $$` math rendered natively via OpenType `MATH` tables (`SwiftMath`), plus `.tex`/`.bib` project support, document-scoped `\newcommand` / `\DeclareMathOperator`, and outline navigation.
- **Rich Diagrams & Media:** Inline Mermaid flowcharts/diagrams, SVG, HTML blocks, tables with resizable columns, and local/remote images & GIFs.
- **Remote SSH Workspaces:** Edit remote folders and files over SSH with an optimistic local mirror, persistent offline write journal, and automatic conflict-safe sync.
- **Safe Autosave & Infinite Undo:** Debounced disk writes, external-change detection with 3-way merge, and persistent undo history across launches.
- **Built for Both Native macOS & Zed:** Use **Folio.app** standalone with the `folio` CLI, or install the **Folio Zed Extension** (`folio-markdown-outline`) for WYSIWYG editing inside Zed.

## Products & Downloads

- **Folio for macOS (`Folio.app`)** — Standalone native macOS Markdown & $\text{LaTeX}$ notebook (`AppKit` + `TextKit` + `SwiftUI`) with live inline syntax folding, custom themes, bundled `folio` CLI, and automatic rolling updates. [**Download `Folio.dmg`**](https://github.com/lukeredmore/folio/releases/latest/download/Folio.dmg) · [macOS Docs](macos/README.md)
- **Folio Extension for Zed (`folio-markdown-outline`)** — Standalone WASI Preview 2 Zed extension (`extension.wasm`) that replaces Zed's Markdown Preview canvas with the interactive Folio WYSIWYG Markdown & $\text{LaTeX}$ editor on top of [`lukeredmore/zed`](https://github.com/lukeredmore/zed) (the Zed fork with the `v0.8.0` Extension Editor API). [**Download `Zed.dmg` (`lukeredmore/zed`)**](https://github.com/lukeredmore/zed/releases/latest/download/Zed.dmg) · [**Download `folio-markdown-outline.tar.gz`**](https://github.com/lukeredmore/folio/releases/latest/download/folio-markdown-outline.tar.gz) · [Zed Extension Docs](zed/README.md)

### Installing Folio for macOS

1. Download [**`Folio.dmg`**](https://github.com/lukeredmore/folio/releases/latest/download/Folio.dmg) from the latest release and drag **`Folio.app`** to `/Applications`.
2. **First-launch Gatekeeper note:** Rolling release builds are signed with an Apple Development certificate and are **not yet Apple-notarized**. On first launch, macOS Gatekeeper may warn that the app cannot be verified. To open it:
   - Control-click **`Folio.app`** in Finder and choose **Open** (or allow it in **System Settings → Privacy & Security**), **or**
   - Run `xattr -cr /Applications/Folio.app` in Terminal.
3. *(Optional)* Install the `folio` CLI from inside the app (**Folio → Install `folio` Command Line Tool…**) so you can run `folio path/to/file.md:42:1` from any terminal.

---

## Using Folio in Zed

### 1. Download & Install `lukeredmore/zed` (with Auto-Update)

Download [**`Zed.dmg`**](https://github.com/lukeredmore/zed/releases/latest/download/Zed.dmg) from [`lukeredmore/zed` Releases](https://github.com/lukeredmore/zed/releases/latest) and drag **`Zed.app`** to `/Applications`:

- **Original Name & Inverted Icon:** The app keeps the original **`Zed.app`** name and uses an **inverted black/white Zed icon** (white squircle background with a black `Z` emblem) so you can immediately distinguish the `v0.8.0` Extension Editor API build from upstream Zed in the Dock and Command-Tab switcher.
- **Automatic App Updates:** Every merge to `main` on [`lukeredmore/zed`](https://github.com/lukeredmore/zed) automatically builds and publishes a rolling `latest` `Zed.dmg` via GitHub Actions. `Zed.app` checks `lukeredmore/zed/releases/latest` in the background (or on demand via `zed: check for updates` in the Command Palette) and updates itself in place.

### 2. Install the Folio Zed Extension (`folio-markdown-outline`)

You can install the Folio extension into `lukeredmore/zed` the same way as any Zed extension:

- **Option A — Zed Extensions UI (Recommended):**
  Open Zed, press **`Cmd-Shift-X`** (or run `zed: extensions` from the Command Palette), search for **`Folio Markdown Outline`**, and click **Install**.
- **Option B — Auto-Install via `~/.config/zed/settings.json`:**
  Add `folio-markdown-outline` to `auto_install_extensions` in your Zed settings:
  ```json
  {
    "auto_install_extensions": {
      "folio-markdown-outline": true
    }
  }
  ```
- **Option C — Build & Install Locally from Source:**
  ```bash
  bazel run //:install_zed_extension
  ```

### 3. Open `.md` Files in the WYSIWYG Preview View by Default

When the Folio extension is installed, Zed's raw Markdown source editor stays untouched while **Markdown Preview** (`Cmd-Shift-V` in the active pane, or `Cmd-K V` to the side) renders the live Folio WYSIWYG Markdown & $\text{LaTeX}$ editor.

To automatically open `.md` files directly in the Folio WYSIWYG preview view by default, add this to `~/.config/zed/settings.json`:

```json
{
  "markdown_preview": {
    "open_markdown_files_in_preview": true
  }
}
```

### 4. Independent Auto-Updates (`Zed.app` vs. Folio Extension)

`lukeredmore/zed` and the Folio Zed extension release and auto-update **independently**:
- **`Zed.app` (`lukeredmore/zed`):** Updates from [`lukeredmore/zed/releases/latest`](https://github.com/lukeredmore/zed/releases/latest) (`Zed.dmg`) whenever the Zed fork merges to `main`.
- **Folio Extension (`folio-markdown-outline`):** Every merge to `main` in [`lukeredmore/folio`](https://github.com/lukeredmore/folio) builds and publishes [`folio-markdown-outline.tar.gz`](https://github.com/lukeredmore/folio/releases/latest/download/folio-markdown-outline.tar.gz) to `lukeredmore/folio/releases/latest`. Zed's extension host automatically checks `lukeredmore/folio/releases/latest` and hot-reloads new versions of `folio-markdown-outline` without needing to update or restart `Zed.app`.

---

## Quick Start & Common Commands

Requires `bazel` / `bazelisk` (`brew install bazelisk`):

```bash
# Run the standalone macOS app (accepts any `folio` CLI arguments: files, folders, :line:col, --help, --version)
bazel run //:FolioApp -- README.md:20:1

# Or invoke the bundled `folio` CLI launcher directly via Bazel
bazel run //:folio -- README.md:20:1

# Build (with -c opt) and install the Folio WASI extension into Zed
bazel run //:install_zed_extension

# Package the Folio WASI extension archive
bazel build --config=release //:folio_zed_extension   # bazel-bin/zed/folio_zed_extension/folio-markdown-outline.tar.gz

# Run all unit, integration, shared behavior, and lint tests
bazel test //...

# Package the stamped, optimized macOS Folio.dmg locally
bazel build --config=release //:FolioDmg              # bazel-bin/macos/FolioApp/Folio.dmg

# Format BUILD, .bzl, and MODULE.bazel files
bazel run //tools:buildifier

# Install Git hooks (reference-transaction & post-merge) to auto-clean orphaned worktree build files
bazel run //tools:install_git_hooks -- --cleanup-now
```

`--config=release` stamps the build from `tools/release/workspace_status.sh`: `CFBundleVersion` is the commit count, `FolioCommitSHA` is the short commit SHA, `FolioBuildChannel` is `release`, and the commit count replaces the patch number of the extension version in `extension.toml`. Set `FOLIO_VERSION` to override `CFBundleShortVersionString`. Builds without `--config=release` are dev builds with the dev channel and the **DEV** icon. They run as **Folio Dev** (bundle ID `app.folio.macos.dev`), with their own preferences, CLI queue, and caches, so they never change the state of an installed `Folio.app`. For screenshots and manual checks, use a dev build, open a copy of the project instead of the original, and never send clicks or keystrokes to its window. Use `path:line:column` CLI arguments and window capture instead.

---

## Editor Setup (Swift Indexing)

Swift indexing uses [sourcekit-bazel-bsp](https://github.com/spotify/sourcekit-bazel-bsp), which lets `sourcekit-lsp` get compiler arguments from Bazel. There is no `Package.swift`.

1. Run `bazel run //tools:setup_sourcekit_bsp` once per clone or worktree, and again after `//tools:sourcekit_bsp_config` changes. It writes `.bsp/` and `.sourcekit-lsp/` (both ignored by Git).
2. Open the repository root in an editor that runs `sourcekit-lsp`, for example VS Code or Cursor with the Swift extension. The `sourcekit-lsp` that ships with Xcode works.
3. When `sourcekit-lsp` asks whether to trust the workspace, choose **Trust Workspace**. If you do not, it ignores `.bsp/` and reports `No such module 'FolioEngineFFI'`.

The first indexing build can take a few minutes. It uses a separate Bazel output base, so it does not discard the analysis cache of your normal builds. The BSP indexes the Swift libraries under `//macos/FolioApp:FolioApp` and `//:FolioTestsIndex` (`Sources/Folio`, `Tests/FolioTests`, `macos/FolioApp/AppMain.swift`, and the `FolioEngineFFI` C module).

---

## Repository Overview

| Package | Targets | Documentation |
| :--- | :--- | :--- |
| **`core/folio_engine`** | `//core/folio_engine`, `//core/folio_engine:folio_engine_ffi` | [Core Engine README](core/folio_engine/README.md) — Shared Rust Markdown AST/span scanner, active-line token folding, native $\text{LaTeX}$ box layout, paragraph reflow, and C-ABI FFI. |
| **`macos/` & `Sources/Folio/`** | `//:FolioApp`, `//:folio`, `//:FolioTests`, `//:FolioRestyleEquivalenceTests`, `//:FolioPerfTests` | [macOS App README](macos/README.md) — Standalone macOS app features, bundled `folio` CLI (`Contents/Resources/bin/folio`), keyboard shortcuts, typography themes, `.dmg` packaging, and GitHub Release auto-updates. |
| **`zed/folio_zed_extension/`** | `//zed/folio_zed_extension/...` | [Zed Extension README](zed/README.md) — Standalone WASI Preview 2 Zed extension (`v0.8.0` Extension Editor API), installation, independent auto-updates, and default preview view settings. |
