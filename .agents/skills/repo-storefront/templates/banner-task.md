# GitHub social preview image for <Name>

## Background
<Name> is a small open-source project by one developer. <One factual sentence on what it is.> <One sentence on the visual: what motif to show, echoing the icon's shapes and palette.>

The app icon is in `refs/icon.png`. It is the brand mark: reproduce it faithfully (same shape, colours and rendering) and take the card's palette from it.

The style should feel crafted and rendered (soft light, material, depth), like a well-made Apple-platform app's marketing card, not flat vector clip art, not neon, no busy gradients, no stock-photo people.

## Goal
A 1280×640 PNG to use as the GitHub repository's social preview (the card shown when the repo link is shared) and as the README banner.

## Scope
- Allowed to modify: create files in `artifacts/` only.
- Forbidden to modify: `refs/`, `task.md`.

## Requirements
- Generate 2 variants, each exactly 1280×640 (2:1). If the generator cannot output 2:1 directly, generate larger and crop or resize to 1280×640 without distorting.
- Variant A: the visual on the right half; the left ~50% calm space with the wordmark "<Name>" in a clean, elegant typeface, and under it the line "<Short line>" in smaller text.
- Variant B: the same composition as A with no text at all.
- Text must be spelled exactly "<Name>" and "<Short line>". If the text comes out misspelled or garbled, regenerate.
- No logos or trademarks other than the project's own icon. No other words anywhere in the image.
- Nothing essential within 40 px of any edge.

## Deliverables
- `artifacts/social-a.png`, `artifacts/social-b.png`, each 1280×640.

## Acceptance criteria
- [ ] Both PNG files exist at the paths above, each 1280×640.
- [ ] A shows the text spelled exactly as given.
- Acceptance commands: `sips -g pixelWidth -g pixelHeight artifacts/social-*.png`
