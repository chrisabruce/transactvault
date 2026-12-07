//! One-time repair: move hand-added checklist items to the TOP of their
//! category, newest first.
//!
//! History: before v0.17.0, "Add an item" gave a new row `position =
//! number of items on the checklist`, so where it landed depended on
//! the category. v0.17.0 (version 1 of this repair) moved them all to
//! the bottom. The client then asked for the top instead, for faster
//! access, which is where "Add an item" now puts new rows (one below
//! the lowest position). Version 2 moves every existing hand-added row
//! there too, so old and new files read the same way.
//!
//! The repair, per transaction:
//!
//! - Rows whose form is on the checklist this transaction's type / side
//!   / condition resolves to today are **left exactly as they are**.
//! - Every other row (hand-added forms, custom items, forms kept in
//!   Additional Disclosures after a type change because they had files)
//!   is renumbered to sit above all of those, most recently added first.
//!
//! Only `position` changes, and only on rows whose value actually
//! differs. Gated by `seed_meta` so it runs once per database.

use std::collections::HashMap;

use anyhow::Context;
use chrono::{DateTime, Utc};
use serde::Deserialize;
use surrealdb::Surreal;
use surrealdb::engine::any::Any;
use surrealdb::types::{RecordId, SurrealValue};

use crate::forms;
use crate::models::{SalesType, SpecialSalesCondition, TransactionType};

const META_KEY: &str = "reposition_added_items_version";
const VERSION: i64 = 2;

#[derive(Debug, Deserialize, SurrealValue)]
struct TxRow {
    id: RecordId,
    transaction_type: String,
    sales_type: String,
    special_sales_condition: String,
    brokerage: Option<RecordId>,
}

#[derive(Debug, Clone, Deserialize, SurrealValue)]
struct ItemRow {
    id: RecordId,
    form_code: Option<String>,
    position: i64,
    created_at: DateTime<Utc>,
}

/// Run the repair if this database hasn't had it yet.
pub async fn reposition_added_items(db: &Surreal<Any>) -> anyhow::Result<()> {
    let mut q = db
        .query("SELECT VALUE value FROM seed_meta WHERE key = $k LIMIT 1")
        .bind(("k", META_KEY))
        .await
        .context("reading reposition version")?;
    let stored: Option<i64> = q
        .take::<Vec<i64>>(0)
        .ok()
        .and_then(|v| v.into_iter().next());
    if stored.unwrap_or(0) >= VERSION {
        return Ok(());
    }

    let (transactions, rows) = reposition_all(db).await?;

    db.query(
        "DELETE seed_meta WHERE key = $k; \
         CREATE seed_meta SET key = $k, value = $v;",
    )
    .bind(("k", META_KEY))
    .bind(("v", VERSION))
    .await
    .context("recording reposition version")?
    .check()
    .context("recording reposition version")?;

    tracing::info!(
        transactions,
        rows,
        "moved hand-added checklist items to the top of their category"
    );
    Ok(())
}

/// Returns (transactions touched, rows moved).
async fn reposition_all(db: &Surreal<Any>) -> anyhow::Result<(usize, usize)> {
    let mut q = db
        .query(
            "SELECT id, transaction_type, sales_type, special_sales_condition,
                    (<-has_transaction<-brokerage)[0] AS brokerage
             FROM transaction",
        )
        .await
        .context("loading transactions")?;
    let txs: Vec<TxRow> = q.take(0).context("decoding transactions")?;

    // The default checklist only depends on (brokerage, type, side,
    // condition), so resolve each combination once.
    let mut defaults: HashMap<String, Vec<String>> = HashMap::new();
    let (mut touched, mut moved) = (0usize, 0usize);

    for tx in txs {
        let Some(brokerage) = tx.brokerage.as_ref() else {
            continue;
        };
        let (Some(t), Some(s), Some(c)) = (
            TransactionType::parse(&tx.transaction_type),
            SalesType::parse(&tx.sales_type),
            SpecialSalesCondition::parse(&tx.special_sales_condition),
        ) else {
            continue;
        };
        let cache_key = format!(
            "{}|{}|{}|{}",
            crate::db::record_key(brokerage),
            t.as_str(),
            forms::sales_side(s).as_str(),
            c.as_str()
        );
        if !defaults.contains_key(&cache_key) {
            let codes = default_codes(db, brokerage, t, s, c).await?;
            defaults.insert(cache_key.clone(), codes);
        }
        let codes = &defaults[&cache_key];

        let mut q = db
            .query("SELECT id, form_code, position, created_at FROM $t->has_item->checklist_item")
            .bind(("t", tx.id.clone()))
            .await
            .context("loading checklist")?;
        let items: Vec<ItemRow> = q.take(0).context("decoding checklist")?;

        let updates = plan(&items, codes);
        if updates.is_empty() {
            continue;
        }
        touched += 1;
        moved += updates.len();
        for (id, position) in updates {
            db.query("UPDATE $i SET position = $p")
                .bind(("i", id))
                .bind(("p", position))
                .await
                .context("moving checklist item")?
                .check()
                .context("moving checklist item")?;
        }
    }
    Ok((touched, moved))
}

/// Upper-cased form codes on the default checklist for this shape,
/// from the brokerage's catalog (falling back to the compiled engine,
/// exactly like a new transaction).
async fn default_codes(
    db: &Surreal<Any>,
    brokerage: &RecordId,
    t: TransactionType,
    s: SalesType,
    c: SpecialSalesCondition,
) -> anyhow::Result<Vec<String>> {
    let resolved = super::forms::resolve_checklist(
        db,
        brokerage,
        t.as_str(),
        forms::sales_side(s).as_str(),
        c.as_str(),
    )
    .await?;
    Ok(if resolved.is_empty() {
        forms::build_default_checklist(t, c, s)
            .into_iter()
            .map(|d| d.code.to_ascii_uppercase())
            .collect()
    } else {
        resolved
            .into_iter()
            .map(|f| f.code.to_ascii_uppercase())
            .collect()
    })
}

/// Which rows move, and where to. Default-checklist rows anchor; every
/// other row is numbered below the lowest anchor, newest at the top,
/// matching what "Add an item" does going forward (each add takes
/// `min - 1`). Ties within the same second keep their current relative
/// order, so a batch created together never gets shuffled.
fn plan(items: &[ItemRow], default_codes: &[String]) -> Vec<(RecordId, i64)> {
    let is_default = |i: &ItemRow| {
        i.form_code
            .as_deref()
            .is_some_and(|c| default_codes.iter().any(|d| d.eq_ignore_ascii_case(c)))
    };
    let floor = items
        .iter()
        .filter(|i| is_default(i))
        .map(|i| i.position)
        .min()
        .unwrap_or(0);

    let mut extras: Vec<&ItemRow> = items.iter().filter(|i| !is_default(i)).collect();
    extras.sort_by_key(|i| (std::cmp::Reverse(i.created_at.timestamp()), i.position));
    let top = floor - extras.len() as i64;

    extras
        .into_iter()
        .enumerate()
        .filter_map(|(n, i)| {
            let target = top + n as i64;
            (i.position != target).then(|| (i.id.clone(), target))
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(key: &str, code: Option<&str>, position: i64, secs: i64) -> ItemRow {
        ItemRow {
            id: RecordId::new("checklist_item", key),
            form_code: code.map(str::to_string),
            position,
            created_at: DateTime::from_timestamp(secs, 0).unwrap(),
        }
    }

    #[test]
    fn hand_added_rows_sit_above_the_defaults_newest_first() {
        let defaults = vec!["RLA".to_string(), "AD".to_string()];
        // Where version 1 of the repair left them: at the bottom.
        let items = vec![
            row("rla", Some("RLA"), 100, 0),
            row("ad", Some("AD"), 199, 0),
            row("custom", None, 201, 50),         // added second
            row("prbs", Some("PRBS-B"), 200, 10), // added first
        ];
        let moves = plan(&items, &defaults);
        assert_eq!(
            moves,
            vec![
                (RecordId::new("checklist_item", "custom"), 98),
                (RecordId::new("checklist_item", "prbs"), 99),
            ]
        );
        // Running again on the result is a no-op.
        let after = vec![
            row("rla", Some("RLA"), 100, 0),
            row("ad", Some("AD"), 199, 0),
            row("custom", None, 98, 50),
            row("prbs", Some("PRBS-B"), 99, 10),
        ];
        assert!(plan(&after, &defaults).is_empty());
    }

    #[test]
    fn untouched_checklist_needs_no_moves() {
        let defaults = vec!["RLA".to_string()];
        let items = vec![row("rla", Some("RLA"), 100, 0)];
        assert!(plan(&items, &defaults).is_empty());
    }
}
