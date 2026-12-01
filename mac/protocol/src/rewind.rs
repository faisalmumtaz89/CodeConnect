//! Pure rewind interval-folding cut algebra and shared wire types (minor 75).
//!
//! CodeConnect's SQLite event log is strictly **append-only**: rewinding a session never deletes
//! rows from `events` and never renumbers `seq`. Instead, each committed rewind appends one
//! inclusive [`RewindCut`] interval `[from_seq, through_seq]`. The canonical union of all cuts for
//! a session is carried on [`crate::event::SessionSummary::active_cuts`] alongside a monotonic
//! [`crate::event::SessionSummary::rewind_epoch`].
//!
//! Keeping the interval algebra pure and side-effect free here guarantees that `ccd`, replay/history
//! queries, and Swift clients agree on visibility for every `seq`.

use serde::{Deserialize, Serialize};

/// One inclusive logical cut `[from_seq, through_seq]` excised from a session's visible timeline.
///
/// A valid cut always has `1 <= from_seq <= through_seq`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct RewindCut {
    pub from_seq: u64,
    pub through_seq: u64,
}

impl RewindCut {
    /// Construct a validated cut, returning `None` for empty or zero-based ranges.
    pub fn new(from_seq: u64, through_seq: u64) -> Option<Self> {
        (from_seq > 0 && from_seq <= through_seq).then_some(Self {
            from_seq,
            through_seq,
        })
    }

    /// True when `seq` falls inside this inclusive cut.
    #[inline]
    pub fn contains(self, seq: u64) -> bool {
        seq >= self.from_seq && seq <= self.through_seq
    }
}

/// Normalize an arbitrary list of cuts into a canonical, sorted, strictly disjoint, non-adjacent
/// vector of valid intervals (`from_seq >= 1`, `from_seq <= through_seq`, and for consecutive
/// intervals `prev.through_seq + 1 < next.from_seq`).
///
/// Adjacent intervals such as `[5, 8]` and `[9, 12]` merge into `[5, 12]` because `seq` is integer
/// valued, keeping binary-search and pagination scans minimal across repeated rewinds.
pub fn normalize_cuts(cuts: &[RewindCut]) -> Vec<RewindCut> {
    let mut valid: Vec<RewindCut> = cuts
        .iter()
        .copied()
        .filter(|c| c.from_seq > 0 && c.from_seq <= c.through_seq)
        .collect();
    if valid.is_empty() {
        return valid;
    }
    valid.sort_unstable_by_key(|c| (c.from_seq, c.through_seq));
    let mut merged: Vec<RewindCut> = Vec::with_capacity(valid.len());
    for cut in valid {
        if let Some(last) = merged.last_mut() {
            if cut.from_seq <= last.through_seq.saturating_add(1) {
                last.through_seq = last.through_seq.max(cut.through_seq);
                continue;
            }
        }
        merged.push(cut);
    }
    merged
}

/// Fold one new cut into an existing cut set, returning the canonical merged vector.
pub fn add_cut(existing: &[RewindCut], cut: RewindCut) -> Vec<RewindCut> {
    let mut all = Vec::with_capacity(existing.len() + 1);
    all.extend_from_slice(existing);
    all.push(cut);
    normalize_cuts(&all)
}

/// True when `seq` falls inside any interval of a **normalized** cut list (`O(log k)`).
pub fn is_seq_cut(normalized_cuts: &[RewindCut], seq: u64) -> bool {
    if normalized_cuts.is_empty() || seq == 0 {
        return false;
    }
    // Find the first cut whose `through_seq >= seq`.
    let idx = normalized_cuts.partition_point(|c| c.through_seq < seq);
    normalized_cuts
        .get(idx)
        .is_some_and(|cut| cut.contains(seq))
}

/// Smallest sequence `> after_seq` that is NOT cut (or `u64::MAX` on overflow).
///
/// Used by forward replay cursors to skip over excised spans without emitting empty pages.
pub fn first_visible_after(normalized_cuts: &[RewindCut], after_seq: u64) -> u64 {
    let candidate = after_seq.saturating_add(1);
    let idx = normalized_cuts.partition_point(|c| c.through_seq < candidate);
    match normalized_cuts.get(idx) {
        Some(cut) if cut.contains(candidate) => cut.through_seq.saturating_add(1),
        _ => candidate,
    }
}

/// Advance `after_seq` across any normalized cut that immediately covers `after_seq + 1`.
///
/// Returns `cut.through_seq` when `after_seq + 1` falls inside a cut, or `after_seq` unchanged
/// otherwise (including when `after_seq == u64::MAX`). Unlike `first_visible_after(...) - 1`,
/// this preserves exact `u64::MAX` boundaries without an off-by-one.
pub fn trailing_cut_through(normalized_cuts: &[RewindCut], after_seq: u64) -> u64 {
    let Some(candidate) = after_seq.checked_add(1) else {
        return after_seq;
    };
    let idx = normalized_cuts.partition_point(|c| c.through_seq < candidate);
    match normalized_cuts.get(idx) {
        Some(cut) if cut.contains(candidate) => cut.through_seq,
        _ => after_seq,
    }
}

/// Largest sequence `< before_seq` that is NOT cut, or `None` when every sequence `< before_seq`
/// is cut or `before_seq <= 1`.
///
/// Used by backward history pagination (`skip_cut: true`) so scrolling past a cut never stalls.
pub fn last_visible_before(normalized_cuts: &[RewindCut], before_seq: u64) -> Option<u64> {
    if before_seq <= 1 {
        return None;
    }
    let candidate = before_seq - 1;
    let idx = normalized_cuts.partition_point(|c| c.through_seq < candidate);
    match normalized_cuts.get(idx) {
        Some(cut) if cut.contains(candidate) => cut.from_seq.checked_sub(1).filter(|&s| s > 0),
        _ => Some(candidate),
    }
}

/// Count how many sequence numbers in the inclusive range `[start_seq, end_seq]` are visible
/// (not cut), assuming `normalized_cuts` is normalized.
pub fn count_visible_in_range(normalized_cuts: &[RewindCut], start_seq: u64, end_seq: u64) -> u64 {
    if start_seq == 0 || start_seq > end_seq {
        return 0;
    }
    let total = end_seq - start_seq + 1;
    let mut cut_count = 0u64;
    let start_idx = normalized_cuts.partition_point(|c| c.through_seq < start_seq);
    for cut in &normalized_cuts[start_idx..] {
        if cut.from_seq > end_seq {
            break;
        }
        let lo = cut.from_seq.max(start_seq);
        let hi = cut.through_seq.min(end_seq);
        if lo <= hi {
            cut_count = cut_count.saturating_add(hi - lo + 1);
        }
    }
    total.saturating_sub(cut_count)
}

/// What a rewind operation restores.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RewindMode {
    /// Revert only the agent's conversation state and timeline visibility; leave working tree untouched.
    ConversationOnly,
    /// Revert both the conversation state AND the git working tree to the prompt's pre-turn checkpoint
    /// (saving a persistent 1-click Undo Code Revert backup snapshot first).
    CodeAndConversation,
}

impl RewindMode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::ConversationOnly => "conversation_only",
            Self::CodeAndConversation => "code_and_conversation",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "conversation_only" => Some(Self::ConversationOnly),
            "code_and_conversation" => Some(Self::CodeAndConversation),
            _ => None,
        }
    }
}

/// Honest provider-level rollback fidelity.
///
/// CodeConnect never pretends a fresh seeded session is an exact provider-native rollback.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RewindFidelity {
    /// Native provider rollback (Claude `--resume-session-at --fork-session`, Codex live
    /// `thread/revert`, or ACP Turn #1 fresh `session/new`).
    Exact,
    /// ACP Turn 2+ fallback: starts a fresh provider session seeded with bounded prior visible turns.
    /// Clients MUST display an explicit honest notice ("Starts a new session with prior context").
    ReplaySeed,
}

impl RewindFidelity {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Exact => "exact",
            Self::ReplaySeed => "replay_seed",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "exact" => Some(Self::Exact),
            "replay_seed" => Some(Self::ReplaySeed),
            _ => None,
        }
    }

    /// Standard honest client-facing note for [`Self::ReplaySeed`].
    pub const REPLAY_SEED_NOTE: &'static str = "Starts a new session with prior context.";
}

/// Whether code rollback is available for a specific prompt checkpoint.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum CodeRevertCapability {
    Available,
    Unavailable { reason: String },
}

/// Durable 1-click Undo Code Revert state advertised on [`SessionRewindState`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UndoCodeRevertState {
    pub op_id: String,
    pub target_prompt_seq: u64,
    pub created_at: String,
    pub backup_available: bool,
}

/// Rewind state advertised on [`crate::event::SessionSummary::rewind`] (minor 75).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionRewindState {
    pub available: bool,
    pub fidelity: RewindFidelity,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fidelity_note: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub undo_code_revert: Option<UndoCodeRevertState>,
}

/// Dry-run preview for rewinding a session to `prompt_seq`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RewindPreview {
    pub session_uid: String,
    pub prompt_seq: u64,
    pub prompt_text: String,
    pub fidelity: RewindFidelity,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fidelity_note: Option<String>,
    pub code_revert: CodeRevertCapability,
    /// Relative paths that `CodeAndConversation` revert will modify, add, or remove.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub affected_files: Vec<String>,
    /// Number of visible timeline events that will be excised by this rewind.
    pub affected_events: u64,
    pub requires_confirm: bool,
}

/// Outcome of [`crate::ws::ClientMessage::PreviewRewind`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum PreviewRewindResult {
    Ok { preview: RewindPreview },
    Refused { reason: String },
}

/// Outcome of [`crate::ws::ClientMessage::Rewind`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum RewindResult {
    Applied {
        op_id: String,
        session_uid: String,
        rewind_epoch: u64,
        cut: RewindCut,
        fidelity: RewindFidelity,
        code_reverted: bool,
        undo_available: bool,
        edited_prompt_sent: bool,
    },
    Duplicate {
        op_id: String,
        rewind_epoch: u64,
        cut: RewindCut,
        code_reverted: bool,
        undo_available: bool,
    },
    Refused {
        reason: String,
    },
    Failed {
        reason: String,
    },
}

/// Outcome of [`crate::ws::ClientMessage::UndoCodeRevert`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum UndoCodeRevertResult {
    Applied {
        op_id: String,
        restored_files: usize,
    },
    Duplicate {
        op_id: String,
    },
    Refused {
        reason: String,
    },
    Failed {
        reason: String,
    },
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalize_cuts_sorts_merges_overlapping_and_adjacent_and_drops_invalid() {
        let raw = vec![
            RewindCut {
                from_seq: 0,
                through_seq: 3,
            },
            RewindCut {
                from_seq: 10,
                through_seq: 8,
            },
            RewindCut {
                from_seq: 20,
                through_seq: 25,
            },
            RewindCut {
                from_seq: 5,
                through_seq: 8,
            },
            RewindCut {
                from_seq: 9,
                through_seq: 12,
            },
            RewindCut {
                from_seq: 7,
                through_seq: 10,
            },
            RewindCut {
                from_seq: 25,
                through_seq: 30,
            },
        ];
        assert_eq!(
            normalize_cuts(&raw),
            vec![
                RewindCut {
                    from_seq: 5,
                    through_seq: 12
                },
                RewindCut {
                    from_seq: 20,
                    through_seq: 30
                },
            ]
        );
    }

    #[test]
    fn repeated_add_cut_is_monotonic_and_idempotent() {
        let c1 = add_cut(&[], RewindCut::new(10, 20).unwrap());
        let c2 = add_cut(&c1, RewindCut::new(25, 40).unwrap());
        // Rewinding earlier than the first cut swallows everything through the new tail.
        let c3 = add_cut(&c2, RewindCut::new(4, 45).unwrap());
        assert_eq!(
            c3,
            vec![RewindCut {
                from_seq: 4,
                through_seq: 45
            }]
        );
        // Re-adding an interior cut is a no-op.
        assert_eq!(add_cut(&c3, RewindCut::new(10, 20).unwrap()), c3);
    }

    #[test]
    fn seq_visibility_and_pagination_cursors_skip_cuts_cleanly() {
        let cuts = normalize_cuts(&[
            RewindCut {
                from_seq: 3,
                through_seq: 6,
            },
            RewindCut {
                from_seq: 10,
                through_seq: 12,
            },
        ]);
        assert!(!is_seq_cut(&cuts, 0));
        assert!(!is_seq_cut(&cuts, 1));
        assert!(!is_seq_cut(&cuts, 2));
        for s in 3..=6 {
            assert!(is_seq_cut(&cuts, s), "seq {s} should be cut");
        }
        assert!(!is_seq_cut(&cuts, 7));
        assert!(!is_seq_cut(&cuts, 9));
        for s in 10..=12 {
            assert!(is_seq_cut(&cuts, s), "seq {s} should be cut");
        }
        assert!(!is_seq_cut(&cuts, 13));

        assert_eq!(first_visible_after(&cuts, 1), 2);
        assert_eq!(first_visible_after(&cuts, 2), 7);
        assert_eq!(first_visible_after(&cuts, 4), 7);
        assert_eq!(first_visible_after(&cuts, 9), 13);

        assert_eq!(last_visible_before(&cuts, 1), None);
        assert_eq!(last_visible_before(&cuts, 7), Some(2));
        assert_eq!(last_visible_before(&cuts, 13), Some(9));
        assert_eq!(last_visible_before(&cuts, 11), Some(9));

        // Leading cut [1, 5] leaves nothing visible before 6.
        let leading = normalize_cuts(&[RewindCut {
            from_seq: 1,
            through_seq: 5,
        }]);
        assert_eq!(last_visible_before(&leading, 6), None);
        assert_eq!(last_visible_before(&leading, 7), Some(6));

        // Visible counts in ranges.
        assert_eq!(count_visible_in_range(&cuts, 1, 14), 7); // 1,2, 7,8,9, 13,14
        assert_eq!(count_visible_in_range(&cuts, 3, 12), 3); // 7,8,9
    }

    #[test]
    fn wire_types_round_trip_serde_cleanly() {
        let preview = PreviewRewindResult::Ok {
            preview: RewindPreview {
                session_uid: "u1".into(),
                prompt_seq: 5,
                prompt_text: "Fix login".into(),
                fidelity: RewindFidelity::ReplaySeed,
                fidelity_note: Some(RewindFidelity::REPLAY_SEED_NOTE.into()),
                code_revert: CodeRevertCapability::Available,
                affected_files: vec!["src/auth.rs".into()],
                affected_events: 14,
                requires_confirm: true,
            },
        };
        let json = serde_json::to_string(&preview).unwrap();
        let back: PreviewRewindResult = serde_json::from_str(&json).unwrap();
        assert_eq!(back, preview);

        let applied = RewindResult::Applied {
            op_id: "op-1".into(),
            session_uid: "u1".into(),
            rewind_epoch: 2,
            cut: RewindCut::new(5, 18).unwrap(),
            fidelity: RewindFidelity::Exact,
            code_reverted: true,
            undo_available: true,
            edited_prompt_sent: false,
        };
        let back_res: RewindResult =
            serde_json::from_str(&serde_json::to_string(&applied).unwrap()).unwrap();
        assert_eq!(back_res, applied);
    }

    #[test]
    fn cut_algebra_handles_u64_max_boundaries_without_overflow_or_off_by_one() {
        let cuts = normalize_cuts(&[
            RewindCut::new(u64::MAX - 5, u64::MAX - 2).unwrap(),
            RewindCut::new(u64::MAX - 1, u64::MAX).unwrap(),
        ]);
        assert_eq!(
            cuts,
            vec![RewindCut {
                from_seq: u64::MAX - 5,
                through_seq: u64::MAX,
            }]
        );
        assert!(is_seq_cut(&cuts, u64::MAX));
        assert!(!is_seq_cut(&cuts, u64::MAX - 6));
        assert_eq!(first_visible_after(&cuts, u64::MAX - 6), u64::MAX);
        assert_eq!(trailing_cut_through(&cuts, u64::MAX - 6), u64::MAX);
        assert_eq!(trailing_cut_through(&cuts, u64::MAX - 3), u64::MAX);
        assert_eq!(trailing_cut_through(&cuts, u64::MAX), u64::MAX);
        assert_eq!(trailing_cut_through(&cuts, u64::MAX - 7), u64::MAX - 7);
        assert_eq!(last_visible_before(&cuts, u64::MAX), Some(u64::MAX - 6));
        assert_eq!(count_visible_in_range(&cuts, u64::MAX - 7, u64::MAX), 2);
        assert_eq!(count_visible_in_range(&cuts, u64::MAX - 5, u64::MAX), 0);
    }
}
