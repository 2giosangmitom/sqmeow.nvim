//! Defines nodes rendered by the schema drawer.

use crate::types::{ForeignKey, KeyKind, TypeClass};

/// Relation kind reported by the database.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RelationKind {
    Table,
    View,
    MaterializedView,
    Sequence,
    /// Another relation kind, such as a foreign table.
    Other,
    /// A Redis key, by the type of value it holds.
    Key(KeyType),
}

impl RelationKind {
    /// The name the editor uses for this kind.
    pub fn name(self) -> &'static str {
        match self {
            Self::Table => "table",
            Self::View => "view",
            Self::MaterializedView => "materialized view",
            Self::Sequence => "sequence",
            Self::Other => "relation",
            Self::Key(_) => "key",
        }
    }
}

/// What a Redis key holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyType {
    String,
    Hash,
    List,
    Set,
    SortedSet,
    Stream,
    /// A JSON document, which Redis 8 and Dragonfly both have built in.
    Json,
}

impl KeyType {
    /// Every type, in the order the drawer lists their groups.
    pub const ALL: [Self; 7] = [
        Self::String,
        Self::Hash,
        Self::List,
        Self::Set,
        Self::SortedSet,
        Self::Stream,
        Self::Json,
    ];

    /// Decode a Redis `TYPE` reply.
    pub fn from_redis(name: &str) -> Option<Self> {
        match name {
            "string" => Some(Self::String),
            "hash" => Some(Self::Hash),
            "list" => Some(Self::List),
            "set" => Some(Self::Set),
            "zset" => Some(Self::SortedSet),
            "stream" => Some(Self::Stream),
            // The name the RedisJSON module gave it, which Redis 8 and Dragonfly both kept.
            "ReJSON-RL" => Some(Self::Json),
            _ => None,
        }
    }

    /// The drawer group's key, which the plugin matches on, and the label it draws.
    pub fn group(self) -> (&'static str, &'static str) {
        match self {
            Self::String => ("strings", "Strings"),
            Self::Hash => ("hashes", "Hashes"),
            Self::List => ("lists", "Lists"),
            Self::Set => ("sets", "Sets"),
            Self::SortedSet => ("sorted_sets", "Sorted sets"),
            Self::Stream => ("streams", "Streams"),
            Self::Json => ("json", "JSON"),
        }
    }
}

/// What kind of routine a schema holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RoutineKind {
    Function,
    Procedure,
    /// A packaged unit: Oracle packages, holding procedures and functions.
    Package,
}

impl RoutineKind {
    /// The name the editor uses for this kind.
    pub fn name(self) -> &'static str {
        match self {
            Self::Function => "function",
            Self::Procedure => "procedure",
            Self::Package => "package",
        }
    }
}

/// A stored function or procedure.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RoutineNode {
    pub name: String,
    pub kind: RoutineKind,
}

/// A schema, or for MySQL a database.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SchemaNode {
    pub name: String,
    /// Whether unqualified names resolve to this schema.
    pub is_default: bool,
}

/// A table or a view.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RelationNode {
    pub name: String,
    pub kind: RelationKind,
}

/// One column of a relation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ColumnNode {
    pub name: String,
    /// The database's own type name, as written in the schema.
    pub type_name: String,
    pub nullable: bool,
    pub primary_key: bool,
    /// Whether the adapter knows the column is an identity or computed column.
    pub generated: bool,
    /// Referenced column, if this column is a foreign key.
    pub foreign_key: Option<ForeignKey>,
    /// The default as the schema writes it.
    pub default: Option<String>,
}

/// A role or user a server knows, with what it is allowed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RoleNode {
    pub name: String,
    pub attributes: Vec<String>,
}

/// A foreign key: `columns` hold values of `referenced` in `target`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ForeignKeyNode {
    pub name: String,
    pub columns: Vec<String>,
    /// Referenced table's display name, as qualified by the catalog.
    pub target: String,
    /// Referenced table's schema and name from the catalog, separate from
    /// `target`. Empty when the adapter cannot determine them.
    pub target_schema: String,
    pub target_relation: String,
    pub referenced: Vec<String>,
}

/// One foreign-key constraint, with structured endpoints and ordered column pairs.
/// Returned once even when both endpoints are the selected table.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RelationshipNode {
    pub name: String,
    pub source_schema: String,
    pub source_relation: String,
    pub columns: Vec<String>,
    pub target_schema: String,
    pub target_relation: String,
    pub referenced: Vec<String>,
}

/// What the structure view shows of a relation besides its columns and indexes.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Details {
    /// Facts about it, such as its comment or a Redis key's TTL.
    pub properties: Vec<(String, String)>,
    /// Comments on its columns, by column name.
    pub column_comments: Vec<(String, String)>,
    pub foreign_keys: Vec<ForeignKeyNode>,
    /// Check constraints, each a name and its expression.
    pub checks: Vec<(String, String)>,
    /// Triggers, each a name and what fires it.
    pub triggers: Vec<(String, String)>,
    /// The statement that creates it, or a MongoDB collection's validator.
    pub definition: Option<String>,
}

/// An index or a unique constraint on a table.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct IndexNode {
    pub name: String,
    /// Its columns in order, or the expressions it is on.
    pub columns: Vec<String>,
    pub unique: bool,
    pub primary: bool,
    /// Whether an index predicate limits which rows it covers.
    pub partial: bool,
    /// The collation each key column compares with, in column order; empty when unknown.
    pub collations: Vec<String>,
}

impl ColumnNode {
    /// Column type class, used to choose the drawer icon.
    pub fn class(&self) -> TypeClass {
        TypeClass::from_type_name(&self.type_name)
    }

    /// Which key this column is, preferring the primary one.
    pub fn key(&self) -> KeyKind {
        if self.primary_key {
            KeyKind::Primary
        } else if self.foreign_key.is_some() {
            KeyKind::Foreign
        } else {
            KeyKind::None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn column(type_name: &str) -> ColumnNode {
        ColumnNode {
            name: "x".into(),
            type_name: type_name.into(),
            nullable: true,
            primary_key: false,
            generated: false,
            foreign_key: None,
            default: None,
        }
    }

    #[test]
    fn the_primary_key_wins_over_a_foreign_one() {
        // The child half of a composite primary key is often a foreign key as well, and the primary
        // key is the stronger statement about the row.
        let mut both = column("int4");
        assert_eq!(both.key(), KeyKind::None);
        both.primary_key = true;
        both.foreign_key = Some(ForeignKey {
            table: "authors".into(),
            column: "id".into(),
        });
        assert_eq!(both.key(), KeyKind::Primary);

        both.primary_key = false;
        assert_eq!(both.key(), KeyKind::Foreign);
    }

    #[test]
    fn redis_types_are_read_and_grouped() {
        assert_eq!(KeyType::from_redis("zset"), Some(KeyType::SortedSet));
        assert_eq!(KeyType::from_redis("none"), None);
        assert_eq!(KeyType::from_redis("ReJSON-RL"), Some(KeyType::Json));
        assert_eq!(KeyType::from_redis("MBbloom--"), None);

        let mut groups: Vec<&str> = KeyType::ALL.iter().map(|kind| kind.group().0).collect();
        groups.dedup();
        assert_eq!(
            groups.len(),
            KeyType::ALL.len(),
            "each type has a group of its own"
        );
    }
}
