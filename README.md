# rattle-store

A durable, typed record store for [Rattle](https://github.com/anthropics/rattle),
built on [rattle-journal](https://github.com/papaonlegs/rattle-journal): tables
of records under a primary key, secondary indexes, atomic batches that span
tables, recovery on open, checkpointing, and several processes on one store.

It is a record store and not a SQL engine, and it deliberately has no query
language. You ask for a record by key, for the records whose indexed field has a
value, or for a range of keys, and you compose anything else in your own code.

> **Status: experimental.** The pure half is proved total and panic-free. The IO
> half follows rattle-journal's recipe and is tested against simulated crashes.
> Neither is a crash-consistency theorem, and neither has had outside review.

## Use

```starlark
bazel_dep(name = "rattle_store", version = "0.2.2")
```

```rattle
use std::time::Duration;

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

let wait = Duration::from_secs(5);          // how long to wait for the lock
// Once, when the program is installed. `open` never creates, and a second
// `create` is refused.
Store::create("/var/lib/app/store", &schema, wait)?;

let (mut store, report) = Store::open("/var/lib/app/store", &schema, wait)?;
// report.torn_bytes > 0 means a crash cut the last write short.

// Writes go in batches: every op lands, or none does, across tables. `write`
// takes the lock and brings the state up to date, so what you read from the
// writer is still true when you commit.
{
    let mut w = store.write(wait)?;
    let id = w.state().next_id(ROUNDS)?.unwrap();
    let mut b = Batch::new();
    b.insert(ROUNDS, vec![Value::Int(id), text("title"), text("takes")]);
    b.insert(POSTS, vec![Value::Int(1), Value::Int(id), text("first post")]);
    w.commit(&b)?;            // durable (fsync'd) when this returns
    // Snapshot and empty the log, when it has grown.
    if w.log_bytes() > 64 << 20 { w.checkpoint()?; }
}                             // dropping the writer releases the lock

// See what other processes have written since.
store.refresh(wait)?;

// Reads.
let round = store.state().get(ROUNDS, key1(&Value::Int(1)).as_slice())?;
let posts = store.state().lookup(POSTS, 1, &Value::Int(1))?;   // via the index, in key order
let open = store.state().lookup(ROUNDS, 2, &text("takes"))?;
let newest = store.state().scan_back(ROUNDS, 5)?;                 // ORDER BY id DESC LIMIT 5
```

A store is a directory holding `store.snap` (the last snapshot), `store.log`
(the batches since), `store.snap.new` (scratch), and `store.lock` and
`store.gate`. Never delete the last two while anything has the store open.

## Changes in 0.2.2

On Linux those who wait for the store are queued by the kernel. Until now each asked
again in growing pauses, so with many writers some were passed over for seconds. On a
Mac they still ask, but every millisecond: its kernel would hand the lock to a process
that was stopped while it waited, and hold up all others. The format, the calls and
their answers are the same.

An older version may use the same store meanwhile, and nothing is lost. It asks in its
own way and isn't queued, so it may wait some seconds when many others write without a
break: start programs that still run an older version again.

## Changes in 0.2.1

No change to the format or the calls.

- After an fsync of the log has failed, the next `write` on that `Store` writes a
  new snapshot instead of trying the fsync again, because on Linux the second try
  can say "done" although the bytes never reached the disk.
- `create` syncs every folder it makes, not only the last.
- An empty folder name means the working directory. It used to mean the root.

## Changes in 0.2.0

**A store that can't be read is never opened as an empty one.** In 0.1.0,
`open` made a store when there was none, and any failure to open a file counted
as "no file" (rattle-journal's `read_log` did that until 0.3.0). A snapshot
without the right permission, or missing, or behind too many open files, came
back as an empty store: records gone from view, ids handed out again, and the
good snapshot overwritten at the next checkpoint.

- **Who is affected:** every user of 0.1.0.
- **What to do:** move to 0.2.0 as below. If you can't yet, add
  `bazel_dep(name = "rattle_journal", version = "0.3.0")` to your own module.
  0.1.0 builds against it unchanged, and then only a file that is really
  missing still counts as empty.

Also new: several processes can share a store; batches are numbered and each
names the one before it, so one that is missing, repeated, foreign or from a
history that parted is noticed; a damaged length is no longer taken for a torn
tail, which cut off every batch after it; `copy_to`
makes a backup; `open_damaged` shows what comes before any damage.

**Moving from 0.1.0:**

1. Copy the store's directory. 0.1.0 can't read what the upgrade writes.
2. Run `Store::upgrade(dir, &schema, wait)` once. Until then `open` answers
   `OldFormat`.
3. Check the report it returns against what you expect. 0.1.0 wrote no snapshot
   until its first checkpoint, so if one has been lost, the upgrade can't know:
   `snapshot_rows` is 0 and only later records are there.
4. A 0.1.0 store with an empty log and no snapshot is refused by `open` and
   `upgrade`. If it never held a record, delete it and call `create`. If it
   did, its snapshot has been lost: look for a backup.
5. `open` takes `&schema` and a wait, and no longer creates: call `create`.
6. `commit` and `checkpoint` are on the `Writer` that `write` returns.
   `Store::commit(&batch, wait)` does both steps for one batch. To keep others
   out for as long as the program runs, as 0.1.0 did, keep the `Writer`.
7. `torn_bytes` in the report now says what is there; `open` cuts nothing off.

If you use the pure functions: `recover_state` is gone (see `follow`, and
`recover_old` for 0.1.0's files), `replay` borrows its effects and applies all
or none, `snapshot_records` takes a `Stamp`, `load_snapshot` also returns the
version and the stamp, and a log record is now what `encode_batch` makes, with
`encode_effects` inside it.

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
    pub fn create(dir: &str, schema: &Vec<TableDef>, wait: Duration) -> Result<Store, StoreError>
    pub fn open(dir: &str, schema: &Vec<TableDef>, wait: Duration) -> Result<(Store, OpenReport), StoreError>
    pub fn open_damaged(dir: &str, schema: &Vec<TableDef>, wait: Duration) -> Result<(Store, OpenReport), StoreError>
    pub fn upgrade(dir: &str, schema: &Vec<TableDef>, wait: Duration) -> Result<OpenReport, StoreError>
    pub fn state(&self) -> &State
    pub fn refresh(&mut self, wait: Duration) -> Result<Refreshed, StoreError>
    pub fn take_news(&mut self) -> Refreshed
    pub fn write(&mut self, wait: Duration) -> Result<Writer<'_>, StoreError>
    pub fn commit(&mut self, batch: &Batch, wait: Duration) -> Result<(), StoreError>
    pub fn copy_to(&self, dir: &str, wait: Duration) -> Result<(), StoreError>
    pub fn damage(&self) -> Option<StoreError>
    pub fn position(&self) -> Position
    pub fn log_bytes(&self) -> usize
}
impl Writer<'_> {                    // holds the lock until dropped
    pub fn state(&self) -> &State
    pub fn take_news(&mut self) -> Refreshed
    pub fn commit(&mut self, batch: &Batch) -> Result<(), StoreError>
    pub fn checkpoint(&mut self) -> Result<(), StoreError>
    pub fn raise_ids(&mut self, table: usize, to: i64) -> Result<(), StoreError>
    pub fn log_bytes(&self) -> usize
}
pub fn lock_shared(dir: &str, wait: Duration) -> Result<File, StoreError>
pub fn last_writer(dir: &str) -> Option<u32>
pub struct OpenReport { snapshot_rows: usize, batches: usize, torn_bytes: usize }
pub struct Refreshed { effects: Vec<Effect>, reloaded: bool }
pub struct Position { stamp: Stamp, number: u64, link: u32, last: usize, good: usize }
pub struct Stamp { id: [u8; 16], generation: [u8; 16], number: u64, link: u32 }

// Reads, #[total]
impl State {
    pub fn new(schema: &Vec<TableDef>) -> State
    pub fn schema(&self) -> &Vec<TableDef>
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
    NoStore, Exists, OldFormat, WrongStore, Gap, Changed,
}
```

The pure core is public too, for tools and for anyone who wants different IO:
`check_schema`, `encode_schema`, `check_record`, `encode_key_part`, `record_key`, `apply_batch`, `revert`, `replay`,
`encode_effects`, `decode_effects`, `encode_batch`, `decode_batch`,
`history_goes_on`, `old_history_goes_on`, `snapshot_records`, `snapshot_stamp`, `load_snapshot`, `decide`, `follow` and
`recover_old`, all `#[total]`.

| Op | Key present | Key absent |
|---|---|---|
| `Insert` | `DuplicateKey` | adds |
| `Put` | replaces | adds |
| `Update` | replaces | `MissingKey` |
| `Delete` | removes | `MissingKey` |

Every record is checked against its table on every write: arity, each value's
kind, `Null` only where the column allows it, and each unique index.

## Decisions worth knowing about

**A batch is one journal record.** One payload under one CRC, so it is all or
nothing. The test suite cuts a four-op, three-table batch at every byte and
checks that none of it survives.

**Every batch has a number, the store's id, and the checksum of the batch before
it.** The snapshot says which batch it ends with; the log must go on from there,
one by one. A batch that is missing, repeated, from another store or from a copy
whose history went another way is refused (`Gap`, `WrongStore`) instead of
quietly giving a wrong state. What a fresh `open` can't see is whole batches
missing from the *end* of the log. A process that had read them does see it.

**Files put back under a running process are noticed.** Before it trusts its
place in the log, `refresh` reads the last batch it knows again. If that is not
there, or an older snapshot is, the answer is `Changed`: memory stays as it was,
nothing is written, and the process has to open the store again. Before
a `Writer` writes, it checks that the log's length and the snapshot are still
the ones it knows. One case can't be seen: a copy
that was put back and then written to until its *snapshot* is past what the
process had read. That looks like any new snapshot, so stop the programs that
use a store before you put a copy back.

**Creating and opening are different calls.** `create` writes the snapshot and
then an empty log. So a log without a snapshot always means the snapshot was
lost, and neither `open` nor `create` takes it for "no store yet". `open` makes
no store, whatever it finds; at most it adds the two lock files to one.

**The log holds effects, not ops.** `Insert` and `Update` are checked against
live state at commit, but what reaches the log is the result: "this key now holds
this record" or "this key is gone". Those are idempotent, and that is what makes
checkpoint safe. `checkpoint` writes the snapshot first and empties the log
second, so a crash between the two leaves a snapshot plus a log it already
contains. Those batches are recognised by number and skipped. There is a test
for exactly that window.

**A refused batch leaves nothing behind.** Ops are applied in order against live
state, so a later op sees an earlier one (insert then update works, and so does
freeing a unique value and taking it in the same batch). Each op records what it
overwrote. If any op is refused, those records are played back in reverse,
indexes and id sequences included, and nothing is written to disk. If the write
itself fails, the batch is reverted in memory and the log is cut back to the last
whole record. If that cut also fails, the writer is `Poisoned`, and the next
`write` reads the files again. Otherwise the next append would land behind a
partial frame and be silently invisible forever, the trap rattle-journal's
README describes.

**A failed fsync is not forgotten.** On Linux, an fsync that fails and is tried
again can say "done" although the bytes never reached the disk. So after one has
failed on the log, the next `write` on that `Store` writes a new snapshot instead
of trusting the log. A failed append that could be cut off cleanly needs none.
Another process can't know, nor can a `Store` opened afresh, so keep the one you
have and call `write` on it again. If you see an `Io` error from
`write` or `commit`, suspect the disk: `copy_to` a different one.

**Torn, corrupt and undecodable are three different answers.** A torn tail is
the expected state after a power cut: `open` reports it as `torn_bytes`, and
the next `write` cuts it off, once it has made sure that no later batch is in
it. (A length is not covered by the checksum, so damage there makes the rest of
the log look like one torn record.) A complete record whose checksum fails is `Corrupt`. A
checksum-valid record that doesn't parse is `Undecodable`. Both make `open`
refuse and leave every file exactly as found, because neither is normal after a crash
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

**No lock is held between calls.** Readers share the lock for the moment they
read; a writer has it alone. Everyone first passes a second lock, the gate, and
a waiting writer keeps it, so a stream of readers can't shut writers out. On Linux
those who wait for the gate are queued by the kernel, so nobody is passed over
again and again. Each call says how long it will wait and then answers `Locked`; a
thread of it may wait longer, and lets go as soon as it has the gate. At most sixteen
such threads wait in one process; a call beyond that asks every millisecond.
The kernel releases the locks of a process that dies.

**Following is cheap.** `refresh` reads the snapshot's first record, the last
batch already known, and the bytes appended since. Each snapshot gets a random
generation, so a process can tell "more was appended" from "the log was emptied
and started again", and reads everything afresh in the second case. `Refreshed`
says what came in, for a caller that keeps an index of its own. What comes in
during a call that fails, or during `Store::commit`, is kept for the next one.
Over 4 MiB of it is told as `reloaded` instead. A program that never asks can
call `take_news` now and then and drop the result.

**A plain read can be ahead of the disk.** If a process is killed after writing a
batch and before its fsync, others see the batch, but a power cut could still
take it back. `write` syncs the log before it returns if anything new came in,
so nothing is decided on such a batch, as far as fsync tells the truth.

**Damage keeps what came before it.** `open` refuses a damaged log.
`open_damaged` gives everything before the damage, and won't write; `copy_to`
then makes a good store of that. A process
that meets damage while following keeps its state too. Nothing repairs a file
in place, apart from cutting a torn tail.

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
following the log (numbering, identity, skipping), and the recovery decision.
Each of these terminates and cannot panic, overflow,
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

**Not proven, and not provable here: the IO half.** The functions of `Store` and
`Writer` are `#[unconfined]` and `#[partial]`, because Rattle's `#[total]`
excludes IO (a syscall may block). Their crash safety rests on the kernel
honouring `fsync`, directory `fsync` and `flock`, and on rattle-journal's
recipe. Use a local disk: network filesystems may not keep these promises. A few
guards in the pure core are run-time clamps rather than proved facts (for
example, a search result reused as an insert position is bounds-checked again).
They cost a comparison and keep the proofs to bounds and measures.

**Tested:** 132 cases in one process, and 37 checks with several. All
self-checking, non-zero exit on any failure.

```bash
bazel run //tests/cases:cases -- /tmp/rattle-store-test
tests/procs/run.sh bazel-bin/tests/cases/cases [CASES_FROM_0.1.0]
```

Run them as an ordinary user. Root may read any file, so the permission cases
are then skipped, and say so.

| Group | What it checks |
|---|---|
| Records, keys, types | insert and get; **duplicate primary key** refused with the original untouched and nothing logged; **missing key** on get (`None`), update and delete; put as upsert; wrong type, wrong arity, `Null` in a non-null column, unknown table; lookup on an unindexed column; composite keys, their uniqueness, and key order with negatives first |
| Secondary indexes | lookup returns every match in key order; updates move entries and deletes remove them; unique columns admit many `Null`s, refuse a duplicate, allow rewriting a record's own value, and allow taking a value freed earlier in the same batch |
| Batches | **a batch spanning three tables**; a batch whose last op fails leaves no earlier op visible in any table or index and writes nothing; later ops see earlier ones; `next_id` never goes back |
| **Crash simulation** | **torn tail mid-record**: earlier batches kept, torn one dropped, torn bytes reported, the file left alone by a reader and cut back by a writer, and a later write read back rather than lost; **torn tail mid-batch**: a cut at *every byte* of a four-op, three-table batch leaves none of it; **corruption told apart from a torn tail**: a flipped bit is `Corrupt`, in a length field too, `open` refuses, and the log is left byte-for-byte; a checksum-valid record that isn't a batch is `Undecodable` |
| Recovery and checkpoints | **index rebuilt after recovery**, moves and deletes included; **checkpoint, then recover** (snapshot plus later log, high-water id, indexes rebuilt from the snapshot); in the crash window between snapshot and truncate, batches the snapshot holds are skipped by number, and the store goes on; a snapshot missing its end is refused; a different schema is `SchemaMismatch`; a schema with no key is `BadSchema` |
| **Missing or unreadable** | a missing or empty directory is `NoStore`, and stays as it was; a missing snapshot, a missing log, a folder in place of either, a file that opens but can't be read, and no permission on either file or on the directory are all refused; `create` won't touch an existing store or a log without a snapshot, and can be run again after a crash cut it short; a store that may only be read opens |
| Several handles | a refresh brings in what others wrote; a writer refreshes first, so ids don't collide; a new snapshot is noticed even when the new log has outgrown the old |
| Identity and history | another store in the same place, or its log; a log that lost what was already read; a batch missing from the middle, or there twice; a batch from a history that parted; files put back from a copy under an open handle or a held writer; damage met while following; a batch that doesn't fit the schema is refused whole |
| Locks, copies | one writer or many readers; a copy has the same records and ids; `raise_ids` lasts |
| **Several processes** | four writers and two followers at once lose nothing and reuse no id; after 25 `kill -9`s in the middle of writes every acknowledged record is there, and at most one more; a waiting writer goes before new readers; a killed holder frees the lock; stores written by the real 0.1.0 program upgrade with everything in them, also when the first try was cut short; when an fsync of the log fails (made to, with `strace`), the write fails, the next one starts a new snapshot, and nothing saved is lost |

The suite was checked against planted bugs. In 0.1.0: no rollback, corruption
treated as a torn tail, no index rebuild after loading a snapshot, and one
journal record per op. In 0.2.0: `open` creating a store, writing without
refreshing, not noticing a new snapshot, not checking batch numbers or which
batch came before, no gate, trusting an old place in the log, cutting a tail
that holds later batches (in 0.2 logs and in 0.1 logs), an empty log without a
snapshot taken for no store, and news dropped by `commit`.
Each made specific cases fail, with a non-zero exit.

## Limits

- Tables and indexes are sorted vectors in memory. Reads are a binary search,
  and a write shifts the vector (a `memmove`). That is fine for tens of
  thousands of records per table, and is the thing to replace before it holds
  millions. Every record lives in memory; the files exist for durability, not
  paging.
- An encoded batch must fit in one journal record, 16 MiB (`TooLarge` otherwise).
- One writer at a time, across all processes. A writer that stays open keeps
  everyone else out.
- No migration, no query planner, no joins, by design.

## Building

The module depends on `rattle` and on `rattle_journal` from the Rattle
registry. Point `rattle` at a bootstrapped Rattle checkout, for example with
`--override_module=rattle=/path/to/rattle/rattle` or a `local_path_override` in
your root module, and include the registry:

```
common --registry=https://rattle.onle.gs
common --registry=https://bcr.bazel.build
```

## Licence

MIT.
