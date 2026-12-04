//! Pure rewind interval-folding cut algebra and shared wire types (minor 77).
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

/// Advance `after_seq` across any normalized cut that immediately covers `after_seq + 1`.
///
/// Returns `cut.through_seq` when `after_seq + 1` falls inside a cut, or `after_seq` unchanged
/// otherwise (including when `after_seq == u64::MAX`), so an exact `u64::MAX` boundary never
/// overflows.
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

/// Whether a run can be rewound now ([`crate::event::SessionSummary::rewind`], minor 77).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionRewindState {
    pub available: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EditDelivery {
    Sent,
    NotSent,
    Unknown,
}

impl EditDelivery {
    pub fn confirmed(self) -> Option<bool> {
        match self {
            Self::Sent => Some(true),
            Self::NotSent => Some(false),
            Self::Unknown => None,
        }
    }

    pub fn from_confirmation(sent: Option<bool>) -> Self {
        match sent {
            Some(true) => Self::Sent,
            Some(false) => Self::NotSent,
            None => Self::Unknown,
        }
    }
}

/// Outcome of [`crate::ws::ClientMessage::Rewind`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum RewindResult {
    Committed {
        op_id: String,
        session_uid: String,
        rewind_epoch: u64,
        cut: RewindCut,
        edited_prompt_delivery: EditDelivery,
        replayed: bool,
    },
    Applied {
        op_id: String,
        session_uid: String,
        rewind_epoch: u64,
        cut: RewindCut,
        /// Whether the request's `edited_prompt` was sent as the next turn after the cut. `false`
        /// when the send failed; the cut stands either way.
        edited_prompt_sent: bool,
    },
    Duplicate {
        op_id: String,
        rewind_epoch: u64,
        cut: RewindCut,
    },
    Refused {
        reason: String,
    },
    Failed {
        reason: String,
    },
}

impl RewindResult {
    pub fn for_client(self, reports_delivery: bool) -> Self {
        if reports_delivery {
            return self;
        }
        match self {
            Self::Committed {op_id,session_uid,rewind_epoch,cut,edited_prompt_delivery,..} => {
                match edited_prompt_delivery.confirmed() {
                    Some(edited_prompt_sent) => Self::Applied {op_id,session_uid,rewind_epoch,cut,edited_prompt_sent},
                    None => Self::Failed {reason: "The conversation was rewound. We couldn’t confirm whether your edited message was sent.".into()},
                }
            }
            other => other,
        }
    }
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
    fn seq_visibility_and_trailing_cut_skip_cuts_cleanly() {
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

        assert_eq!(trailing_cut_through(&cuts, 1), 1);
        assert_eq!(trailing_cut_through(&cuts, 2), 6);
        assert_eq!(trailing_cut_through(&cuts, 9), 12);
        assert_eq!(trailing_cut_through(&cuts, 12), 12);
    }

    #[test]
    fn wire_types_round_trip_serde_cleanly() {
        let applied = RewindResult::Applied {
            op_id: "op-1".into(),
            session_uid: "u1".into(),
            rewind_epoch: 2,
            cut: RewindCut::new(5, 18).unwrap(),
            edited_prompt_sent: false,
        };
        let back: RewindResult =
            serde_json::from_str(&serde_json::to_string(&applied).unwrap()).unwrap();
        assert_eq!(back, applied);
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
        assert_eq!(trailing_cut_through(&cuts, u64::MAX - 6), u64::MAX);
        assert_eq!(trailing_cut_through(&cuts, u64::MAX - 3), u64::MAX);
        assert_eq!(trailing_cut_through(&cuts, u64::MAX), u64::MAX);
        assert_eq!(trailing_cut_through(&cuts, u64::MAX - 7), u64::MAX - 7);
    }
}
