# Table Columns Showcase

Hover any table to toggle **Page Width** vs **Full Width**, drag any column divider (or the right border) to resize columns, and double-click a divider to auto-fit that column. Custom column widths and per-table modes persist across quits and document reopens.

## 1. Wide Architecture Comparison

| Subsystem | Status | Owner | Summary | Implementation Notes | Rollout Target |
| :--- | :---: | :--- | :--- | :--- | :---: |
| Syntax Parser | Stable | Core | Incremental UTF-16 parser with zero-rescan line records, checkpoint splicing, and inline promotion | Exposed over C FFI to both the macOS app and the Zed extension | Shipped |
| Wide Tables | Active | Editor | Renders full-width columns with per-table horizontal scroll by default, plus drag-to-resize and Page Width wrapping | Uses `WideBlockTextContainer`, `WideBlockLayoutManager`, and `TableLayoutStore` | v1.4 |
| Math Renderer | Stable | Core | Native TeX layout engine producing vector draw primitives without WebView overhead | Supports display blocks, inline math, and user macros | Shipped |
| Remote SSH | Stable | Workspace | Local cache mirror with multiplexed ControlMaster sockets and live file watching | Supports single-file and directory mounts | Shipped |

## 2. Compact Metrics Table

| Metric | Baseline | Current | Notes |
| :--- | ---: | ---: | :--- |
| Cold launch | 420 ms | 285 ms | Measured on Apple Silicon |
| Incremental restyle | 4.8 ms | 1.9 ms | Single-paragraph edit in 10k-line document |
| Wide table scroll | 60 fps | 120 fps | Hardware-accelerated TextKit pass |
