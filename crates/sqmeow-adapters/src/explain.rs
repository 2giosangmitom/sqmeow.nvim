//! Shared helpers for normalizing and validating adapter execution plans.

use sqmeow_db::{
    adapter::ExplainPlan,
    error::{Error, Result},
    result::ResultSet,
};

/// Plan length is independent of the user's result grid row limit.
pub(crate) const PLAN_ROWS: usize = 10_000;

pub(crate) fn estimated_only(analyze: bool, engine: &str) -> Result<()> {
    if analyze {
        return Err(Error::driver(format!(
            "{engine} supports estimated plans only"
        )));
    }
    Ok(())
}

/// Limit generated SQL to bodies that the database can plan without executing
/// session commands, procedural blocks, or unsupported utility statements.
pub(crate) fn query_body(statement: &str, verbs: &[&str]) -> Result<()> {
    let first = sqmeow_db::sql::first_word(statement);
    if verbs.contains(&first.as_str()) || statement.trim_start().starts_with('(') {
        return Ok(());
    }
    Err(Error::driver("this statement has no execution plan"))
}

pub(crate) const QUERIES: &[&str] = &["select", "with", "values", "table"];
pub(crate) const QUERIES_AND_DML: &[&str] = &[
    "select", "with", "values", "table", "insert", "update", "delete", "merge", "replace",
];

pub(crate) fn column(
    engine: &'static str,
    format: &'static str,
    result: &ResultSet,
    column: usize,
) -> Result<ExplainPlan> {
    if result.is_truncated() {
        return Err(Error::driver(format!("the plan exceeds {PLAN_ROWS} rows")));
    }
    let raw = (0..result.row_count())
        .filter_map(|row| result.cell(row, column))
        .map(|cell| cell.text("").into_owned())
        .collect::<Vec<_>>()
        .join("\n");
    Ok(ExplainPlan {
        engine,
        format,
        raw,
    })
}
