# Antigravity Carousel Showcase

Folio renders Antigravity ```` ```carousel ```` / ````` ````carousel ````` blocks natively with interactive slide navigation. Click **Previous** / **Next** or any pagination dot to flip slides, or click the slide body (or move the cursor into the block) to reveal and edit the raw Markdown source.

---

## 1. Visual Diagram + Code Walkthrough

````carousel
![Folio Architecture Overview](assets/folio_architecture.svg)
<!-- slide -->
```swift
let slides = CarouselSlideParser.splitSlides(from: bodySource)
for (index, slide) in slides.enumerated() {
    print("Slide \(index + 1): \(CarouselSlideParser.parseSlide(slide))")
}
```
<!-- slide -->
### Key Capabilities

- **Four-backtick fences** allow nested triple-backtick code blocks inside slides.
- **Image slides** support local absolute paths, workspace-relative paths, and remote URLs.
- **Active-line reveal** lets you edit the raw `<!-- slide -->` separators anytime.
````

---

## 2. Mermaid Progression Carousel

````carousel
```mermaid
flowchart LR
    Draft["Raw Markdown"] --> Split["Split on <!-- slide -->"]
    Split --> Render["Carousel Card"]
```
<!-- slide -->
```mermaid
sequenceDiagram
    participant User
    participant Folio
    User->>Folio: Click Next (>)
    Folio-->>User: Switch active slide instantaneously
```
````
