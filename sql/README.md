# pgvs 3 — database part of PgVersion

`pgvs_install.sql` is the only SQL source. The same script

* installs pgvs in a new database,
* upgrades a database with pgvs 2.x (history and uncommitted work are kept),
* refreshes an existing pgvs 3 installation.

It runs in one transaction and can be run again at any time.

```bash
psql -d mydb -f sql/pgvs_install.sql
```

Run it as superuser (or as a role that may create roles and is member of
`versions`). The QGIS plugin offers the same as *Install pgvs* /
*Upgrade pgvs*.

Tested with PostgreSQL 16 and PostGIS 3. Tables without geometry work as well.

## Roles and rights

| Role          | Purpose |
|---------------|---------|
| `versions`    | Owns every pgvs object. Nobody needs to be a member for daily work. |
| `pgvs_editor` | Editors: read and edit the `*_version` views, read the history, call the pgvs functions. |
| `pgvs_proxy`  | Logins that edit on behalf of other people (web backends with one shared DB login). |

Typical setup:

```sql
-- once per database
GRANT USAGE, CREATE ON SCHEMA public TO versions;   -- every schema with versioned tables

-- per editor
GRANT pgvs_editor TO anna, ben;
```

Editors have **no** rights on the original table or the log tables. Every
change goes through the `*_version` view and `pgvscommit`. This is
enforced by the database, not only by the plugin.

`pgvsinit` and `pgvsdrop` are allowed for the owner of the table (or
members of `versions`). `pgvsinit` grants the table and its sequences to
`versions`.

Members of `versions` from pgvs 2.x keep working: `versions` is a member
of `pgvs_editor`. New users should get `pgvs_editor` only.

### Editor identity

pgvs records the editor as `session_user`. A member of `pgvs_proxy` can
set the real user per session or transaction:

```sql
SET pgvs.editor = 'anna';          -- or SET LOCAL inside a transaction
```

For anybody else `pgvs.editor` is ignored. The current identity is
`versions.pgvs_user()`.

## How it works

For a versioned table `s.t`:

* `versions.s_t_version_log` holds every state of every object:
  committed history (`commit = true`, valid from `revision` up to
  `rev_to`) and the uncommitted edits of every editor (`commit = false`,
  with the `base_revision` they started from).
* `s.t_version` shows the HEAD of `s.t` with the caller's own
  uncommitted edits on top. Inserts, updates and deletes on this view go
  into the log. Column defaults (serial, identity, `DEFAULT ...`) apply to
  the view as well.
* `s.t_version_time` shows every committed state with `start_time` and
  `end_time` for time based display (QGIS temporal controller, QWC2).
* `pgvscommit` locks the table's metadata row (commits of one table run
  one after the other), checks conflicts and writes the changes into
  `s.t` with real `DELETE`, `INSERT` and `UPDATE` statements. Foreign
  keys, cascades and triggers on `s.t` behave as with any normal edit.

A **conflict** exists when someone committed an object after the revision
your edit of that object is based on. Nothing is committed while
conflicts exist. Resolve them with `pgvsmerge` (keep yours or take theirs).

## Functions

| Function | Result |
|---|---|
| `pgvsinit('s.t')` | Puts a table under versioning (revision 0 = current content). |
| `pgvscommit('s.t', 'message')` | Commits your edits. Returns the conflicts if there are any (then nothing is committed). |
| `pgvscheck('s.t')` | Conflicts of your edits. |
| `pgvsmerge('s.t', key, 'user')` | Resolves one conflict: `user` = you → your version wins; another user → your edit of this object is dropped. |
| `pgvsrevert('s.t')` | Drops your uncommitted edits, returns HEAD. |
| `pgvslogview('s.t')` | Commit log. |
| `pgvscheckout(NULL::s.t, rev [, filter])` | Table content at revision `rev`. |
| `pgvsrollback('s.t', rev)` | Makes the content of `rev` the new HEAD as a new revision; nothing in the history is lost. |
| `pgvsincrementalupdate('new.layer', 's.t')` | Turns the differences between a new layer and `s.t` into your uncommitted edits. |
| `pgvsalter('s.t', 'action')` | Changes the structure of the table and keeps the history, e.g. `'ADD COLUMN status text'`, `'DROP COLUMN alt'`, `'ALTER COLUMN flaeche TYPE integer USING round(flaeche)'`, `'RENAME COLUMN name TO bezeichnung'`. Only for the owner; nobody may have uncommitted changes. |
| `pgvsdrop('s.t')` | Removes versioning (view, log, metadata). The table stays. Refused while anybody has uncommitted edits. |
| `pgvsrevision()` | Installed revision. |

Table names can be given as `schema.table` (taken literally, as in 2.x)
or quoted (`'"My Schema"."My Table"'`).

## Requirements for a table

* A primary key on one integer column fed by a sequence (serial,
  identity or `DEFAULT nextval(...)`).
* None of these column names: `version_log_id, action, project, systime,
  revision, logmsg, commit, base_revision, rev_to, rownum, start_time,
  end_time`.
* Change the structure only with `pgvsalter`, not with a direct
  `ALTER TABLE`. `pgvsalter` takes any `ALTER TABLE` action (the part
  after the table name) and adjusts log, views and history: renamed
  columns keep their history, type changes convert it, added columns are
  empty in older states, dropped columns are removed from the history.
  Renaming or moving the table itself is not supported.

## Changes compared to pgvs 2.1.22

* Commit no longer deletes and re-inserts changed rows. 2.x deleted
  dependent rows through `ON DELETE CASCADE` foreign keys.
* No lost updates: 2.x missed a conflict when an object was edited again
  after someone else committed it.
* The time view gives each object exactly one valid state at any moment.
* Checkout and rollback use validity ranges; rollback creates a new
  revision instead of rewriting HEAD.
* New keys come from the table's own sequence; direct inserts into the
  table no longer collide.
* Non-key serial columns and generated columns are handled.
* No rights for `PUBLIC`; editors cannot bypass versioning.
* Parallel commits are serialised.
* Much faster working view (no `NOT IN`), e.g. bbox query on 100 000
  objects: 27 s → 0.05 s.

## Tests

```bash
pip install pytest psycopg2-binary
PGHOST=localhost PGUSER=postgres pytest tests
```

The tests create temporary databases and the roles `user1`, `user2`,
`admin1` and `proxy1`. They need a server with PostGIS where these roles
can log in without password (e.g. `trust` on a local test server).

`tests/test_plugin_qgis.py` drives the QGIS plugin itself (init, load
dialog, edit, diff, commit, conflict window, log view, checkout, tags,
rollback, revert, bulk delete, incremental update, drop, install and
upgrade dialogs). It runs with the Python of a QGIS installation and is
skipped elsewhere:

```bash
QT_QPA_PLATFORM=offscreen PGHOST=localhost PGUSER=postgres python3 -m pytest tests
```
