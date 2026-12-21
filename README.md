# rattle-store

A durable, typed record store for [Rattle](https://github.com/anthropics/rattle),
built on [rattle-journal](https://github.com/papaonlegs/rattle-journal): tables
of records under a primary key, secondary indexes, atomic batches that span
tables, recovery on open, and checkpointing.

It is a record store and not a SQL engine, and it deliberately has no query
language. You ask for a record by key, for the records whose indexed field has a
value, or for a range of keys, and you compose anything else in your own code.

> **Status: experimental.** The pure half is proved total and panic-free. The IO
> half follows rattle-journal's recipe and is tested against simulated crashes.
> Neither is a crash-consistency theorem, and neither has had outside review.

## Use

```starlark
bazel_dep(name = "rattle_store", version = "0.1.0")
```

```rattle
use rattle_store::{Batch, IndexDef, Kind, Store, TableDef, Value, column, key1, text};

const ROUNDS: usize = 0; // tables are named by position in the schema
const POSTS: usize = 1;

let schema = vec![
    // id INT PRIMARY KEY, title TEXT, phase TEXT, with an index on phase
    TableDef {
        columns: vec![column(Kind::Int, false), column(Kind::Text, false), column(Kind::Text, false)],
        key: vec![0],
        indexes: vec![IndexDef { column: 2, unique: false }],
    },
    // id INT PRIMARY KEY, round_id INT, body TEXT, with an index on round_id
    TableDef {
        columns: vec![column(Kind::Int, false), column(Kind::Int, false), column(Kind::Text, false)],
        key: vec![0],
        indexes: vec![IndexDef { column: 1, unique: false }],
    },
];

let (mut store, report) = Store::open("/var/lib/app/store", schema)?;
// report.torn_bytes > 0 means a crash cut the last write short and it was dropped.

// Writes go in batches: every op lands, or none does, across tables.
let id = store.state().next_id(ROUNDS)?.unwrap();
let mut b = Batch::new();
b.insert(ROUNDS, vec![Value::Int(id), text("title"), text("takes")]);
b.insert(POSTS, vec![Value::Int(1), Value::Int(id), text("first post")]);
store.commit(&b)?;            // durable (fsync'd) when this returns

// Reads.
let round = store.state().get(ROUNDS, key1(&Value::Int(id)).as_slice())?;
let posts = store.state().lookup(POSTS, 1, &Value::Int(id))?;   // via the index, in key order
let open = store.state().lookup(ROUNDS, 2, &text("takes"))?;
let newest = store.state().scan_back(ROUNDS, 5)?;                 // ORDER BY id DESC LIMIT 5

// Snapshot and empty the log, when it has grown.
if store.log_bytes() > 64 << 20 { store.checkpoint()?; }
```

A store is a directory holding `store.log` (the journal), `store.snap` (the
last checkpoint), `store.snap.new` (scratch for replacing it) and `store.lock`.

## API

```rattle
// Schema and values
pub enum Value { Null, Int(i64), Real(u64 /* f64 bits */), Text(Vec<u8>), Bytes(Vec<u8>) }
pub enum Kind { Int, Real, Text, Bytes }
pub struct Column { kind: Kind, nullable: bool }
pub struct IndexDef { column: usize, unique: bool }
pub struct TableDef { columns: Vec<Column>, key: Vec<usize>, indexes: Vec<IndexDef> }
pub struct Row { key: Vec<u8>, fields: Vec<Value> }
pub fn column(kind: Kind, nullable: bool) -> Column
pub fn real(x: f64) -> Value
pub fn text(s: &str) -> Value

// Keys: order-preserving bytes, so a composite key sorts part by part
pub fn key(parts: &Vec<Value>) -> Vec<u8>
pub fn key1(v: &Value) -> Vec<u8>

// Writes
pub enum Op { Insert(usize, Vec<Value>), Put(usize, Vec<Value>), Update(usize, Vec<Value>), Delete(usize, Vec<u8>) }
pub struct Batch { ops: Vec<Op> }    // Batch::new(), .insert(..), .put(..), .update(..), .delete(..)

// The IO shell, #[unconfined]
impl Store {
    pub fn open(dir: &str, schema: Vec<TableDef>) -> Result<(Store, OpenReport), StoreError>
    pub fn commit(&mut self, batch: &Batch) -> Result<(), StoreError>
    pub fn checkpoint(&mut self) -> Result<(), StoreError>
    pub fn state(&self) -> &State
    pub fn log_bytes(&self) -> usize
}
pub struct OpenReport { snapshot_rows: usize, batches: usize, torn_bytes: usize }

// Reads, #[total]
impl State {
    pub fn get(&self, table: usize, key: &[u8]) -> Result<Option<Vec<Value>>, StoreError>
    pub fn contains(&self, table: usize, key: &[u8]) -> Result<bool, StoreError>
    pub fn count(&self, table: usize) -> Result<usize, StoreError>
    pub fn scan(&self, table: usize, from: &[u8], limit: usize) -> Result<Vec<Row>, StoreError>
    pub fn scan_back(&self, table: usize, limit: usize) -> Result<Vec<Row>, StoreError>
    pub fn lookup(&self, table: usize, column: usize, value: &Value) -> Result<Vec<Row>, StoreError>
    pub fn next_id(&self, table: usize) -> Result<Option<i64>, StoreError>
}

pub enum StoreError {
    NoSuchTable, NoSuchIndex, WrongArity, WrongType, NullNotAllowed,
    DuplicateKey, MissingKey, UniqueViolation, TooLarge, BadSchema,
    SchemaMismatch, Corrupt, Undecodable, Io(io::ErrorKind), Poisoned, Locked,
}
```

The pure core is public too, for tools and for anyone who wants different IO:
`check_schema`, `check_record`, `record_key`, `apply_batch`, `revert`, `replay`,
`encode_effects`, `decode_effects`, `snapshot_records`, `load_snapshot`,
`decide` and `recover_state`, all `#[total]`.

| Op | Key present | Key absent |
|---|---|---|
| `Insert` | `DuplicateKey` | adds |
| `Put` | replaces | adds |
| `Update` | replaces | `MissingKey` |
| `Delete` | removes | `MissingKey` |

Every record is checked against its table on every write: arity, each value's
kind, `Null` only where the column allows it, and each unique index.

## Decisions worth knowing about

**A batch is one journal record.** rattle-journal's `append_all` frames each
payload separately, and its reader keeps every whole record before a torn one,
so a batch spread across several records survives a crash *half-applied*. This
crate encodes a whole batch as one payload under one CRC, which makes it all or
nothing. The test suite cuts a four-op, three-table batch at every byte and
checks that none of it survives. With one record per op (the obvious design) that
test fails, and was seen to fail.

**The log holds effects, not ops.** `Insert` and `Update` are checked against
live state at commit, but what reaches the log is the result: "this key now holds
this record" or "this key is gone". Those are idempotent, and that is what makes
checkpoint safe. `checkpoint` writes the snapshot first and empties the log
second, so a crash between the two leaves a snapshot plus a log it already
contains. Replaying `Insert`s over it would fail with `DuplicateKey`; replaying
effects changes nothing. There is a test for exactly that window.

**A refused batch leaves nothing behind.** Ops are applied in order against live
state, so a later op sees an earlier one (insert then update works, and so does
freeing a unique value and taking it in the same batch). Each op records what it
overwrote. If any op is refused, those records are played back in reverse,
indexes and id sequences included, and nothing is written to disk. If the write
itself fails, the batch is reverted in memory and the log is cut back to the last
whole record. If that cut also fails, the store is `Poisoned` and must be
reopened. Otherwise the next append would land behind a partial frame and be
silently invisible forever, the trap rattle-journal's README describes.

**Torn, corrupt and undecodable are three different answers.** A torn tail is
the expected state after a power cut, so `open` cuts it off and reports
`torn_bytes`. A complete record whose checksum fails is `Corrupt`. A
checksum-valid record that doesn't parse is `Undecodable`. Both make `open`
refuse and leave every file exactly as found, because neither is a crash state
and discarding what follows would destroy the evidence. The judgement lives in
one total function, `decide`.

**Keys are order-preserving bytes.** Each value is a tag byte and then an
encoding in which bytewise order matches value order: integers offset by 2^63
so that negatives sort first, floats by the usual sign trick, and strings with
`0x00` escaped and a `0x00 0x00` terminator so no key is a prefix of another.
Composite keys are concatenations and sort part by part, which is how
`UNIQUE(round_id, agent, kind)` becomes a primary key.

**`lookup` refuses an unindexed column** with `NoSuchIndex` instead of quietly
scanning, so a missing index shows up in a test rather than as a slow query in
production.

**Ids are never reused.** `next_id` returns one past the largest integer key
the table has *ever* held, and the snapshot persists that high-water mark. This
is SQLite's `AUTOINCREMENT`, not its rowid.

**`open` does not wait for the lock.** rattle-journal's `lock_exclusive` blocks,
which for an `open` call means hanging forever behind another process. This
crate uses `try_lock` and returns `Locked`.

**The schema is not stored as data, but it is checked.** The application passes
its schema to `open`, as with `CREATE TABLE IF NOT EXISTS`. Each snapshot
carries an encoding of the schema it was written under, and opening it under a
different one is `SchemaMismatch`. Logged records are re-checked against the
schema on replay, and their keys are recomputed and compared. There is no
migration: change the schema by reading everything out and writing a new store.

## What is proven, and what is only tested

**Proven** (`#![total(derives)]`, with `#[total]` on every function of the pure
core): value and key encoding, batch and snapshot encoding and decoding, schema
and record checking, primary-key and uniqueness checks, index maintenance,
binary search, batch application and rollback, log replay, snapshot loading,
and the recovery decision. Each of these terminates and cannot panic, overflow,
index out of bounds or make an unchecked cast, on any input. That matters most
for the decoders, which read bytes a crash or a failing disk may have mangled:
a damaged length cannot index past the buffer or request a huge allocation,
because every length is checked against the bytes that remain before anything
is read or allocated. The proof needs nothing beyond loop invariants and
measures (`proofs/Invariants.antt`) and the stock `auto` tactic, with no axioms.

**Not proven: functional correctness.** The proofs say these functions are safe
and terminate. They do *not* say that `lookup` returns the right rows, that
`decode_effects` inverts `encode_effects`, or that `revert` restores the prior
state. The tests check those things. They are not theorems.

**Not proven, and not provable here: the IO half.** `Store::open`, `commit` and
`checkpoint` are `#[unconfined]` and `#[partial]`, because Rattle's `#[total]`
excludes IO (a syscall may block). Their crash safety rests on the kernel
honouring `fsync` and directory `fsync`, and on rattle-journal's recipe. A few
guards in the pure core are run-time clamps rather than proved facts (for
example, a search result reused as an insert position is bounds-checked again).
They cost a comparison and keep the proofs to bounds and measures.

**Tested:** 63 cases, self-checking, non-zero exit on any failure.

```bash
bazel run //tests/cases:cases -- /tmp/rattle-store-test
```

| Group | What it checks |
|---|---|
| Records, keys, types | insert and get; **duplicate primary key** refused with the original untouched and nothing logged; **missing key** on get (`None`), update and delete; put as upsert; wrong type, wrong arity, `Null` in a non-null column, unknown table; lookup on an unindexed column; composite keys, their uniqueness, and key order with negatives first |
| Secondary indexes | lookup returns every match in key order; updates move entries and deletes remove them; unique columns admit many `Null`s, refuse a duplicate, allow rewriting a record's own value, and allow taking a value freed earlier in the same batch |
| Batches | **a batch spanning three tables**; a batch whose last op fails leaves no earlier op visible in any table or index and writes nothing; later ops see earlier ones; `next_id` never goes back |
| **Crash simulation** | **torn tail mid-record**: earlier batches kept, torn one dropped, torn bytes reported, log cut back, and a later write read back rather than lost; **torn tail mid-batch**: a cut at *every byte* of a four-op, three-table batch leaves none of it; **corruption told apart from a torn tail**: a flipped bit is `Corrupt`, `open` refuses, and the log is left byte-for-byte; a checksum-valid record that isn't a batch is `Undecodable` |
| Recovery and checkpoints | **index rebuilt after recovery**, moves and deletes included; **checkpoint, then recover** (snapshot plus later log, high-water id, indexes rebuilt from the snapshot); the crash window between snapshot and truncate replays harmlessly; a snapshot missing its end is refused; a different schema is `SchemaMismatch`; a schema with no key is `BadSchema` |
| One writer | a second `open` of a held directory is `Locked`, and succeeds once the first store is dropped |

The suite was checked against planted bugs: no rollback, corruption treated as a
torn tail, no index rebuild after loading a snapshot, and one journal record per
op. Each made specific cases fail (9 of 63 together) with a non-zero exit.

## Limits

- Tables and indexes are sorted vectors in memory. Reads are a binary search,
  and a write shifts the vector (a `memmove`). That is fine for tens of
  thousands of records per table, and is the thing to replace before it holds
  millions. Every record lives in memory; the files exist for durability, not
  paging.
- An encoded batch must fit in one journal record, 16 MiB (`TooLarge` otherwise).
- One process at a time (`store.lock`). Within a process, `commit` takes
  `&mut self`, so writes are serialised by the borrow checker.
- No migration, no query planner, no joins, by design.

## Building

The module depends on `rattle` and on `rattle_journal` from the Rattle
registry. Point `rattle` at a bootstrapped Rattle checkout, for example with
`--override_module=rattle=/path/to/rattle/rattle` or a `local_path_override` in
your root module, and include the registry:

```
common --registry=https://rattle-registry-261221.web.app
common --registry=https://bcr.bazel.build
```

## Licence

MIT.
