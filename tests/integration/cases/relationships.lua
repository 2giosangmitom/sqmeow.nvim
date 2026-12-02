-- Catalog discovery with structured names and three distinct foreign keys, one of them a
-- self-reference, read back through `structure` and `relationships`.

local db = require('tests.integration.helpers')
local eq = require('tests.integration.cases.assert').eq

local PARENT = 'rel.parent'
local CHILD = 'rel.child'

local function relationship_fixture(schema, quote)
  local parent = quote(schema) .. '.' .. quote(PARENT)
  local child = quote(schema) .. '.' .. quote(CHILD)
  db.query('drop table ' .. child)
  db.query('drop table ' .. parent)
  local a, b, c, d, e, f, p, q =
    unpack(vim.tbl_map(quote, { 'a', 'b', 'c', 'd', 'e', 'f', 'p', 'q' }))
  local self = quote('rel.self')
  local first = quote('rel.first')
  local second = quote('rel.second')
  local primary_key = b .. ', ' .. a
  db.run(([[
    create table %s (
      %s integer, %s integer, %s integer, %s integer,
      primary key (%s),
      constraint %s foreign key (%s, %s) references %s (%s)
    )
  ]]):format(parent, a, b, p, q, primary_key, self, p, q, parent, primary_key))
  db.run(
    ([[
    create table %s (
      %s integer, %s integer, %s integer, %s integer,
      constraint %s foreign key (%s, %s) references %s (%s),
      constraint %s foreign key (%s, %s) references %s (%s)
    )
  ]]):format(
      child,
      c,
      d,
      e,
      f,
      first,
      d,
      c,
      parent,
      primary_key,
      second,
      e,
      f,
      parent,
      primary_key
    )
  )

  local structure = db.structure(schema, PARENT)
  eq(structure.error, nil, structure.error)
  local has_primary_key = vim.iter(structure.columns):any(function(column)
    return column.primary_key
  end)
  assert(has_primary_key, 'the parent should have a primary key')

  local outgoing = db.relationships(schema, CHILD)
  eq(outgoing.error, nil, outgoing.error)
  local keys = outgoing.relationships
  eq(#keys, 2)
  assert(keys[1].name ~= keys[2].name, 'the two foreign keys have distinct names')
  for _, key in ipairs(keys) do
    eq(key.source_schema, schema)
    eq(key.source_relation, CHILD)
    eq(key.target_schema, schema)
    eq(key.target_relation, PARENT)
  end
  local named = vim.iter(keys):find(function(key)
    return key.name == 'rel.first'
  end)
  assert(named, vim.inspect(keys))
  eq(named.columns, { 'd', 'c' })
  eq(named.referenced, { 'b', 'a' })

  local incoming = db.relationships(schema, PARENT).relationships
  eq(#incoming, 3)
  for _, key in ipairs(keys) do
    assert(
      vim.iter(incoming):any(function(other)
        return vim.deep_equal(other, key)
      end),
      key.name
    )
  end
  local self_keys = vim.tbl_filter(function(key)
    return key.source_relation == PARENT
  end, incoming)
  eq(#self_keys, 1)
  eq(self_keys[1].columns, { 'p', 'q' })
  eq(self_keys[1].referenced, { 'b', 'a' })

  db.run('drop table ' .. child)
  db.run('drop table ' .. parent)
end

--- Double-quoted identifiers, as standard SQL writes them.
local function double_quote(name)
  return '"' .. (name:gsub('"', '""')) .. '"'
end
--- Backtick identifiers, as MySQL writes them.
local function backtick(name)
  return '`' .. (name:gsub('`', '``')) .. '`'
end
--- Bracketed identifiers, as T-SQL writes them.
local function bracket(name)
  return '[' .. (name:gsub(']', ']]')) .. ']'
end

local function relationships(T, opts)
  local schema = opts.schema
  local quote = opts.quote

  T['relationships preserve catalog endpoints'] = function()
    local named = schema or db.default_schema()
    assert(named, 'the connection should have a default schema')
    relationship_fixture(named, quote)
  end
end

return {
  double_quote = double_quote,
  backtick = backtick,
  bracket = bracket,
  add = relationships,
}
