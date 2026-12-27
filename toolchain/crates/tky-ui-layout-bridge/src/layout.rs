//! Taffy-backed Flexbox, CSS Grid, and Block layout engine C-ABI exports.

use std::collections::{HashMap, HashSet};

use taffy::prelude::{
    auto, evenly_sized_tracks, length, repeat, span, AlignItems, AvailableSpace, Dimension,
    Display, FlexDirection, FlexWrap, JustifyContent, LengthPercentage, LengthPercentageAuto, Line,
    NodeId, Rect, Size, Style, TaffyTree,
};

use crate::{read_i64_slab, HandleId, HandleTable, TkyUiSlabHeader};

const ERR_INVALID: i64 = -1;
const STATUS_OK: i64 = 0;

static LAYOUT_TABLES: HandleTable<LayoutEngine> = HandleTable::new();

#[derive(Copy, Clone, Debug)]
struct NodeIndex(usize);

impl NodeIndex {
    fn try_from_raw(raw: i64, node_count: usize) -> Option<Self> {
        let idx = usize::try_from(raw).ok()?;
        if idx < node_count {
            Some(Self(idx))
        } else {
            None
        }
    }

    fn as_usize(self) -> usize {
        self.0
    }
}

#[derive(Copy, Clone, Debug)]
enum SizeSpec {
    Auto,
    Px(f32),
    Percent(f32),
}

impl SizeSpec {
    fn try_decode(mode: i64, value: i64) -> Option<Self> {
        match mode {
            0 => Some(Self::Auto),
            1 => {
                if value < 0 {
                    None
                } else {
                    Some(Self::Px(value as f32))
                }
            }
            2 => {
                if value < 0 {
                    None
                } else {
                    Some(Self::Percent((value as f32) / 100.0))
                }
            }
            _ => None,
        }
    }

    fn into_dimension(self) -> Dimension {
        match self {
            Self::Auto => Dimension::auto(),
            Self::Px(px) => Dimension::length(px),
            Self::Percent(frac) => Dimension::percent(frac),
        }
    }
}

#[derive(Copy, Clone, Debug)]
enum RectField {
    AbsX,
    AbsY,
    Width,
    Height,
    RelX,
    RelY,
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
struct ComputedRect {
    abs_x: i64,
    abs_y: i64,
    rel_x: i64,
    rel_y: i64,
    width: i64,
    height: i64,
}

impl ComputedRect {
    fn field(self, field: RectField) -> i64 {
        match field {
            RectField::AbsX => self.abs_x,
            RectField::AbsY => self.abs_y,
            RectField::Width => self.width,
            RectField::Height => self.height,
            RectField::RelX => self.rel_x,
            RectField::RelY => self.rel_y,
        }
    }
}

struct WalkFrame {
    node_id: NodeId,
    parent_abs_x: i64,
    parent_abs_y: i64,
}

struct ParsedStyle(Style);

impl ParsedStyle {
    fn try_from_slab(slab: &[i64]) -> Option<Self> {
        let display = decode_display(slot_or(slab, 0, 0))?;
        let flex_direction = decode_flex_direction(slot_or(slab, 1, 0))?;
        let flex_wrap = decode_flex_wrap(slot_or(slab, 2, 0))?;
        let justify_content = decode_justify_content(slot_or(slab, 3, -1))?;
        let align_items = decode_align_items(slot_or(slab, 4, -1))?;

        let width = SizeSpec::try_decode(slot_or(slab, 5, 0), slot_or(slab, 6, 0))?;
        let height = SizeSpec::try_decode(slot_or(slab, 7, 0), slot_or(slab, 8, 0))?;

        let min_w = decode_opt_px(slot_or(slab, 9, -1))?;
        let min_h = decode_opt_px(slot_or(slab, 10, -1))?;
        let max_w = decode_opt_px(slot_or(slab, 11, -1))?;
        let max_h = decode_opt_px(slot_or(slab, 12, -1))?;

        let flex_grow = decode_nonneg_milli(slot_or(slab, 13, 0))?;
        let flex_shrink = decode_nonneg_milli(slot_or(slab, 14, 1000))?;

        let padding = Rect {
            top: decode_nonneg_lp(slot_or(slab, 15, 0))?,
            right: decode_nonneg_lp(slot_or(slab, 16, 0))?,
            bottom: decode_nonneg_lp(slot_or(slab, 17, 0))?,
            left: decode_nonneg_lp(slot_or(slab, 18, 0))?,
        };
        let margin = Rect {
            top: LengthPercentageAuto::length(slot_or(slab, 19, 0) as f32),
            right: LengthPercentageAuto::length(slot_or(slab, 20, 0) as f32),
            bottom: LengthPercentageAuto::length(slot_or(slab, 21, 0) as f32),
            left: LengthPercentageAuto::length(slot_or(slab, 22, 0) as f32),
        };
        let gap = Size {
            width: decode_nonneg_lp(slot_or(slab, 23, 0))?,
            height: decode_nonneg_lp(slot_or(slab, 24, 0))?,
        };

        let grid_cols = decode_nonneg_u16(slot_or(slab, 25, 0))?;
        let grid_rows = decode_nonneg_u16(slot_or(slab, 26, 0))?;
        let grid_row_px = slot_or(slab, 27, 0);
        if grid_row_px < 0 {
            return None;
        }
        let grid_col_span = decode_nonneg_u16(slot_or(slab, 28, 0))?;
        let grid_row_span = decode_nonneg_u16(slot_or(slab, 29, 0))?;

        let mut style = Style {
            display,
            flex_direction,
            flex_wrap,
            justify_content,
            align_items,
            size: Size {
                width: width.into_dimension(),
                height: height.into_dimension(),
            },
            min_size: Size {
                width: min_w,
                height: min_h,
            },
            max_size: Size {
                width: max_w,
                height: max_h,
            },
            flex_grow,
            flex_shrink,
            padding,
            margin,
            gap,
            ..Style::default()
        };

        if grid_cols > 0 {
            style.grid_template_columns = evenly_sized_tracks(grid_cols);
        }
        if grid_rows > 0 {
            if grid_row_px > 0 {
                style.grid_template_rows =
                    vec![repeat(grid_rows, vec![length(grid_row_px as f32)])];
            } else {
                style.grid_template_rows = evenly_sized_tracks(grid_rows);
            }
        } else if grid_row_px > 0 {
            style.grid_auto_rows = vec![length(grid_row_px as f32)];
        }
        if grid_col_span > 1 {
            style.grid_column = span(grid_col_span);
        } else {
            style.grid_column = Line {
                start: auto(),
                end: auto(),
            };
        }
        if grid_row_span > 1 {
            style.grid_row = span(grid_row_span);
        } else {
            style.grid_row = Line {
                start: auto(),
                end: auto(),
            };
        }
        Some(Self(style))
    }

    fn into_style(self) -> Style {
        self.0
    }
}

fn slot_or(slab: &[i64], index: usize, default: i64) -> i64 {
    slab.get(index).copied().unwrap_or(default)
}

fn decode_display(code: i64) -> Option<Display> {
    match code {
        0 => Some(Display::Flex),
        1 => Some(Display::Grid),
        2 => Some(Display::Block),
        3 => Some(Display::None),
        _ => None,
    }
}

fn decode_flex_direction(code: i64) -> Option<FlexDirection> {
    match code {
        0 => Some(FlexDirection::Row),
        1 => Some(FlexDirection::Column),
        2 => Some(FlexDirection::RowReverse),
        3 => Some(FlexDirection::ColumnReverse),
        _ => None,
    }
}

fn decode_flex_wrap(code: i64) -> Option<FlexWrap> {
    match code {
        0 => Some(FlexWrap::NoWrap),
        1 => Some(FlexWrap::Wrap),
        2 => Some(FlexWrap::WrapReverse),
        _ => None,
    }
}

fn decode_justify_content(code: i64) -> Option<JustifyContent> {
    match code {
        -1 => Some(JustifyContent::NORMAL),
        0 => Some(JustifyContent::START),
        1 => Some(JustifyContent::END),
        2 => Some(JustifyContent::CENTER),
        3 => Some(JustifyContent::SPACE_BETWEEN),
        4 => Some(JustifyContent::SPACE_AROUND),
        5 => Some(JustifyContent::SPACE_EVENLY),
        _ => None,
    }
}

fn decode_align_items(code: i64) -> Option<AlignItems> {
    match code {
        -1 => Some(AlignItems::NORMAL),
        0 => Some(AlignItems::START),
        1 => Some(AlignItems::END),
        2 => Some(AlignItems::CENTER),
        3 => Some(AlignItems::STRETCH),
        4 => Some(AlignItems::BASELINE),
        _ => None,
    }
}

fn decode_opt_px(val: i64) -> Option<LengthPercentageAuto> {
    if val == -1 {
        Some(LengthPercentageAuto::auto())
    } else if val >= 0 {
        Some(LengthPercentageAuto::length(val as f32))
    } else {
        None
    }
}

fn decode_nonneg_milli(val: i64) -> Option<f32> {
    if val < 0 {
        None
    } else {
        Some((val as f32) / 1000.0)
    }
}

fn decode_nonneg_lp(val: i64) -> Option<LengthPercentage> {
    if val < 0 {
        None
    } else {
        Some(LengthPercentage::length(val as f32))
    }
}

fn decode_nonneg_u16(val: i64) -> Option<u16> {
    if val < 0 {
        None
    } else {
        u16::try_from(val).ok()
    }
}

fn available_space_from_i64(val: i64) -> AvailableSpace {
    if val > 0 {
        AvailableSpace::Definite(val as f32)
    } else {
        AvailableSpace::MaxContent
    }
}

struct LayoutEngine {
    tree: TaffyTree<()>,
    nodes: Vec<NodeId>,
    node_indices: HashMap<NodeId, usize>,
    computed: Vec<Option<ComputedRect>>,
}

// SAFETY: On 64-bit targets `taffy::CompactLength` stores its inline f32+tag inside a `*const ()`
// field, making `TaffyTree` `!Send`. This crate disables taffy's `calc` feature and constructs
// styles exclusively from inline length/percent/auto values, so no raw pointer is ever stored
// or dereferenced, and `LayoutEngine` is only accessed while holding the handle table `Mutex`.
unsafe impl Send for LayoutEngine {}

impl LayoutEngine {
    fn new() -> Self {
        Self {
            tree: TaffyTree::new(),
            nodes: Vec::new(),
            node_indices: HashMap::new(),
            computed: Vec::new(),
        }
    }

    fn add_node(&mut self, style: ParsedStyle) -> Option<NodeIndex> {
        let node_id = self.tree.new_leaf(style.into_style()).ok()?;
        let idx = self.nodes.len();
        self.nodes.push(node_id);
        self.node_indices.insert(node_id, idx);
        self.computed.push(None);
        Some(NodeIndex(idx))
    }

    fn would_create_cycle(&self, parent: NodeId, candidate_children: &[NodeId]) -> bool {
        let mut stack: Vec<NodeId> = candidate_children.to_vec();
        let mut visited: HashSet<NodeId> = HashSet::new();
        while let Some(node) = stack.pop() {
            if node == parent {
                return true;
            }
            if !visited.insert(node) {
                continue;
            }
            if let Ok(children) = self.tree.children(node) {
                stack.extend(children);
            }
        }
        false
    }

    fn set_children(&mut self, parent_raw: i64, child_raws: &[i64]) -> Option<()> {
        let parent_idx = NodeIndex::try_from_raw(parent_raw, self.nodes.len())?;
        let parent_id = self.nodes[parent_idx.as_usize()];
        let mut seen = HashSet::with_capacity(child_raws.len());
        let mut child_ids = Vec::with_capacity(child_raws.len());
        for &raw in child_raws {
            let child_idx = NodeIndex::try_from_raw(raw, self.nodes.len())?;
            if !seen.insert(child_idx.as_usize()) {
                return None;
            }
            child_ids.push(self.nodes[child_idx.as_usize()]);
        }
        if self.would_create_cycle(parent_id, &child_ids) {
            return None;
        }
        self.tree.set_children(parent_id, &child_ids).ok()?;
        self.computed.fill(None);
        Some(())
    }

    fn compute(&mut self, root_raw: i64, available: Size<AvailableSpace>) -> Option<()> {
        let root_idx = NodeIndex::try_from_raw(root_raw, self.nodes.len())?;
        let root_id = self.nodes[root_idx.as_usize()];
        self.tree.compute_layout(root_id, available).ok()?;

        self.computed.fill(None);
        let mut visited = HashSet::new();
        let mut stack = vec![WalkFrame {
            node_id: root_id,
            parent_abs_x: 0,
            parent_abs_y: 0,
        }];
        while let Some(frame) = stack.pop() {
            if !visited.insert(frame.node_id) {
                continue;
            }
            let layout = *self.tree.layout(frame.node_id).ok()?;
            let rel_x = layout.location.x.round() as i64;
            let rel_y = layout.location.y.round() as i64;
            let abs_x = frame.parent_abs_x.saturating_add(rel_x);
            let abs_y = frame.parent_abs_y.saturating_add(rel_y);
            let width = layout.size.width.round() as i64;
            let height = layout.size.height.round() as i64;

            if let Some(&idx) = self.node_indices.get(&frame.node_id) {
                self.computed[idx] = Some(ComputedRect {
                    abs_x,
                    abs_y,
                    rel_x,
                    rel_y,
                    width,
                    height,
                });
            }

            let children = self.tree.children(frame.node_id).ok()?;
            for child in children.into_iter().rev() {
                stack.push(WalkFrame {
                    node_id: child,
                    parent_abs_x: abs_x,
                    parent_abs_y: abs_y,
                });
            }
        }
        Some(())
    }

    fn get_rect(&self, node_raw: i64) -> Option<ComputedRect> {
        let idx = NodeIndex::try_from_raw(node_raw, self.nodes.len())?;
        self.computed.get(idx.as_usize()).copied().flatten()
    }
}

fn ffi_guard(f: impl FnOnce() -> i64) -> i64 {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).unwrap_or(ERR_INVALID)
}

fn get_rect_field(handle: i64, node_idx: i64, field: RectField) -> i64 {
    let Some(id) = HandleId::try_from_raw(handle) else {
        return ERR_INVALID;
    };
    LAYOUT_TABLES
        .with(id, |engine| {
            engine.get_rect(node_idx).map(|r| r.field(field))
        })
        .flatten()
        .unwrap_or(ERR_INVALID)
}

/// Create a new layout engine instance and return its handle ID, or `-1` on failure.
///
/// # Safety
/// Safe to call with any arguments from C; no pointers are dereferenced.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_layout_create() -> i64 {
    ffi_guard(|| {
        LAYOUT_TABLES
            .insert(LayoutEngine::new())
            .map(HandleId::as_raw)
            .unwrap_or(ERR_INVALID)
    })
}

/// Destroy a layout engine instance. Returns `0` on success or `-1` if missing.
///
/// # Safety
/// Safe to call with any integer handle value; no pointers are dereferenced.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_layout_destroy(handle: i64) -> i64 {
    ffi_guard(|| {
        let Some(id) = HandleId::try_from_raw(handle) else {
            return ERR_INVALID;
        };
        if LAYOUT_TABLES.remove(id) {
            STATUS_OK
        } else {
            ERR_INVALID
        }
    })
}

/// Add a node configured by an IBSL v1 `i64` style slab. Returns its 0-based index or `-1`.
///
/// # Safety
/// If `style_slab` is non-null, it must point to a valid, initialized 64-byte aligned
/// [`TkyUiSlabHeader`] followed by `len` initialized `i64` elements for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_layout_add_node(
    handle: i64,
    style_slab: *const TkyUiSlabHeader,
) -> i64 {
    ffi_guard(|| {
        let Some(id) = HandleId::try_from_raw(handle) else {
            return ERR_INVALID;
        };
        let Some(raw_style) = (unsafe { read_i64_slab(style_slab) }) else {
            return ERR_INVALID;
        };
        let Some(style) = ParsedStyle::try_from_slab(raw_style) else {
            return ERR_INVALID;
        };
        LAYOUT_TABLES
            .with_mut(id, |engine| {
                engine.add_node(style).map(|idx| idx.as_usize() as i64)
            })
            .flatten()
            .unwrap_or(ERR_INVALID)
    })
}

/// Replace a parent node's children using an IBSL v1 `i64` slab of child node indices.
///
/// # Safety
/// If `children_slab` is non-null, it must point to a valid, initialized 64-byte aligned
/// [`TkyUiSlabHeader`] followed by `len` initialized `i64` elements for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_layout_set_children(
    handle: i64,
    parent_idx: i64,
    children_slab: *const TkyUiSlabHeader,
) -> i64 {
    ffi_guard(|| {
        let Some(id) = HandleId::try_from_raw(handle) else {
            return ERR_INVALID;
        };
        let Some(children) = (unsafe { read_i64_slab(children_slab) }) else {
            return ERR_INVALID;
        };
        match LAYOUT_TABLES.with_mut(id, |engine| engine.set_children(parent_idx, children)) {
            Some(Some(())) => STATUS_OK,
            Some(None) | None => ERR_INVALID,
        }
    })
}

/// Compute layout starting at `root_idx` and cache rounded coordinates for reachable nodes.
///
/// # Safety
/// Safe to call with any integer values; no pointers are dereferenced.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_layout_compute(
    handle: i64,
    root_idx: i64,
    avail_w: i64,
    avail_h: i64,
) -> i64 {
    ffi_guard(|| {
        let Some(id) = HandleId::try_from_raw(handle) else {
            return ERR_INVALID;
        };
        let available = Size {
            width: available_space_from_i64(avail_w),
            height: available_space_from_i64(avail_h),
        };
        match LAYOUT_TABLES.with_mut(id, |engine| engine.compute(root_idx, available)) {
            Some(Some(())) => STATUS_OK,
            Some(None) | None => ERR_INVALID,
        }
    })
}

/// Return the cached viewport-absolute X coordinate for `node_idx`, or `-1` on error.
///
/// # Safety
/// Safe to call with any integer values; no pointers are dereferenced.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_layout_get_x(handle: i64, node_idx: i64) -> i64 {
    ffi_guard(|| get_rect_field(handle, node_idx, RectField::AbsX))
}

/// Return the cached viewport-absolute Y coordinate for `node_idx`, or `-1` on error.
///
/// # Safety
/// Safe to call with any integer values; no pointers are dereferenced.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_layout_get_y(handle: i64, node_idx: i64) -> i64 {
    ffi_guard(|| get_rect_field(handle, node_idx, RectField::AbsY))
}

/// Return the cached rounded width for `node_idx`, or `-1` on error.
///
/// # Safety
/// Safe to call with any integer values; no pointers are dereferenced.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_layout_get_width(handle: i64, node_idx: i64) -> i64 {
    ffi_guard(|| get_rect_field(handle, node_idx, RectField::Width))
}

/// Return the cached rounded height for `node_idx`, or `-1` on error.
///
/// # Safety
/// Safe to call with any integer values; no pointers are dereferenced.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_layout_get_height(handle: i64, node_idx: i64) -> i64 {
    ffi_guard(|| get_rect_field(handle, node_idx, RectField::Height))
}

/// Return the cached parent-relative X coordinate for `node_idx`, or `-1` on error.
///
/// # Safety
/// Safe to call with any integer values; no pointers are dereferenced.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_layout_get_rel_x(handle: i64, node_idx: i64) -> i64 {
    ffi_guard(|| get_rect_field(handle, node_idx, RectField::RelX))
}

/// Return the cached parent-relative Y coordinate for `node_idx`, or `-1` on error.
///
/// # Safety
/// Safe to call with any integer values; no pointers are dereferenced.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_layout_get_rel_y(handle: i64, node_idx: i64) -> i64 {
    ffi_guard(|| get_rect_field(handle, node_idx, RectField::RelY))
}

/// Return the count of currently active layout engine handles, or `-1` on lock error.
///
/// # Safety
/// Safe to call from any thread; no pointers are dereferenced.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_layout_active_handles() -> i64 {
    ffi_guard(|| LAYOUT_TABLES.active_count())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::{handle_test_guard, TestSlab};

    fn base_style() -> [i64; 30] {
        let mut s = [0i64; 30];
        s[3] = -1; // justify_content: Auto/Normal
        s[4] = -1; // align_items: Auto/Normal
        s[9] = -1; // min_w
        s[10] = -1; // min_h
        s[11] = -1; // max_w
        s[12] = -1; // max_h
        s[14] = 1000; // flex_shrink_milli
        s
    }

    #[test]
    fn flexbox_nested_layout_and_determinism() {
        let _guard = handle_test_guard();
        let before = unsafe { tky_ui_layout_active_handles() };

        let h1 = unsafe { tky_ui_layout_create() };
        assert!(h1 >= 1);

        let mut root = base_style();
        root[0] = 0; // Flex
        root[1] = 0; // Row
        root[5] = 1;
        root[6] = 400;
        root[7] = 1;
        root[8] = 200;
        root[15] = 10; // pad_top
        root[18] = 20; // pad_left
        root[23] = 10; // gap_x

        let mut left = base_style();
        left[5] = 1;
        left[6] = 100;
        left[7] = 1;
        left[8] = 120;

        let mut right = base_style();
        right[13] = 1000; // flex_grow: 1.0
        right[1] = 1; // Column
        right[15] = 5; // pad_top
        right[18] = 8; // pad_left

        let mut nested = base_style();
        nested[5] = 1;
        nested[6] = 50;
        nested[7] = 1;
        nested[8] = 40;

        unsafe {
            let r = tky_ui_layout_add_node(h1, TestSlab::new_i64(&root).as_ptr());
            let c0 = tky_ui_layout_add_node(h1, TestSlab::new_i64(&left).as_ptr());
            let c1 = tky_ui_layout_add_node(h1, TestSlab::new_i64(&right).as_ptr());
            let g0 = tky_ui_layout_add_node(h1, TestSlab::new_i64(&nested).as_ptr());
            assert_eq!((r, c0, c1, g0), (0, 1, 2, 3));

            assert_eq!(
                tky_ui_layout_set_children(h1, r, TestSlab::new_i64(&[c0, c1]).as_ptr()),
                0
            );
            assert_eq!(
                tky_ui_layout_set_children(h1, c1, TestSlab::new_i64(&[g0]).as_ptr()),
                0
            );
            assert_eq!(tky_ui_layout_compute(h1, r, 400, 200), 0);

            assert_eq!(tky_ui_layout_get_x(h1, c0), 20);
            assert_eq!(tky_ui_layout_get_y(h1, c0), 10);
            assert_eq!(tky_ui_layout_get_width(h1, c0), 100);
            assert_eq!(tky_ui_layout_get_height(h1, c0), 120);

            // Right child starts at pad_left(20) + left(100) + gap_x(10) = 130.
            // Remaining width: 400 - 20 - 100 - 10 = 270.
            assert_eq!(tky_ui_layout_get_x(h1, c1), 130);
            assert_eq!(tky_ui_layout_get_y(h1, c1), 10);
            assert_eq!(tky_ui_layout_get_width(h1, c1), 270);

            // Nested child: rel=(8, 5), abs=(138, 15).
            assert_eq!(tky_ui_layout_get_rel_x(h1, g0), 8);
            assert_eq!(tky_ui_layout_get_rel_y(h1, g0), 5);
            assert_eq!(tky_ui_layout_get_x(h1, g0), 138);
            assert_eq!(tky_ui_layout_get_y(h1, g0), 15);
            assert_eq!(tky_ui_layout_get_width(h1, g0), 50);
            assert_eq!(tky_ui_layout_get_height(h1, g0), 40);

            // Repeat compute for determinism.
            let first = (
                tky_ui_layout_get_x(h1, g0),
                tky_ui_layout_get_y(h1, g0),
                tky_ui_layout_get_width(h1, c1),
                tky_ui_layout_get_height(h1, c1),
            );
            assert_eq!(tky_ui_layout_compute(h1, r, 400, 200), 0);
            let second = (
                tky_ui_layout_get_x(h1, g0),
                tky_ui_layout_get_y(h1, g0),
                tky_ui_layout_get_width(h1, c1),
                tky_ui_layout_get_height(h1, c1),
            );
            assert_eq!(first, second);

            assert_eq!(tky_ui_layout_destroy(h1), 0);
            assert_eq!(tky_ui_layout_destroy(h1), -1);
            assert_eq!(tky_ui_layout_active_handles(), before);
        }
    }

    #[test]
    fn css_grid_fixed_row_px_and_spans() {
        let _guard = handle_test_guard();
        let h = unsafe { tky_ui_layout_create() };

        let mut grid = base_style();
        grid[0] = 1; // Grid
        grid[5] = 1;
        grid[6] = 300;
        grid[23] = 0; // gap_x
        grid[24] = 10; // gap_y
        grid[25] = 3; // 3 equal 1fr cols -> 100px each
        grid[26] = 2; // 2 rows
        grid[27] = 50; // 50px fixed row height

        let mut header = base_style();
        header[28] = 2; // col span 2 -> 200px wide

        let mut sidebar = base_style();
        sidebar[29] = 2; // row span 2 -> 50 + 10 + 50 = 110px tall

        let cell = base_style();

        unsafe {
            let root = tky_ui_layout_add_node(h, TestSlab::new_i64(&grid).as_ptr());
            let a = tky_ui_layout_add_node(h, TestSlab::new_i64(&header).as_ptr());
            let b = tky_ui_layout_add_node(h, TestSlab::new_i64(&sidebar).as_ptr());
            let c = tky_ui_layout_add_node(h, TestSlab::new_i64(&cell).as_ptr());
            let d = tky_ui_layout_add_node(h, TestSlab::new_i64(&cell).as_ptr());

            assert_eq!(
                tky_ui_layout_set_children(h, root, TestSlab::new_i64(&[a, b, c, d]).as_ptr()),
                0
            );
            assert_eq!(tky_ui_layout_compute(h, root, 300, 0), 0);

            assert_eq!(tky_ui_layout_get_x(h, a), 0);
            assert_eq!(tky_ui_layout_get_y(h, a), 0);
            assert_eq!(tky_ui_layout_get_width(h, a), 200);
            assert_eq!(tky_ui_layout_get_height(h, a), 50);

            assert_eq!(tky_ui_layout_get_x(h, b), 200);
            assert_eq!(tky_ui_layout_get_y(h, b), 0);
            assert_eq!(tky_ui_layout_get_width(h, b), 100);
            assert_eq!(tky_ui_layout_get_height(h, b), 110);

            assert_eq!(tky_ui_layout_get_x(h, c), 0);
            assert_eq!(tky_ui_layout_get_y(h, c), 60);
            assert_eq!(tky_ui_layout_get_width(h, c), 100);
            assert_eq!(tky_ui_layout_get_height(h, c), 50);

            assert_eq!(tky_ui_layout_get_x(h, d), 100);
            assert_eq!(tky_ui_layout_get_y(h, d), 60);

            assert_eq!(tky_ui_layout_destroy(h), 0);
        }
    }

    #[test]
    fn rejects_invalid_handles_slabs_and_cycles() {
        let _guard = handle_test_guard();
        let before = unsafe { tky_ui_layout_active_handles() };
        let h = unsafe { tky_ui_layout_create() };
        let short = TestSlab::new_i64(&[0]); // Flex with trailing defaults
        let mut bad_display = base_style();
        bad_display[0] = 99;

        unsafe {
            assert_eq!(tky_ui_layout_add_node(999_999, short.as_ptr()), -1);
            assert_eq!(tky_ui_layout_add_node(h, core::ptr::null()), -1);
            assert_eq!(
                tky_ui_layout_add_node(h, TestSlab::new_i64(&bad_display).as_ptr()),
                -1
            );
            let n0 = tky_ui_layout_add_node(h, short.as_ptr());
            let n1 = tky_ui_layout_add_node(h, short.as_ptr());
            assert_eq!((n0, n1), (0, 1));
            assert_eq!(tky_ui_layout_get_x(h, n0), -1); // not yet computed
            assert_eq!(
                tky_ui_layout_set_children(h, n0, TestSlab::new_i64(&[n1]).as_ptr()),
                0
            );
            // Cycle n1 -> n0 must be rejected.
            assert_eq!(
                tky_ui_layout_set_children(h, n1, TestSlab::new_i64(&[n0]).as_ptr()),
                -1
            );
            // Duplicate child must be rejected.
            assert_eq!(
                tky_ui_layout_set_children(h, n0, TestSlab::new_i64(&[n1, n1]).as_ptr()),
                -1
            );
            assert_eq!(tky_ui_layout_destroy(h), 0);
            assert_eq!(tky_ui_layout_active_handles(), before);
        }
    }

    #[test]
    fn ffi_guard_converts_panic_to_err_invalid() {
        assert_eq!(ffi_guard(|| 42), 42);
        assert_eq!(ffi_guard(|| panic!("simulated layout panic")), ERR_INVALID);
    }
}
