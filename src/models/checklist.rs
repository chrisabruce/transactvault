//! `checklist_item` table — one compliance step on a transaction.
//!
//! Each item now lives inside a named group (matching the printed CAR
//! checklists: Mandatory Disclosures, Escrow Documents, etc.) and may
//! point at a specific form code in the master CAR library. Custom items
//! created by an agent leave `form_code` as `None`.

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use surrealdb::types::{RecordId, SurrealValue};

use crate::db::record_key;

/// TC review verdict on a single checklist item.
///
/// The agent uploads a document; the row sits at `Pending` until a TC or
/// broker reviews it. `Approved` counts toward the compliance progress
/// bar; `Denied` does not, and a comment thread is the canonical place
/// for the reviewer to explain why.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ApprovalStatus {
    Pending,
    Approved,
    Denied,
}

impl ApprovalStatus {
    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "pending" => Some(ApprovalStatus::Pending),
            "approved" => Some(ApprovalStatus::Approved),
            "denied" => Some(ApprovalStatus::Denied),
            _ => None,
        }
    }

    pub fn is_approved(self) -> bool {
        matches!(self, ApprovalStatus::Approved)
    }

    pub fn is_denied(self) -> bool {
        matches!(self, ApprovalStatus::Denied)
    }
}

/// One compliance step on a transaction. Hangs off a transaction via
/// the `has_item` graph edge; document uploads attach via `for_item`.
/// The `approval_status` column stores the [`ApprovalStatus`] slug —
/// read via [`Self::status`].
#[derive(Debug, Clone, Serialize, Deserialize, SurrealValue)]
pub struct ChecklistItem {
    pub id: RecordId,
    pub title: String,
    /// CAR library form code (`"RPA"`, `"TDS"`, etc.) when the item
    /// was seeded from the master library; `None` for custom items
    /// the agent or broker added by hand.
    pub form_code: Option<String>,
    /// Display name of the group this item renders under (from the
    /// resolved form's `form_group`), plus its sort order. Snapshotted
    /// at creation so rendering needn't re-resolve the form library.
    pub group_name: String,
    pub group_order: i64,
    /// Sort key within the group; the seeder assigns these by canonical
    /// CAR ordering, and manually-added items append after.
    pub position: i64,
    /// `true` items count toward the "compliance complete" gate.
    pub required: bool,
    /// Slug from [`ApprovalStatus`]. Don't read directly — use
    /// [`Self::status`] / [`Self::is_approved`] / [`Self::is_denied`].
    pub approval_status: String,
    pub reviewed_at: Option<DateTime<Utc>>,
    pub reviewed_by: Option<RecordId>,
    /// Set when a broker / compliance officer bypassed the item (marked
    /// it not needed on this file). Counts as complete.
    #[serde(default)]
    pub bypassed_at: Option<DateTime<Utc>>,
    #[serde(default)]
    pub bypassed_by: Option<RecordId>,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

impl ChecklistItem {
    pub fn url_key(&self) -> String {
        record_key(&self.id)
    }

    pub fn status(&self) -> ApprovalStatus {
        ApprovalStatus::parse(&self.approval_status).unwrap_or(ApprovalStatus::Pending)
    }

    pub fn is_approved(&self) -> bool {
        self.status().is_approved()
    }

    pub fn is_denied(&self) -> bool {
        self.status().is_denied()
    }

    pub fn is_bypassed(&self) -> bool {
        self.bypassed_at.is_some()
    }

    /// Counts toward compliance progress: approved, or bypassed.
    pub fn is_complete(&self) -> bool {
        self.is_approved() || self.is_bypassed()
    }
}

#[derive(Debug, Clone, Serialize, SurrealValue)]
pub struct NewChecklistItem {
    pub title: String,
    pub form_code: Option<String>,
    pub group_name: String,
    pub group_order: i64,
    pub position: i64,
    pub required: bool,
}
