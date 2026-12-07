//! Checklist item create + toggle.
//!
//! Two creation paths:
//!
//! - **Add from CAR library** — pick a known form code; we look up its
//!   canonical group + name automatically.
//! - **Add custom item** — free-text title, lands in
//!   `Additional Disclosures` so it's visible but never blocks compliance.

use axum::Form;
use axum::extract::{Path, State};
use axum::response::Redirect;
use serde::Deserialize;
use surrealdb::types::{RecordId, SurrealValue};

use crate::auth::CurrentUser;
use crate::controllers::transactions::authorize_transaction;
use crate::error::AppError;
use crate::forms::{self, FormGroup};
use crate::models::{ChecklistItem, NewChecklistItem};
use crate::state::AppState;

#[derive(Debug, Deserialize)]
pub struct NewItemInput {
    /// Either a CAR form code (preferred) or empty if `title` is set.
    #[serde(default)]
    pub form_code: Option<String>,
    /// Custom title for free-text items. Ignored if `form_code` is set.
    #[serde(default)]
    pub title: Option<String>,
    /// Optional required flag — defaults to false for additions.
    #[serde(default)]
    pub required: Option<String>,
}

pub async fn create(
    State(state): State<AppState>,
    user: CurrentUser,
    Path(id): Path<String>,
    Form(input): Form<NewItemInput>,
) -> Result<Redirect, AppError> {
    let tx_id = RecordId::new("transaction", id.as_str());
    let tx = authorize_transaction(&state, &user, &tx_id).await?;

    // Existing rows: their codes + sections place the new item, and one
    // below the lowest position puts it at the TOP of its category, where
    // the person who just added it can reach it (client request, Dec
    // 2026; v0.17.0 had it at the bottom). Positions only order rows
    // within a category, so going below zero is fine.
    #[derive(serde::Deserialize, SurrealValue)]
    struct ExistingRow {
        id: RecordId,
        form_code: Option<String>,
        group_name: String,
        group_order: i64,
        position: i64,
    }
    let mut existing_q = state
        .db
        .query(
            "SELECT id, form_code, group_name, group_order, position FROM $t->has_item->checklist_item",
        )
        .bind(("t", tx_id.clone()))
        .await?;
    let existing: Vec<ExistingRow> = existing_q.take(0)?;
    let position = existing
        .iter()
        .map(|r| r.position)
        .min()
        .map_or(0, |p| p - 1);

    let required = input
        .required
        .as_deref()
        .map(|v| matches!(v, "1" | "true" | "on" | "yes"))
        .unwrap_or(false);

    // Scrubbed before anything downstream sees it. A code that matches no
    // known form is kept verbatim by design (see below), and
    // `checklist_item.form_code` has no ASSERT, so without this a newline
    // typed here reached the upload log line and the export manifest —
    // both of which are plain text an operator or auditor reads as
    // authoritative.
    let submitted_code = input
        .form_code
        .as_deref()
        .map(|c| crate::sanitize::scrub_line(c, 80))
        .filter(|s| !s.is_empty());

    let new_item = match submitted_code.as_deref() {
        Some(code) => {
            // Resolve metadata from the brokerage's DB catalog first —
            // that's what the Add-an-item picker offered, and it's the
            // only source that knows admin-added and broker-custom
            // forms. Codes it doesn't know fall back to the compiled
            // CAR library, and finally to a graceful free-text item
            // (title = code, group = Additional) so a hand-typed code
            // is never rejected.
            let db_form =
                crate::db::forms::find_brokerage_form(&state.db, &user.brokerage_id, code)
                    .await
                    .map_err(|e| AppError::Internal(e.context("resolving form for add")))?;
            let compiled = forms::lookup(code);

            let canonical_code = db_form
                .as_ref()
                .map(|f| f.code.clone())
                .or_else(|| compiled.map(|f| f.code.to_string()))
                .unwrap_or_else(|| code.to_string());
            let title = db_form
                .as_ref()
                .map(|f| f.name.clone())
                .or_else(|| compiled.map(|f| f.name.to_string()))
                .unwrap_or_else(|| code.to_string());
            let allows_multiple = db_form
                .as_ref()
                .map(|f| f.allows_multiple)
                .or_else(|| compiled.map(|f| f.allows_multiple))
                .unwrap_or(false);
            // Group: the DB form's own group when it has one; otherwise
            // infer from the code. `seed_group()` maps to the same
            // (name, order) the seeder used, so a manually-added form
            // buckets with its seeded peers.
            let catalog_group = match db_form.as_ref().and_then(|f| f.group()) {
                Some((name, order)) => (name, order),
                None => {
                    let g = compiled
                        .map(|f| forms::infer_group_from_code(f.code))
                        .unwrap_or(FormGroup::AdditionalDisclosures);
                    let (n, o) = g.seed_group();
                    (n.to_string(), o)
                }
            };
            // Contracts no default checklist carries (RLAN, NCPA, PMA...)
            // join this transaction's own contract section when its type
            // is one the form is meant for: beside the anchor contract if
            // it's on the list, else where that contract would sit.
            let placed = forms::contract_placement(&canonical_code)
                .filter(|p| p.types.contains(&tx.type_enum()))
                .map(|p| {
                    p.anchor
                        .codes()
                        .iter()
                        .find_map(|anchor| {
                            existing.iter().find(|r| {
                                r.form_code
                                    .as_deref()
                                    .is_some_and(|c| c.eq_ignore_ascii_case(anchor))
                            })
                        })
                        .map(|r| (r.group_name.clone(), r.group_order))
                        .unwrap_or_else(|| {
                            let side = forms::sales_side(tx.sales_enum());
                            let (n, o) = p.anchor.fallback_group(tx.type_enum(), side).seed_group();
                            (n.to_string(), o)
                        })
                });
            let (group_name, group_order) = placed.unwrap_or(catalog_group);

            // The picker offers the whole catalog, including forms already
            // on this checklist — so single-instance duplicates must be
            // rejected here. Forms marked `allows_multiple` (addenda,
            // counter offers) are always allowed again.
            // Picking one that's already there isn't an error worth a
            // dead-end page: take them straight to the existing row.
            let already_on_checklist = existing.iter().find(|r| {
                r.form_code
                    .as_deref()
                    .is_some_and(|c| c.eq_ignore_ascii_case(&canonical_code))
            });
            if let (false, Some(row)) = (allows_multiple, already_on_checklist) {
                return Ok(Redirect::to(&item_anchor(&id, &row.id)));
            }

            NewChecklistItem {
                title,
                form_code: Some(canonical_code),
                group_name,
                group_order,
                position,
                required,
            }
        }
        None => {
            let title = input
                .title
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| AppError::invalid("Either pick a form or enter a custom title."))?
                .to_string();
            let (group_name, group_order) = FormGroup::AdditionalDisclosures.seed_group();
            NewChecklistItem {
                title,
                form_code: None,
                group_name: group_name.to_string(),
                group_order,
                position,
                required,
            }
        }
    };

    let item: Option<ChecklistItem> = state.db.create("checklist_item").content(new_item).await?;
    let item = item
        .ok_or_else(|| AppError::Internal(anyhow::anyhow!("checklist insert returned nothing")))?;
    let landing = item_anchor(&id, &item.id);

    state
        .db
        .query("RELATE $t->has_item->$c")
        .bind(("t", tx_id.clone()))
        .bind(("c", item.id))
        .await?;

    state
        .events
        .publish(crate::events::Event::BrokerageMutation(
            user.brokerage_id.clone(),
        ));

    Ok(Redirect::to(&landing))
}

/// The transaction page scrolled to one checklist row. The page opens
/// the row's category and highlights it (`checklist-state.js`).
fn item_anchor(tx_key: &str, item: &RecordId) -> String {
    format!(
        "/app/transactions/{tx_key}#item-{}",
        crate::db::record_key(item)
    )
}

pub async fn approve(
    State(state): State<AppState>,
    user: CurrentUser,
    Path(item_id): Path<String>,
) -> Result<Redirect, AppError> {
    set_approval(&state, &user, item_id, "approved", None).await
}

/// POST body for the Deny action. The reason field is optional — the
/// review workflow shouldn't be blocked on the reviewer typing one, but
/// when supplied it becomes a comment on the item so the agent sees the
/// explanation in the same thread they already read.
#[derive(Debug, Deserialize)]
pub struct DenyInput {
    #[serde(default)]
    pub reason: Option<String>,
}

pub async fn deny(
    State(state): State<AppState>,
    user: CurrentUser,
    Path(item_id): Path<String>,
    Form(input): Form<DenyInput>,
) -> Result<Redirect, AppError> {
    set_approval(&state, &user, item_id, "denied", input.reason).await
}

async fn set_approval(
    state: &AppState,
    user: &CurrentUser,
    item_id: String,
    new_status: &'static str,
    reason: Option<String>,
) -> Result<Redirect, AppError> {
    if !user.role.can_review() {
        return Err(AppError::Forbidden);
    }
    let item_ref = RecordId::new("checklist_item", item_id.as_str());

    // Find the owning transaction via the incoming `has_item` edge so we
    // can authorize the caller and redirect them back.
    let mut response = state
        .db
        .query("SELECT VALUE in FROM has_item WHERE out = $c LIMIT 1")
        .bind(("c", item_ref.clone()))
        .await?;
    let txs: Vec<RecordId> = response.take(0)?;
    let tx_id = txs.into_iter().next().ok_or(AppError::NotFound)?;
    let _ = authorize_transaction(state, user, &tx_id).await?;

    // Nothing to review until something has actually been uploaded against
    // the item — the UI hides the buttons in this state, but enforce it
    // server-side too so a direct POST can't bypass the gate.
    let mut count_q = state
        .db
        .query("SELECT count() FROM $c<-for_item<-document GROUP ALL")
        .bind(("c", item_ref.clone()))
        .await?;
    #[derive(serde::Deserialize, SurrealValue)]
    struct CountRow {
        count: i64,
    }
    let count: Option<CountRow> = count_q.take(0)?;
    if count.map(|c| c.count).unwrap_or(0) == 0 {
        return Err(AppError::invalid(
            "Nothing to review — no document has been uploaded against this item yet.",
        ));
    }

    state
        .db
        .query(
            "UPDATE $c SET
                approval_status = $s,
                reviewed_at     = time::now(),
                reviewed_by     = $u",
        )
        .bind(("c", item_ref.clone()))
        .bind(("u", user.user_id.clone()))
        .bind(("s", new_status))
        .await?;

    // If the reviewer supplied a reason on Deny, drop it into the item's
    // comment thread so the agent reads the explanation in the place
    // they're already watching. Empty / whitespace-only is silently
    // skipped — the prompt is optional.
    if let Some(text) = reason
        && !text.trim().is_empty()
    {
        crate::controllers::comments::insert_comment(state, user, item_ref, text).await?;
    }

    state
        .events
        .publish(crate::events::Event::BrokerageMutation(
            user.brokerage_id.clone(),
        ));

    let key = crate::db::record_key(&tx_id);
    Ok(Redirect::to(&format!("/app/transactions/{key}")))
}

/// POST `/app/checklist/{id}/bypass`: a broker or compliance officer
/// marks a placeholder as not needed on this file. Even mandatory forms
/// can be excluded under the right circumstances, and without this the
/// file could never reach 100%. Only an empty placeholder (nothing
/// uploaded) can be bypassed; once a document exists it gets reviewed
/// like any other.
pub async fn bypass(
    State(state): State<AppState>,
    user: CurrentUser,
    Path(item_id): Path<String>,
) -> Result<Redirect, AppError> {
    set_bypass(&state, &user, item_id, true).await
}

/// POST `/app/checklist/{id}/unbypass`: undo a bypass, putting the
/// placeholder back to awaiting upload.
pub async fn unbypass(
    State(state): State<AppState>,
    user: CurrentUser,
    Path(item_id): Path<String>,
) -> Result<Redirect, AppError> {
    set_bypass(&state, &user, item_id, false).await
}

async fn set_bypass(
    state: &AppState,
    user: &CurrentUser,
    item_id: String,
    bypassed: bool,
) -> Result<Redirect, AppError> {
    if !user.role.can_review() {
        return Err(AppError::Forbidden);
    }
    let item_ref = RecordId::new("checklist_item", item_id.as_str());

    let mut response = state
        .db
        .query("SELECT VALUE in FROM has_item WHERE out = $c LIMIT 1")
        .bind(("c", item_ref.clone()))
        .await?;
    let txs: Vec<RecordId> = response.take(0)?;
    let tx_id = txs.into_iter().next().ok_or(AppError::NotFound)?;
    let _ = authorize_transaction(state, user, &tx_id).await?;

    if bypassed {
        #[derive(serde::Deserialize, SurrealValue)]
        struct CountRow {
            count: i64,
        }
        let mut count_q = state
            .db
            .query("SELECT count() FROM $c<-for_item<-document GROUP ALL")
            .bind(("c", item_ref.clone()))
            .await?;
        let count: Option<CountRow> = count_q.take(0)?;
        if count.map(|c| c.count).unwrap_or(0) > 0 {
            return Err(AppError::invalid(
                "This item already has a document. Approve or deny it instead of bypassing.",
            ));
        }
        state
            .db
            .query("UPDATE $c SET bypassed_at = time::now(), bypassed_by = $u")
            .bind(("c", item_ref))
            .bind(("u", user.user_id.clone()))
            .await?
            .check()?;
    } else {
        state
            .db
            .query("UPDATE $c SET bypassed_at = NONE, bypassed_by = NONE")
            .bind(("c", item_ref))
            .await?
            .check()?;
    }

    state
        .events
        .publish(crate::events::Event::BrokerageMutation(
            user.brokerage_id.clone(),
        ));

    let key = crate::db::record_key(&tx_id);
    Ok(Redirect::to(&format!("/app/transactions/{key}")))
}

// `infer_group_from_code` moved to `crate::forms` — the catalog
// backfill seeder places picker-only forms with the same rules the
// manual-add path uses, so both call one implementation.
