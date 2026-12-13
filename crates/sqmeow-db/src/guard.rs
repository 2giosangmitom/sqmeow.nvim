//! Detects destructive and write statements.

use sqlparser::ast::{
    AlterTableOperation, BinaryOperator, Expr, MergeAction, SetExpr, Statement, Value,
};
use sqlparser::dialect::MsSqlDialect;
use sqlparser::parser::{Parser, ParserOptions};

use crate::adapter::Dialect;
use crate::sql::first_word;

/// Words that write wherever they sit in a SQL or CQL statement.
const SQL_WRITES: &[&str] = &[
    "insert", "update", "delete", "drop", "alter", "create", "truncate", "grant", "revoke",
    "merge", "call", "copy",
];

/// Words that write wherever they sit in a SurrealQL statement. `fn` is a user-defined function,
/// which may write.
const SURREAL_WRITES: &[&str] = &[
    "create", "update", "upsert", "delete", "insert", "relate", "remove", "define", "alter",
    "kill", "rebuild", "fn",
];

/// Redis commands that only read.
const REDIS_READS: &[&str] = &[
    "get",
    "mget",
    "getrange",
    "strlen",
    "exists",
    "type",
    "ttl",
    "pttl",
    "keys",
    "scan",
    "dbsize",
    "info",
    "ping",
    "echo",
    "time",
    "select",
    "object",
    "memory",
    "hget",
    "hmget",
    "hgetall",
    "hkeys",
    "hvals",
    "hlen",
    "hexists",
    "hstrlen",
    "hscan",
    "lrange",
    "llen",
    "lindex",
    "lpos",
    "smembers",
    "scard",
    "sismember",
    "smismember",
    "srandmember",
    "sscan",
    "sinter",
    "sunion",
    "sdiff",
    "zrange",
    "zrangebyscore",
    "zrevrange",
    "zrevrangebyscore",
    "zcard",
    "zscore",
    "zrank",
    "zrevrank",
    "zcount",
    "zscan",
    "xrange",
    "xrevrange",
    "xlen",
    "xinfo",
];

/// MongoDB commands that only read.
const MONGO_READS: &[&str] = &[
    "find",
    "aggregate",
    "count",
    "distinct",
    "listCollections",
    "listDatabases",
    "listIndexes",
    "dbStats",
    "collStats",
    "ping",
    "buildInfo",
    "serverStatus",
    "hello",
    "isMaster",
    "explain",
];

/// Describe what `statement` may destroy.
///
/// Use this check to decide when to prompt for confirmation. Dialect
/// syntax and server-side functions can hide a statement's effects from the
/// scanner. Enforce permissions in the database for untrusted statements.
pub fn danger(dialect: Dialect, statement: &str) -> Option<String> {
    match dialect {
        Dialect::Redis => {
            let words: Vec<&str> = statement.split_whitespace().collect();
            let word = words.first()?.to_ascii_lowercase();
            match word.as_str() {
                "flushall" | "flushdb" => {
                    Some(format!("{} empties the database", word.to_uppercase()))
                }
                "del" | "unlink" if words.len() > 2 => Some(format!(
                    "{} removes {} keys",
                    word.to_uppercase(),
                    words.len() - 1
                )),
                _ => None,
            }
        }
        Dialect::MongoDb => mongo_danger(statement),
        Dialect::SurrealDb => surreal_danger(statement),
        Dialect::MsSql => mssql_danger(statement),
        _ => {
            let words = words(dialect, statement);
            // The verb a CTE leads up to, or the first one.
            let verb = words.iter().position(|(word, depth)| {
                *depth == 0
                    && matches!(
                        word.as_str(),
                        "select"
                            | "insert"
                            | "update"
                            | "delete"
                            | "drop"
                            | "truncate"
                            | "merge"
                            | "alter"
                            | "create"
                            | "replace"
                    )
            })?;
            let first = words[verb].0.as_str();
            match first {
                "drop" | "truncate" => Some(format!("{} cannot be undone", first.to_uppercase())),
                "delete" | "update" if !narrows(&words[verb..]) => Some(format!(
                    "{} without WHERE changes every row",
                    first.to_uppercase()
                )),
                _ => None,
            }
        }
    }
}

fn mssql_danger(batch: &str) -> Option<String> {
    let options = ParserOptions {
        require_semicolon_stmt_delimiter: false,
        ..ParserOptions::default()
    };
    let parsed = Parser::new(&MsSqlDialect {})
        .with_options(options)
        .try_with_sql(batch)
        .and_then(|mut parser| parser.parse_statements());
    if let Ok(statements) = parsed {
        return statements.iter().find_map(mssql_statement_danger);
    }

    // Keep checking batches with T-SQL syntax the parser doesn't support.
    let tokens = scan_words(Dialect::MsSql, batch, true);
    for (at, (word, depth)) in tokens.iter().enumerate() {
        if matches!(word.as_str(), "drop" | "truncate") {
            return Some(format!("{} cannot be undone", word.to_uppercase()));
        }
        if !matches!(word.as_str(), "update" | "delete") {
            continue;
        }
        if matches!(&tokens[..at], [.., (on, level)] if on == "on" && level == depth)
            && tokens.get(at + 1).is_some_and(|(action, level)| {
                level == depth && matches!(action.as_str(), "cascade" | "no" | "set")
            })
            && tokens[..at]
                .iter()
                .rev()
                .take_while(|(word, level)| level >= depth && word != ";")
                .any(|(word, level)| level == depth && word == "references")
        {
            continue;
        }
        let end = tokens[at + 1..]
            .iter()
            .position(|(w, d)| {
                d <= depth
                    && matches!(
                        w.as_str(),
                        ";" | "select"
                            | "insert"
                            | "update"
                            | "delete"
                            | "merge"
                            | "exec"
                            | "execute"
                    )
            })
            .map_or(tokens.len(), |i| at + 1 + i);
        if !narrows(&tokens[at..end]) {
            return Some(format!(
                "{} without WHERE changes every row",
                word.to_uppercase()
            ));
        }
    }
    None
}

fn mssql_statement_danger(statement: &Statement) -> Option<String> {
    let (verb, selection) = match statement {
        Statement::Delete(delete) => ("DELETE", delete.selection.as_ref()),
        Statement::Update(update) => ("UPDATE", update.selection.as_ref()),
        Statement::Merge(merge) => {
            merge
                .clauses
                .iter()
                .find_map(|clause| match &clause.action {
                    MergeAction::Delete { .. } => Some(("DELETE", None)),
                    MergeAction::Update(_) => Some(("UPDATE", None)),
                    _ => None,
                })?
        }
        Statement::Drop { .. }
        | Statement::DropFunction(_)
        | Statement::DropProcedure { .. }
        | Statement::DropTrigger(_) => return Some("DROP cannot be undone".into()),
        Statement::Truncate(_) => return Some("TRUNCATE cannot be undone".into()),
        Statement::AlterTable(table)
            if table.operations.iter().any(|operation| {
                matches!(
                    operation,
                    AlterTableOperation::DropColumn { .. }
                        | AlterTableOperation::DropConstraint { .. }
                )
            }) =>
        {
            return Some("DROP cannot be undone".into());
        }
        Statement::Query(query) => {
            return match query.body.as_ref() {
                SetExpr::Delete(statement)
                | SetExpr::Update(statement)
                | SetExpr::Merge(statement) => mssql_statement_danger(statement),
                _ => None,
            };
        }
        Statement::If(branches) => {
            return std::iter::once(&branches.if_block)
                .chain(&branches.elseif_blocks)
                .chain(&branches.else_block)
                .flat_map(|branch| branch.statements())
                .find_map(mssql_statement_danger);
        }
        Statement::StartTransaction { statements, .. } => {
            return statements.iter().find_map(mssql_statement_danger);
        }
        Statement::While(loop_) => {
            return loop_
                .while_block
                .statements()
                .iter()
                .find_map(mssql_statement_danger);
        }
        _ => return None,
    };
    selection
        .is_none_or(always_true)
        .then(|| format!("{verb} without WHERE changes every row"))
}

fn always_true(expr: &Expr) -> bool {
    fn integer(expr: &Expr) -> Option<i128> {
        match expr {
            Expr::Nested(inner) => integer(inner),
            Expr::Value(value) => match &value.value {
                Value::Number(number, _) => number.parse().ok(),
                _ => None,
            },
            _ => None,
        }
    }

    match expr {
        Expr::Nested(inner) => always_true(inner),
        Expr::Value(value) => value.value == Value::Boolean(true),
        Expr::BinaryOp { left, op, right } => {
            let (Some(left), Some(right)) = (integer(left), integer(right)) else {
                return false;
            };
            match op {
                BinaryOperator::Eq => left == right,
                BinaryOperator::NotEq => left != right,
                BinaryOperator::Gt => left > right,
                BinaryOperator::GtEq => left >= right,
                BinaryOperator::Lt => left < right,
                BinaryOperator::LtEq => left <= right,
                _ => false,
            }
        }
        _ => false,
    }
}

/// Returns whether `statement` may change data or schema.
///
/// Block writes when a backend cannot enforce a read-only session. Treat
/// unknown commands as writes. Use database credentials without write
/// privileges to enforce read-only access.
pub fn writes(dialect: Dialect, statement: &str) -> bool {
    match dialect {
        Dialect::Redis => !REDIS_READS.contains(&first_word(statement).as_str()),
        Dialect::MongoDb => {
            if first_word(statement) == "use" {
                return false;
            }
            let Some(command) =
                serde_json::from_str::<serde_json::Map<String, serde_json::Value>>(statement).ok()
            else {
                return true;
            };
            // MongoDB dispatches on the FIRST key, not any key in the object.
            // Decode it independently because serde_json's map can sort keys.
            let first = statement.trim_start().strip_prefix('{').and_then(|rest| {
                serde_json::Deserializer::from_str(rest.trim_start())
                    .into_iter::<String>()
                    .next()
                    .and_then(Result::ok)
            });
            let reads = first
                .as_deref()
                .is_some_and(|key| MONGO_READS.contains(&key));
            // Inspect decoded stage keys: JSON unicode escapes must not hide writes.
            let pipeline_writes = command
                .get("pipeline")
                .and_then(serde_json::Value::as_array)
                .is_some_and(|stages| {
                    stages.iter().any(|stage| {
                        stage.as_object().is_some_and(|stage| {
                            stage.contains_key("$out") || stage.contains_key("$merge")
                        })
                    })
                });
            !reads || pipeline_writes
        }
        Dialect::SurrealDb => {
            let words = words(dialect, statement);
            let reads = words.first().is_some_and(|(first, _)| {
                matches!(
                    first.as_str(),
                    "select" | "info" | "show" | "use" | "return" | "let" | "explain"
                )
            });
            !reads
                || words
                    .iter()
                    .any(|(word, _)| SURREAL_WRITES.contains(&word.as_str()))
        }
        Dialect::MsSql => {
            let tokens = words(dialect, statement);
            !tokens
                .first()
                .is_some_and(|(word, _)| matches!(word.as_str(), "select" | "with"))
                || tokens.iter().any(|(word, _)| {
                    SQL_WRITES.contains(&word.as_str())
                        || matches!(
                            word.as_str(),
                            "into"
                                | "exec"
                                | "execute"
                                | "set"
                                | "use"
                                | "dbcc"
                                | "backup"
                                | "restore"
                                | "bulk"
                                | "reconfigure"
                        )
                })
        }
        _ => {
            let words = words(dialect, statement);
            let reads = words.first().is_some_and(|(first, _)| {
                matches!(
                    first.as_str(),
                    "select"
                        | "with"
                        | "explain"
                        | "show"
                        | "table"
                        | "values"
                        | "describe"
                        | "desc"
                )
            });
            // `EXPLAIN ANALYZE` runs what it explains, and a CTE can delete.
            !reads
                || words
                    .iter()
                    .any(|(word, _)| SQL_WRITES.contains(&word.as_str()))
        }
    }
}

/// Whether a top-level `WHERE` clause limits which rows the statement affects.
fn narrows(words: &[(String, usize)]) -> bool {
    let Some(at) = words
        .iter()
        .position(|(word, depth)| *depth == 0 && word == "where")
    else {
        return false;
    };
    !words[at + 1..]
        .iter()
        .take_while(|(word, _)| !matches!(word.as_str(), "order" | "limit" | "returning"))
        .all(|(word, _)| word == "true" || word.chars().all(|c| c.is_ascii_digit()))
}

/// What a SurrealQL statement destroys: a `REMOVE`, or a whole table's records changed.
fn surreal_danger(statement: &str) -> Option<String> {
    let words = words(Dialect::SurrealDb, statement);
    let verb = words.iter().position(|(word, depth)| {
        *depth == 0 && matches!(word.as_str(), "delete" | "update" | "upsert" | "remove")
    })?;
    let first = words[verb].0.as_str();
    if first == "remove" {
        return Some("REMOVE cannot be undone".to_owned());
    }
    if narrows(&words[verb..]) {
        return None;
    }
    // `DELETE person:1` names one record, where `DELETE person` names every one.
    let target = statement
        .split_whitespace()
        .skip_while(|word| !word.eq_ignore_ascii_case(first))
        .skip(1)
        .find(|word| !word.eq_ignore_ascii_case("only") && !word.eq_ignore_ascii_case("from"))?;
    if target.contains(':') {
        return None;
    }
    Some(format!(
        "{} without WHERE changes every record",
        first.to_uppercase()
    ))
}

/// What a MongoDB command destroys: a drop, or a delete or multiple update with an empty filter.
fn mongo_danger(statement: &str) -> Option<String> {
    use serde_json::Value;

    let command = serde_json::from_str::<serde_json::Map<String, Value>>(statement).ok()?;
    if let Some(key) = command
        .keys()
        .find(|key| matches!(key.as_str(), "drop" | "dropDatabase" | "dropIndexes"))
    {
        return Some(format!("{key} removes everything it names"));
    }
    let unfiltered = |list: &str, every: fn(&Value) -> bool| {
        command
            .get(list)
            .and_then(Value::as_array)
            .is_some_and(|items| {
                items.iter().any(|item| {
                    item.get("q")
                        .and_then(Value::as_object)
                        .is_none_or(serde_json::Map::is_empty)
                        && every(item)
                })
            })
    };
    if unfiltered("deletes", |item| {
        item.get("limit").and_then(Value::as_i64) != Some(1)
    }) {
        return Some("a delete with an empty filter removes every document".to_owned());
    }
    if unfiltered("updates", |item| {
        item.get("multi").and_then(Value::as_bool) == Some(true)
    }) {
        return Some("an update with an empty filter changes every document".to_owned());
    }
    None
}

/// Lowercase words outside quotes and comments, with their parenthesis depth.
///
/// Use these tokens for statement checks and query classification. This
/// tokenizer does not validate syntax or preserve punctuation or positions.
pub fn words(dialect: Dialect, statement: &str) -> Vec<(String, usize)> {
    scan_words(dialect, statement, false)
}

fn scan_words(dialect: Dialect, statement: &str, keep_semicolons: bool) -> Vec<(String, usize)> {
    let mut words = Vec::new();
    let mut word = String::new();
    let mut depth = 0usize;
    let mut chars = statement.chars().peekable();

    while let Some(character) = chars.next() {
        if character.is_alphanumeric() || character == '_' {
            word.extend(character.to_lowercase());
            continue;
        }
        if !word.is_empty() {
            words.push((std::mem::take(&mut word), depth));
        }
        match character {
            '(' => depth += 1,
            ')' => depth = depth.saturating_sub(1),
            ';' if keep_semicolons => words.push((";".to_owned(), depth)),
            '[' if dialect == Dialect::MsSql => {
                while let Some(next) = chars.next() {
                    if next == ']' {
                        if chars.peek() == Some(&']') {
                            chars.next();
                        } else {
                            break;
                        }
                    }
                }
            }
            // A doubled quote ends one run and starts the next, which reads the same.
            '\'' | '"' | '`' => {
                while let Some(next) = chars.next() {
                    // SurrealQL and ClickHouse escape a quote with a backslash.
                    if next == '\\' && matches!(dialect, Dialect::SurrealDb | Dialect::ClickHouse) {
                        chars.next();
                        continue;
                    }
                    if next == character {
                        break;
                    }
                }
            }
            '⟨' if dialect == Dialect::SurrealDb => {
                for next in chars.by_ref() {
                    if next == '⟩' {
                        break;
                    }
                }
            }
            '-' if chars.peek() == Some(&'-') => skip_line(&mut chars),
            '#' if matches!(dialect, Dialect::MySql | Dialect::SurrealDb) => skip_line(&mut chars),
            '/' if dialect == Dialect::SurrealDb && chars.peek() == Some(&'/') => {
                skip_line(&mut chars);
            }
            '/' if chars.peek() == Some(&'*') => {
                chars.next();
                let mut star = false;
                for next in chars.by_ref() {
                    if star && next == '/' {
                        break;
                    }
                    star = next == '*';
                }
            }
            _ => {}
        }
    }
    if !word.is_empty() {
        words.push((word, depth));
    }
    words
}

fn skip_line(chars: &mut impl Iterator<Item = char>) {
    for next in chars {
        if next == '\n' {
            break;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mongodb_read_checks_use_the_command_key_and_decoded_stages() {
        for statement in [
            r#"{"delete":"users","find":"users","deletes":[]}"#,
            r#"{"aggregate":"users","pipeline":[{"\u0024out":"copy"}]}"#,
            r#"{"aggregate":"users","pipeline":[{"$\u006derge":"copy"}]}"#,
        ] {
            assert!(writes(Dialect::MongoDb, statement), "{statement}");
        }
        assert!(!writes(
            Dialect::MongoDb,
            r#"{"find":"users","filter":{"note":"$out"}}"#
        ));
    }

    #[test]
    fn mssql_checks_every_statement_in_a_batch() {
        let dialect = Dialect::MsSql;
        assert!(!writes(
            dialect,
            "SELECT [drop], N'EXEC delete' FROM [odd]]name]"
        ));
        assert!(writes(dialect, "SELECT * INTO new_table FROM old_table"));
        assert!(writes(dialect, "SELECT 1; EXEC sp_test"));
        assert!(writes(dialect, "SELECT 1; DELETE FROM t"));
        assert!(danger(dialect, "SELECT 1; DELETE FROM t").is_some());
        assert!(danger(dialect, "SELECT 1; DROP TABLE t").is_some());
        assert!(danger(dialect, "SELECT 1; TRUNCATE TABLE t").is_some());
        assert!(danger(dialect, "DELETE FROM t; SELECT 1 WHERE 1=2").is_some());
        assert!(danger(dialect, "UPDATE t SET n=2 WHERE id=1").is_none());
        assert!(danger(dialect, "SELECT 1\nDELETE FROM t").is_some());
        assert!(danger(dialect, "IF 1=1 BEGIN DELETE FROM t; END").is_some());
        assert!(danger(dialect, "BEGIN DELETE FROM t; END").is_some());
        assert!(danger(dialect, "ALTER TABLE t DROP COLUMN n").is_some());
    }

    #[test]
    fn mssql_distinguishes_foreign_key_actions_from_row_changes() {
        let dialect = Dialect::MsSql;
        let create =
            "CREATE TABLE c (id int REFERENCES p(id) ON DELETE CASCADE ON UPDATE NO ACTION)";
        let alter =
            "ALTER TABLE c ADD CONSTRAINT fk FOREIGN KEY (id) REFERENCES p(id) ON DELETE SET NULL";
        assert!(danger(dialect, create).is_none());
        assert!(danger(dialect, alter).is_none());
        assert!(danger(dialect, &format!("{create}; DELETE FROM c WHERE id = 1")).is_none());
        assert!(danger(dialect, &format!("{create}; DELETE FROM c")).is_some());

        let try_catch =
            |sql: &str| format!("BEGIN TRY {sql}; END TRY BEGIN CATCH THROW; END CATCH");
        assert!(danger(dialect, &try_catch(create)).is_none());
        assert!(danger(dialect, &try_catch(&format!("{create}; DELETE FROM c"))).is_some());
        assert!(
            danger(
                dialect,
                &try_catch("DECLARE @on int = 1; PRINT @on\nDELETE no")
            )
            .is_some()
        );
    }

    #[test]
    fn mssql_checks_the_where_of_the_statement_that_changes_rows() {
        let dialect = Dialect::MsSql;
        for sql in [
            "DELETE FROM t WHERE 1 = 0",
            "UPDATE t SET n = 2 WHERE id IN (SELECT id FROM u)",
            "WITH c AS (SELECT id FROM t) DELETE FROM c WHERE id = 1",
        ] {
            assert!(danger(dialect, sql).is_none(), "{sql}");
        }
        for sql in [
            "DELETE FROM t WHERE (1 = 1)",
            "UPDATE t SET n = 2",
            "UPDATE t SET n = (SELECT MAX(n) FROM u WHERE id = 1)",
            "WITH c AS (SELECT id FROM t WHERE id = 1) DELETE FROM c",
            "MERGE t USING u ON t.id = u.id WHEN NOT MATCHED BY SOURCE THEN DELETE;",
        ] {
            assert!(danger(dialect, sql).is_some(), "{sql}");
        }
    }

    #[test]
    fn a_whole_table_change_or_a_drop_is_dangerous() {
        let pg = Dialect::Postgres;
        assert!(danger(pg, "delete from t").is_some());
        assert!(danger(pg, "DELETE FROM t WHERE id = 1").is_none());
        assert!(danger(pg, "update t set a = (select b from u where u.id = 1)").is_some());
        assert!(danger(pg, "update t set note = 'no where' where id = 2").is_none());
        assert!(danger(pg, "-- clean up\ndrop table t").is_some());
        assert!(danger(pg, "truncate t").is_some());
        assert!(danger(pg, "select * from t").is_none());
        assert!(danger(Dialect::Redis, "FLUSHALL").is_some());
        assert!(danger(Dialect::MongoDb, r#"{"drop": "users"}"#).is_some());
        assert!(danger(Dialect::MongoDb, r#"{"find": "drop"}"#).is_none());

        let surreal = Dialect::SurrealDb;
        assert!(danger(surreal, "DELETE person").is_some());
        assert!(danger(surreal, "UPDATE person SET a = 1").is_some());
        assert!(danger(surreal, "REMOVE TABLE person").is_some());
        assert!(danger(surreal, "DELETE person:alice").is_none());
        assert!(danger(surreal, "UPDATE ONLY person:1 SET a = 1").is_none());
        assert!(danger(surreal, "DELETE person WHERE age < 3").is_none());
        assert!(danger(surreal, "SELECT * FROM person").is_none());
    }

    #[test]
    fn a_hidden_or_always_true_whole_table_change_is_dangerous() {
        let pg = Dialect::Postgres;
        assert!(danger(pg, "with old as (select 1) delete from t").is_some());
        assert!(danger(pg, "delete from t where 1 = 1").is_some());
        assert!(danger(pg, "update t set a = 1 where true returning *").is_some());
        assert!(
            danger(
                pg,
                "with x as (delete from t where id = 1 returning *) select * from x"
            )
            .is_none()
        );
        assert!(danger(pg, "insert into t select * from u").is_none());
        assert!(danger(pg, "alter table t drop column a").is_none());

        assert!(danger(Dialect::Redis, "DEL a b").is_some());
        assert!(danger(Dialect::Redis, "DEL a").is_none());

        let mongo = Dialect::MongoDb;
        assert!(
            danger(
                mongo,
                r#"{"delete": "u", "deletes": [{"q": {}, "limit": 0}]}"#
            )
            .is_some()
        );
        assert!(danger(mongo, r#"{"delete": "u", "deletes": [{"q": {"_id": 1}}]}"#).is_none());
        assert!(
            danger(
                mongo,
                r#"{"delete": "u", "deletes": [{"q": {}, "limit": 1}]}"#
            )
            .is_none()
        );
        assert!(
            danger(
                mongo,
                r#"{"update": "u", "updates": [{"q": {}, "u": {"$set": {"a": 1}}, "multi": true}]}"#
            )
            .is_some()
        );
        assert!(danger(mongo, r#"{"dropIndexes": "u", "index": "*"}"#).is_some());
    }

    #[test]
    fn only_reads_pass_a_read_only_connection() {
        let pg = Dialect::Postgres;
        for sql in [
            "select * from t",
            "with x as (select 1) select * from x",
            "explain select 1",
            "select 'drop table t'",
            "/* delete */ select 1",
        ] {
            assert!(!writes(pg, sql), "{sql}");
        }
        for sql in [
            "insert into t values (1)",
            "explain analyze delete from t",
            "with gone as (delete from t returning *) select * from gone",
            "pragma journal_mode = wal",
        ] {
            assert!(writes(pg, sql), "{sql}");
        }

        assert!(!writes(Dialect::Redis, "HGETALL user:1"));
        assert!(writes(Dialect::Redis, "SET a 1"));
        assert!(!writes(Dialect::MongoDb, "use shop"));
        assert!(!writes(
            Dialect::MongoDb,
            r#"{"find": "users", "filter": {}}"#
        ));
        assert!(writes(
            Dialect::MongoDb,
            r#"{"aggregate": "users", "pipeline": [{"$out": "copy"}]}"#
        ));
        assert!(writes(
            Dialect::MongoDb,
            r#"{"delete": "users", "deletes": []}"#
        ));

        let surreal = Dialect::SurrealDb;
        for sql in [
            "SELECT * FROM person",
            "INFO FOR DB",
            "USE DB other",
            "SELECT * FROM person WHERE note = 'it\\'s DELETE'",
            "SELECT * FROM ⟨delete⟩",
        ] {
            assert!(!writes(surreal, sql), "{sql}");
        }
        for sql in [
            "CREATE person",
            "LET $x = (DELETE person:1)",
            "SELECT fn::cleanup() FROM ONLY 1",
            "RELATE person:1->knows->person:2",
            "BEGIN TRANSACTION; SELECT * FROM a; COMMIT TRANSACTION",
        ] {
            assert!(writes(surreal, sql), "{sql}");
        }

        let clickhouse = Dialect::ClickHouse;
        for sql in [
            "SELECT 'it\\'s DELETE'",
            "SELECT \"a\\\" DROP TABLE users\"",
            "SELECT `a\\` TRUNCATE TABLE users`",
        ] {
            assert!(!writes(clickhouse, sql), "{sql}");
        }
    }
}
