# `std/ui_canvas`

Pure 2D geometry, trigonometry, and path-flattening utilities backing immutable `CanvasOp` display lists across `std/ui` targets.

## Key API

- Constants & trig: `pi`, `twoPi`, `halfPi`, `sinCosReduced`, `sin`, `cos`
- Types: `Pt2`, `Subpath`
- Curve flattening: `flattenQuadLoop`, `flattenCubicLoop`, `flattenArcLoop`
