use super::*;
use gix_diff::blob::unified_diff::{ConsumeHunk, ContextSize, DiffLineKind, HunkHeader};
use gix_diff::blob::{Algorithm, InternedInput, UnifiedDiff, diff_with_slider_heuristics};
use gix_diff::tree_with_rewrites::Change as TreeChange;

struct HunkCollector {
    hunks: Vec<DiffHunk>,
}

impl ConsumeHunk for HunkCollector {
    type Out = Vec<DiffHunk>;

    fn consume_hunk(
        &mut self,
        header: HunkHeader,
        lines: &[(DiffLineKind, &[u8])],
    ) -> std::io::Result<()> {
        let mut out_lines = Vec::with_capacity(lines.len());
        for (kind, bytes) in lines {
            let k = match kind {
                DiffLineKind::Context => LINE_CONTEXT,
                DiffLineKind::Add => LINE_ADDED,
                DiffLineKind::Remove => LINE_REMOVED,
            };
            let text = String::from_utf8_lossy(bytes)
                .trim_end_matches('\n')
                .trim_end_matches('\r')
                .to_owned();
            out_lines.push(DiffLine {
                kind: k,
                content: text,
            });
        }
        self.hunks.push(DiffHunk {
            old_start: header.before_hunk_start,
            old_lines: header.before_hunk_len,
            new_start: header.after_hunk_start,
            new_lines: header.after_hunk_len,
            lines: out_lines,
        });
        Ok(())
    }

    fn finish(self) -> Self::Out {
        self.hunks
    }
}

fn is_binary_bytes(bytes: &[u8]) -> bool {
    bytes.iter().take(8000).any(|&b| b == 0)
}

fn compute_diff_file(
    old_path: String,
    new_path: String,
    status: u8,
    old_bytes: &[u8],
    new_bytes: &[u8],
) -> DiffFile {
    let is_binary = is_binary_bytes(old_bytes) || is_binary_bytes(new_bytes);
    if is_binary || old_bytes == new_bytes {
        return DiffFile {
            old_path,
            new_path,
            status,
            is_binary,
            hunks: Vec::new(),
        };
    }
    let input = InternedInput::new(old_bytes, new_bytes);
    let diff = diff_with_slider_heuristics(Algorithm::Histogram, &input);
    let collector = HunkCollector { hunks: Vec::new() };
    let hunks = UnifiedDiff::new(&diff, &input, collector, ContextSize::symmetrical(3))
        .consume()
        .unwrap_or_default();
    DiffFile {
        old_path,
        new_path,
        status,
        is_binary: false,
        hunks,
    }
}

fn read_blob_bytes(repo: &Repository, id: gix::ObjectId) -> Result<Vec<u8>, BridgeError> {
    check_object_size(repo, id)?;
    Ok(repo
        .find_blob(id)
        .map(|b| b.data.clone())
        .unwrap_or_default())
}

fn push_diff_file(
    out: &mut Vec<DiffFile>,
    total_bytes: &mut usize,
    old_path: String,
    new_path: String,
    status: u8,
    old_bytes: &[u8],
    new_bytes: &[u8],
) -> Result<(), BridgeError> {
    if out.len() >= MAX_DIFF_FILES {
        return Err(BridgeError::io(format!(
            "diff file count exceeds limit ({MAX_DIFF_FILES})"
        )));
    }
    let added = old_bytes.len().saturating_add(new_bytes.len());
    *total_bytes = total_bytes.saturating_add(added);
    if *total_bytes > MAX_DIFF_TOTAL_BYTES {
        return Err(BridgeError::io(format!(
            "diff total bytes exceed limit ({MAX_DIFF_TOTAL_BYTES})"
        )));
    }
    out.push(compute_diff_file(
        old_path, new_path, status, old_bytes, new_bytes,
    ));
    Ok(())
}

pub(super) fn op_diff(
    git_dir: &str,
    scope_tag: u8,
    old_ref: &str,
    new_ref: &str,
) -> Result<Vec<DiffFile>, BridgeError> {
    let repo = open_repo(git_dir)?;
    match scope_tag {
        0 => {
            let old_tree = if old_ref.is_empty() {
                repo.empty_tree()
            } else {
                let id = resolve_rev_id(&repo, old_ref)?;
                repo.find_object(id)
                    .map_err(|e| BridgeError::not_found(format!("old ref object not found: {e}")))?
                    .peel_to_tree()
                    .map_err(|e| BridgeError::invalid_ref(format!("old ref is not a tree: {e}")))?
            };
            let new_tree = if new_ref.is_empty() {
                repo.empty_tree()
            } else {
                let id = resolve_rev_id(&repo, new_ref)?;
                repo.find_object(id)
                    .map_err(|e| BridgeError::not_found(format!("new ref object not found: {e}")))?
                    .peel_to_tree()
                    .map_err(|e| BridgeError::invalid_ref(format!("new ref is not a tree: {e}")))?
            };
            let changes = repo
                .diff_tree_to_tree(Some(&old_tree), Some(&new_tree), None)
                .map_err(|e| BridgeError::io(format!("tree diff failed: {e}")))?;
            let mut out = Vec::new();
            let mut total_bytes: usize = 0;
            for ch in changes {
                match ch {
                    TreeChange::Addition {
                        location,
                        entry_mode,
                        id,
                        ..
                    } => {
                        if entry_mode.is_tree() {
                            continue;
                        }
                        let path = bstr_to_string(location.as_bstr());
                        let new_b = read_blob_bytes(&repo, id)?;
                        push_diff_file(
                            &mut out,
                            &mut total_bytes,
                            path.clone(),
                            path,
                            DIFF_ADDED,
                            &[],
                            &new_b,
                        )?;
                    }
                    TreeChange::Deletion {
                        location,
                        entry_mode,
                        id,
                        ..
                    } => {
                        if entry_mode.is_tree() {
                            continue;
                        }
                        let path = bstr_to_string(location.as_bstr());
                        let old_b = read_blob_bytes(&repo, id)?;
                        push_diff_file(
                            &mut out,
                            &mut total_bytes,
                            path.clone(),
                            path,
                            DIFF_DELETED,
                            &old_b,
                            &[],
                        )?;
                    }
                    TreeChange::Modification {
                        location,
                        previous_entry_mode,
                        previous_id,
                        entry_mode,
                        id,
                    } => {
                        if entry_mode.is_tree() && previous_entry_mode.is_tree() {
                            continue;
                        }
                        let path = bstr_to_string(location.as_bstr());
                        let st = if previous_entry_mode.kind() != entry_mode.kind() {
                            DIFF_TYPE_CHANGED
                        } else {
                            DIFF_MODIFIED
                        };
                        let old_b = read_blob_bytes(&repo, previous_id)?;
                        let new_b = read_blob_bytes(&repo, id)?;
                        push_diff_file(
                            &mut out,
                            &mut total_bytes,
                            path.clone(),
                            path,
                            st,
                            &old_b,
                            &new_b,
                        )?;
                    }
                    TreeChange::Rewrite {
                        source_location,
                        source_id,
                        location,
                        id,
                        ..
                    } => {
                        let old_b = read_blob_bytes(&repo, source_id)?;
                        let new_b = read_blob_bytes(&repo, id)?;
                        push_diff_file(
                            &mut out,
                            &mut total_bytes,
                            bstr_to_string(source_location.as_bstr()),
                            bstr_to_string(location.as_bstr()),
                            DIFF_RENAMED,
                            &old_b,
                            &new_b,
                        )?;
                    }
                }
            }
            out.sort_by(|a, b| a.new_path.cmp(&b.new_path));
            Ok(out)
        }
        1 => {
            let workdir = require_workdir(&repo)?;
            let idx = match repo.open_index() {
                Ok(i) => i,
                Err(_) => return Ok(Vec::new()),
            };
            let status_entries = op_status(git_dir)?;
            let mut out = Vec::new();
            let mut total_bytes: usize = 0;
            for st in status_entries {
                if st.worktree_state == STATUS_UNCHANGED
                    || st.worktree_state == STATUS_UNTRACKED
                    || st.worktree_state == STATUS_IGNORED
                {
                    continue;
                }
                let old_bytes = match idx.entry_by_path(st.path.as_bytes().as_bstr()) {
                    Some(e) => read_blob_bytes(&repo, e.id)?,
                    None => Vec::new(),
                };
                let new_bytes = match validate_rel_path(&st.path)
                    .and_then(|rel| read_worktree_entry(workdir, &rel, MAX_WORKTREE_FILE_BYTES))
                {
                    Ok(WorktreeEntry::Symlink(target)) => target,
                    Ok(WorktreeEntry::RegularFile { bytes, .. }) => bytes,
                    Ok(WorktreeEntry::Directory | WorktreeEntry::NotFound) | Err(_) => Vec::new(),
                };
                let diff_status = match st.worktree_state {
                    STATUS_DELETED => DIFF_DELETED,
                    STATUS_TYPE_CHANGED => DIFF_TYPE_CHANGED,
                    STATUS_RENAMED => DIFF_RENAMED,
                    _ => DIFF_MODIFIED,
                };
                let old_p = if st.old_path.is_empty() {
                    st.path.clone()
                } else {
                    st.old_path
                };
                push_diff_file(
                    &mut out,
                    &mut total_bytes,
                    old_p,
                    st.path,
                    diff_status,
                    &old_bytes,
                    &new_bytes,
                )?;
            }
            out.sort_by(|a, b| a.new_path.cmp(&b.new_path));
            Ok(out)
        }
        2 => {
            let _ = require_workdir(&repo)?;
            let head_tree_id = repo
                .head_tree_id()
                .map(|id| id.detach())
                .unwrap_or_else(|_| repo.empty_tree().id);
            let head_idx = repo
                .index_from_tree(&head_tree_id)
                .map_err(|e| BridgeError::io(format!("failed to load HEAD tree index: {e}")))?;
            let work_idx = match repo.open_index() {
                Ok(i) => i,
                Err(_) => return Ok(Vec::new()),
            };
            let mut head_map: BTreeMap<String, (IndexMode, gix::ObjectId)> = BTreeMap::new();
            let hpb = head_idx.path_backing();
            for entry in head_idx.entries() {
                head_map.insert(bstr_to_string(entry.path_in(hpb)), (entry.mode, entry.id));
            }
            let mut work_map: BTreeMap<String, (IndexMode, gix::ObjectId)> = BTreeMap::new();
            let wpb = work_idx.path_backing();
            for entry in work_idx.entries() {
                work_map.insert(bstr_to_string(entry.path_in(wpb)), (entry.mode, entry.id));
            }
            let mut out = Vec::new();
            let mut total_bytes: usize = 0;
            for (path, (new_mode, new_id)) in &work_map {
                match head_map.get(path) {
                    None => {
                        let new_b = read_blob_bytes(&repo, *new_id)?;
                        push_diff_file(
                            &mut out,
                            &mut total_bytes,
                            path.clone(),
                            path.clone(),
                            DIFF_ADDED,
                            &[],
                            &new_b,
                        )?;
                    }
                    Some((old_mode, old_id)) => {
                        if old_mode != new_mode || old_id != new_id {
                            let st = if old_mode != new_mode {
                                DIFF_TYPE_CHANGED
                            } else {
                                DIFF_MODIFIED
                            };
                            let old_b = read_blob_bytes(&repo, *old_id)?;
                            let new_b = read_blob_bytes(&repo, *new_id)?;
                            push_diff_file(
                                &mut out,
                                &mut total_bytes,
                                path.clone(),
                                path.clone(),
                                st,
                                &old_b,
                                &new_b,
                            )?;
                        }
                    }
                }
            }
            for (path, (_, old_id)) in &head_map {
                if !work_map.contains_key(path) {
                    let old_b = read_blob_bytes(&repo, *old_id)?;
                    push_diff_file(
                        &mut out,
                        &mut total_bytes,
                        path.clone(),
                        path.clone(),
                        DIFF_DELETED,
                        &old_b,
                        &[],
                    )?;
                }
            }
            out.sort_by(|a, b| a.new_path.cmp(&b.new_path));
            Ok(out)
        }
        other => Err(BridgeError::unsupported(format!(
            "unknown diff scope: {other}"
        ))),
    }
}
