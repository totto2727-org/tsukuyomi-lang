# @ui_plot

Pure `.tky` headless plotting package modeled as a separate optional package so apps that do not import it incur zero Web Wasm bundle overhead.

- `canvas_op.tky`: Direct integration with canonical `@ui.CanvasOp` / `@ui.PathOp` / `@ui.CanvasNum` display lists, `TCNV v1` wire encoding, and `@ui.CanvasMediaHost` playback (`LayerMemory` / `LayerOffscreen` / `LayerWebCanvas` / `LayerMacosCanvas`).
- `scales.tky`: `LinearScale`, `LogScale`, `TimeScale`, `BandScale`, `PointScale`, and `ColorScale`.
- `tween.tky`: Easing curves, `Tween`, and `PlotAppearScope` (`appearSlotsArray` for `@ui.CanvasRenderRequest`).
- `hit.tky`: Circle, rect, annular wedge, and segment hit-testing plus `HoverState`.
- `marks.tky`, `radial.tky`, `hierarchy.tky`, `plot.tky`: `Plot`, `Line`, `Area`, `Bar`, `Rule`, `Dot`, `Cell`, `Grid`, `Pie`, `Arc`, `RadialLine`, `RadialGrid`, `Sankey`, `Treemap`, `PlotAxis`, and `PlotLabel`.
- `svg_emit.tky`: Canonical `@ui.uiSvgWith` + `@ui.serializeSvgUiNode` sanitized inline SVG emitter (delegating escaping and allowlist enforcement to `@ui`).
