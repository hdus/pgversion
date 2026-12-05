# PgVersion – versioning of PostGIS tables

PgVersion versions PostGIS tables much like a version control system versions
files. Every editor works in his or her own view of the data, commits changes as
revisions and resolves conflicts with other editors. Older revisions can be
checked out, compared and restored.

The project has two parts:

* **pgvs** – the database part (schema `versions`), usable from any SQL client
* **PgVersion** – the QGIS plugin as user interface

## Requirements

* PostgreSQL 15 or newer with PostGIS 3
* QGIS 3.40 to 4.x with `psycopg2`

## Installation

1. Install the plugin **PgVersion** with the QGIS plugin manager.
2. Install pgvs in the database, either from the plugin (it offers the
   installation when needed) or on the command line:

   ```bash
   psql -d mydb -f sql/pgvs_install.sql
   ```

   The script also upgrades databases with pgvs 2.x (history and pending edits
   are kept) and can be run again at any time.
3. Give the editors the role `pgvs_editor` and the role `versions` the right to
   create the views next to the tables:

   ```sql
   GRANT pgvs_editor TO anna, ben;
   GRANT USAGE, CREATE ON SCHEMA public TO versions;
   ```

## Quick start in SQL

```sql
SELECT versions.pgvsinit('public.buildings');
UPDATE public.buildings_version SET kind = 'residential' WHERE id = 42;
SELECT * FROM versions.pgvscommit('public.buildings', 'kind corrected');
SELECT * FROM versions.pgvslogview('public.buildings');
SELECT * FROM versions.pgvscheckout(NULL::public.buildings, 1);
SELECT versions.pgvsalter('public.buildings', 'ADD COLUMN status text');
```

## Documentation

* Website: https://www.kappasys.ch/pgversion/
* User manual (German, English, French, Spanish): `docs/help/`, also shown by the plugin's help button
* Database part, rights model and functions: [`sql/README.md`](sql/README.md)

## Development

```bash
pip install pytest psycopg2-binary flake8 bandit
PGHOST=localhost PGUSER=postgres pytest tests          # database tests
QT_QPA_PLATFORM=offscreen python3 -m pytest tests      # with the Python of QGIS: plugin tests too
flake8 . && bandit -r . --ini .bandit
```

The tests need a PostgreSQL server with PostGIS where test roles can log in
without password. GitHub Actions runs them for PostgreSQL 15–17 and QGIS 3.40,
3.44 and 4.2.

Translations: `i18n/*.ts` are updated with `pylupdate5` from the sources and
compiled with `lrelease`.

## License

GNU General Public License, version 2 or later.

Author: Dr. Horst Duester, horst.duester@kappasys.ch
