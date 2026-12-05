"""Tests of the pgvs 3 database functions (sql/pgvs_install.sql)."""
import threading

import psycopg2
import pytest
from psycopg2 import errors

from conftest import INSTALL_SQL, create_parcels, connect

LOG = 'versions.public_parzellen_version_log'


def name_of(db, key, user=None, view='parzellen_version'):
    return db.val(f'SELECT name FROM public.{view} WHERE id = %s', (key,), user=user)


def commit(db, user, msg='test', table='public.parzellen'):
    """Returns the list of conflicts (empty = committed)."""
    return db.rows('SELECT * FROM versions.pgvscommit(%s, %s)', (table, msg), user=user)


# ---------------------------------------------------------------------------
# installation
# ---------------------------------------------------------------------------
def test_install_is_idempotent(parcels):
    with open(INSTALL_SQL) as f:
        parcels.run(f.read())
    assert parcels.val('SELECT versions.pgvsrevision()') == '3.0.0'
    # versioned table still works after re-running the script
    parcels.run("UPDATE parzellen_version SET name = 'x' WHERE id = 1", user='user1')
    assert commit(parcels, 'user1') == []
    assert parcels.val('SELECT name FROM parzellen WHERE id = 1') == 'x'


def test_init_creates_revision_0(parcels):
    assert parcels.val(f'SELECT count(*) FROM {LOG} WHERE commit AND revision = 0') == 5
    assert parcels.rows("SELECT revision, logmsg FROM versions.pgvslogview('public.parzellen')") == \
        [(0, 'initial commit revision 0')]


# ---------------------------------------------------------------------------
# editor sandboxes
# ---------------------------------------------------------------------------
def test_edits_are_private_until_commit(parcels):
    parcels.run("UPDATE parzellen_version SET name = 'u1' WHERE id = 1", user='user1')
    assert name_of(parcels, 1, 'user1') == 'u1'
    assert name_of(parcels, 1, 'user2') == 'P1'
    assert parcels.val('SELECT name FROM parzellen WHERE id = 1') == 'P1'
    assert parcels.val(f'SELECT project FROM {LOG} WHERE NOT commit') == 'user1'


def test_commit_only_commits_own_changes(parcels):
    parcels.run("UPDATE parzellen_version SET name = 'u1' WHERE id = 1", user='user1')
    parcels.run("UPDATE parzellen_version SET name = 'u2' WHERE id = 2", user='user2')
    assert commit(parcels, 'user2', 'from user2') == []
    assert parcels.rows('SELECT id, name FROM parzellen WHERE id IN (1, 2) ORDER BY id') == \
        [(1, 'P1'), (2, 'u2')]
    assert name_of(parcels, 1, 'user1') == 'u1'          # still pending for user1
    assert parcels.val(f"SELECT count(*) FROM {LOG} WHERE NOT commit AND project = 'user1'") == 1


def test_insert_takes_key_from_table_sequence(parcels):
    parcels.run("""INSERT INTO parzellen_version (name, flaeche, geom)
                   VALUES ('neu', 1, ST_Buffer(ST_MakePoint(2600000, 1201000), 5)::geometry(Polygon, 2056))""",
                user='user1')
    assert parcels.val("SELECT id FROM parzellen_version WHERE name = 'neu'", user='user1') == 6
    assert parcels.val("SELECT count(*) FROM parzellen_version", user='user2') == 5
    assert commit(parcels, 'user1') == []
    assert parcels.val("SELECT id FROM parzellen WHERE name = 'neu'") == 6
    # the table sequence moved on: a direct insert does not collide
    parcels.run("INSERT INTO parzellen (name) VALUES ('direkt')")
    assert parcels.val("SELECT id FROM parzellen WHERE name = 'direkt'") == 7


def test_insert_with_existing_key_is_rejected(parcels):
    with pytest.raises(errors.UniqueViolation):
        parcels.run("INSERT INTO parzellen_version (id, name) VALUES (3, 'dup')", user='user1')


def test_insert_returning_gives_key(parcels):
    key = parcels.val("INSERT INTO parzellen_version (name) VALUES ('r') RETURNING id", user='user1')
    assert key == 6


def test_delete_and_commit(parcels):
    parcels.run('DELETE FROM parzellen_version WHERE id = 4', user='user1')
    assert parcels.val('SELECT count(*) FROM parzellen_version', user='user1') == 4
    assert parcels.val('SELECT count(*) FROM parzellen_version', user='user2') == 5
    assert commit(parcels, 'user1') == []
    assert parcels.val('SELECT count(*) FROM parzellen WHERE id = 4') == 0


def test_insert_then_delete_commits_nothing(parcels):
    parcels.run("INSERT INTO parzellen_version (name) VALUES ('tmp')", user='user1')
    parcels.run("DELETE FROM parzellen_version WHERE name = 'tmp'", user='user1')
    assert commit(parcels, 'user1') == []
    assert parcels.val("SELECT head_revision FROM versions.version_tables") == 0
    assert parcels.val(f'SELECT count(*) FROM {LOG} WHERE NOT commit') == 0


def test_several_edits_of_one_object_give_one_history_row(parcels):
    for v in ('a', 'b', 'c'):
        parcels.run(f"UPDATE parzellen_version SET name = '{v}' WHERE id = 1", user='user1')
    assert parcels.val(f'SELECT count(*) FROM {LOG} WHERE NOT commit') == 3
    assert commit(parcels, 'user1') == []
    assert parcels.rows(f'SELECT name, action, revision FROM {LOG} WHERE id = 1 ORDER BY revision') == \
        [('P1', 'insert', 0), ('c', 'update', 1)]


def test_primary_key_cannot_be_changed(parcels):
    with pytest.raises(psycopg2.Error, match='cannot be changed'):
        parcels.run('UPDATE parzellen_version SET id = 99 WHERE id = 1', user='user1')


def test_commit_without_changes_creates_no_revision(parcels):
    assert commit(parcels, 'user1') == []
    assert parcels.val('SELECT head_revision FROM versions.version_tables') == 0


def test_revert(parcels):
    parcels.run("UPDATE parzellen_version SET name = 'x' WHERE id = 1", user='user1')
    parcels.run("UPDATE parzellen_version SET name = 'y' WHERE id = 1", user='user2')
    assert parcels.val("SELECT versions.pgvsrevert('public.parzellen')", user='user1') == 0
    assert name_of(parcels, 1, 'user1') == 'P1'
    assert name_of(parcels, 1, 'user2') == 'y'           # not touched


# ---------------------------------------------------------------------------
# commit writes real UPDATE/INSERT/DELETE
# ---------------------------------------------------------------------------
def test_commit_keeps_foreign_keys_intact(parcels):
    parcels.run("""
        CREATE TABLE eigentuemer (eid serial PRIMARY KEY,
                                  parzelle_id int REFERENCES parzellen (id) ON DELETE CASCADE,
                                  name text);
        INSERT INTO eigentuemer (parzelle_id, name) VALUES (3, 'Muster');
    """)
    parcels.run("UPDATE parzellen_version SET name = 'P3 neu' WHERE id = 3", user='user1')
    assert commit(parcels, 'user1') == []
    assert parcels.val('SELECT name FROM parzellen WHERE id = 3') == 'P3 neu'
    assert parcels.val('SELECT count(*) FROM eigentuemer') == 1


def test_commit_fires_update_triggers_not_delete(parcels):
    parcels.run("""
        CREATE TABLE audit (op text, id int);
        CREATE FUNCTION audit_fn() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN INSERT INTO audit VALUES (TG_OP, coalesce(NEW.id, OLD.id)); RETURN NULL; END $$;
        CREATE TRIGGER t AFTER INSERT OR UPDATE OR DELETE ON parzellen
            FOR EACH ROW EXECUTE FUNCTION audit_fn();
        GRANT INSERT ON audit TO versions;
    """)
    parcels.run("UPDATE parzellen_version SET name = 'z' WHERE id = 2", user='user1')
    commit(parcels, 'user1')
    assert parcels.rows('SELECT op, id FROM audit') == [('UPDATE', 2)]


# ---------------------------------------------------------------------------
# conflicts
# ---------------------------------------------------------------------------
def test_conflict_is_detected(parcels):
    parcels.run('UPDATE parzellen_version SET flaeche = 111 WHERE id = 4', user='user1')
    parcels.run("UPDATE parzellen_version SET name = 'P4-u2' WHERE id = 4", user='user2')
    assert commit(parcels, 'user2') == []
    conflicts = commit(parcels, 'user1')
    assert [(c[0], c[2], c[5]) for c in conflicts] == [(4, 'user1', 'user2')]
    assert parcels.val('SELECT flaeche FROM parzellen WHERE id = 4') == 40   # nothing committed


def test_no_lost_update_after_editing_again(parcels):
    """2.x missed this: edit, other commits, edit again -> overwrote the other change."""
    parcels.run('UPDATE parzellen_version SET flaeche = 111 WHERE id = 4', user='user1')
    parcels.run("UPDATE parzellen_version SET name = 'P4-u2' WHERE id = 4", user='user2')
    assert commit(parcels, 'user2') == []
    parcels.run('UPDATE parzellen_version SET flaeche = 112 WHERE id = 4', user='user1')
    assert len(commit(parcels, 'user1')) == 1
    assert parcels.val('SELECT name FROM parzellen WHERE id = 4') == 'P4-u2'


def test_edit_after_foreign_commit_is_no_conflict(parcels):
    parcels.run("UPDATE parzellen_version SET name = 'P4-u2' WHERE id = 4", user='user2')
    commit(parcels, 'user2')
    # user1 starts editing after the commit: works on the new state
    assert name_of(parcels, 4, 'user1') == 'P4-u2'
    parcels.run('UPDATE parzellen_version SET flaeche = 1 WHERE id = 4', user='user1')
    assert commit(parcels, 'user1') == []
    assert parcels.rows('SELECT name, flaeche FROM parzellen WHERE id = 4') == [('P4-u2', 1)]


def test_conflict_with_foreign_delete(parcels):
    parcels.run("UPDATE parzellen_version SET name = 'x' WHERE id = 5", user='user1')
    parcels.run('DELETE FROM parzellen_version WHERE id = 5', user='user2')
    commit(parcels, 'user2')
    assert len(commit(parcels, 'user1')) == 1


def test_check_reports_log_ids_and_times(parcels):
    """The plugin's conflict layer filters the log with these values."""
    parcels.run("UPDATE parzellen_version SET name = 'a' WHERE id = 1", user='user1')
    parcels.run("UPDATE parzellen_version SET name = 'b' WHERE id = 1", user='user2')
    commit(parcels, 'user2')
    c = parcels.rows("SELECT * FROM versions.pgvscheck('public.parzellen')", user='user1')[0]
    mine = parcels.rows(f'SELECT systime, project FROM {LOG} WHERE version_log_id = %s', (c[3],))[0]
    theirs = parcels.rows(f'SELECT systime, project FROM {LOG} WHERE version_log_id = %s', (c[6],))[0]
    assert mine == (c[1], 'user1')
    assert theirs == (c[4], 'user2')


def test_merge_keep_mine(parcels):
    parcels.run("UPDATE parzellen_version SET name = 'mine' WHERE id = 1", user='user1')
    parcels.run("UPDATE parzellen_version SET name = 'theirs' WHERE id = 1", user='user2')
    commit(parcels, 'user2')
    assert parcels.val("SELECT versions.pgvsmerge('public.parzellen', 1, 'user1')", user='user1')
    assert commit(parcels, 'user1') == []
    assert parcels.val('SELECT name FROM parzellen WHERE id = 1') == 'mine'


def test_merge_take_theirs(parcels):
    parcels.run("UPDATE parzellen_version SET name = 'mine' WHERE id = 1", user='user1')
    parcels.run("UPDATE parzellen_version SET name = 'mine2' WHERE id = 2", user='user1')
    parcels.run("UPDATE parzellen_version SET name = 'theirs' WHERE id = 1", user='user2')
    commit(parcels, 'user2')
    parcels.run("SELECT versions.pgvsmerge('public.parzellen', 1, 'user2')", user='user1')
    assert name_of(parcels, 1, 'user1') == 'theirs'
    assert commit(parcels, 'user1') == []
    assert parcels.rows('SELECT id, name FROM parzellen WHERE id IN (1, 2) ORDER BY id') == \
        [(1, 'theirs'), (2, 'mine2')]


def test_commits_are_serialised(parcels):
    parcels.run("UPDATE parzellen_version SET name = 'a' WHERE id = 1", user='user1')
    parcels.run("UPDATE parzellen_version SET name = 'b' WHERE id = 2", user='user2')
    c2 = connect(parcels.name, 'user2')
    c2.autocommit = False
    cur = c2.cursor()
    cur.execute("SELECT * FROM versions.pgvscommit('public.parzellen', 'slow')")
    # user1 has to wait for user2's transaction
    c1 = connect(parcels.name, 'user1')
    with c1.cursor() as cur1:
        cur1.execute("SET lock_timeout = '300ms'")
        with pytest.raises(errors.LockNotAvailable):
            cur1.execute("SELECT * FROM versions.pgvscommit('public.parzellen', 'fast')")
    c2.commit()
    with c1.cursor() as cur1:
        cur1.execute("SELECT * FROM versions.pgvscommit('public.parzellen', 'fast')")
        assert cur1.fetchall() == []
    c1.close()
    c2.close()
    assert parcels.rows("SELECT revision, logmsg FROM versions.pgvslogview('public.parzellen')") == \
        [(2, 'fast'), (1, 'slow'), (0, 'initial commit revision 0')]


def test_parallel_commits_get_distinct_revisions(parcels):
    for k, u in ((1, 'user1'), (2, 'user2')):
        parcels.run(f"UPDATE parzellen_version SET name = 'p' WHERE id = {k}", user=u)

    def go(u):
        c = connect(parcels.name, u)
        with c.cursor() as cur:
            cur.execute("SELECT * FROM versions.pgvscommit('public.parzellen', %s)", (u,))
        c.close()
    ts = [threading.Thread(target=go, args=(u,)) for u in ('user1', 'user2')]
    [t.start() for t in ts]
    [t.join() for t in ts]
    assert sorted(r[0] for r in parcels.rows(
        "SELECT revision FROM versions.pgvslogview('public.parzellen')")) == [0, 1, 2]


# ---------------------------------------------------------------------------
# history: checkout, time view, rollback
# ---------------------------------------------------------------------------
def make_history(db):
    db.run("UPDATE parzellen_version SET name = 'r1' WHERE id = 1", user='user1')
    commit(db, 'user1', 'rev1')
    db.run('DELETE FROM parzellen_version WHERE id = 2', user='user1')
    db.run("INSERT INTO parzellen_version (name) VALUES ('neu')", user='user1')
    commit(db, 'user1', 'rev2')
    db.run("UPDATE parzellen_version SET name = 'r3' WHERE id = 1", user='user2')
    commit(db, 'user2', 'rev3')


def checkout(db, rev):
    return db.rows('SELECT id, name FROM versions.pgvscheckout(NULL::public.parzellen, %s) ORDER BY id',
                   (rev,), user='user1')


def test_checkout(parcels):
    make_history(parcels)
    base = [(i, f'P{i}') for i in range(1, 6)]
    assert checkout(parcels, 0) == base
    assert checkout(parcels, 1) == [(1, 'r1')] + base[1:]
    assert checkout(parcels, 2) == [(1, 'r1'), (3, 'P3'), (4, 'P4'), (5, 'P5'), (6, 'neu')]
    assert checkout(parcels, 3) == [(1, 'r3'), (3, 'P3'), (4, 'P4'), (5, 'P5'), (6, 'neu')]
    assert checkout(parcels, 3) == parcels.rows('SELECT id, name FROM parzellen ORDER BY id')


def test_checkout_with_filter(parcels):
    make_history(parcels)
    rows = parcels.rows("SELECT id FROM versions.pgvscheckout(NULL::public.parzellen, 0, 'v.id < 3')",
                        user='user1')
    assert sorted(r[0] for r in rows) == [1, 2]


def test_checkout_matches_view_for_diff(parcels):
    """sql/diff.sql of the plugin uses checkout EXCEPT view."""
    make_history(parcels)
    assert parcels.val("""
        SELECT count(*) FROM (
            SELECT * FROM versions.pgvscheckout(NULL::public.parzellen, 3)
            EXCEPT SELECT * FROM public.parzellen_version) d""", user='user1') == 0


def test_time_view_intervals_do_not_overlap(parcels):
    make_history(parcels)
    rows = parcels.rows("""
        SELECT id, name, start_time, end_time FROM public.parzellen_version_time
         WHERE id IN (1, 2) ORDER BY id, start_time""", user='user1')
    names = [(r[0], r[1]) for r in rows]
    assert names == [(1, 'P1'), (1, 'r1'), (1, 'r3'), (2, 'P2')]
    # each state ends where the next begins, only the last is open
    assert rows[0][3] == rows[1][2] and rows[1][3] == rows[2][2]
    assert str(rows[2][3]).startswith('9999')
    assert not str(rows[3][3]).startswith('9999')      # id 2 was deleted in rev2
    # exactly one valid state per object at any moment
    assert parcels.val("""
        SELECT count(*) FROM public.parzellen_version_time a
          JOIN public.parzellen_version_time b
            ON a.id = b.id AND a.rownum < b.rownum
           AND a.start_time < b.end_time AND b.start_time < a.end_time""", user='user1') == 0


def test_rollback(parcels):
    make_history(parcels)
    assert parcels.val("SELECT versions.pgvsrollback('public.parzellen', 1)", user='user1')
    assert parcels.rows('SELECT id, name FROM parzellen ORDER BY id') == checkout(parcels, 1)
    assert parcels.val('SELECT head_revision FROM versions.version_tables') == 4
    assert parcels.val("SELECT logmsg FROM versions.pgvslogview('public.parzellen') LIMIT 1") == \
        'rollback to revision 1'
    # history is kept
    assert checkout(parcels, 3)[0] == (1, 'r3')


def test_rollback_needs_clean_sandbox(parcels):
    make_history(parcels)
    parcels.run("UPDATE parzellen_version SET name = 'x' WHERE id = 3", user='user1')
    with pytest.raises(psycopg2.Error, match='pending'):
        parcels.run("SELECT versions.pgvsrollback('public.parzellen', 0)", user='user1')


# ---------------------------------------------------------------------------
# drop
# ---------------------------------------------------------------------------
def test_drop(parcels):
    parcels.run("UPDATE parzellen_version SET name = 'x' WHERE id = 3", user='user1')
    assert parcels.val("SELECT versions.pgvsdrop('public.parzellen')", user='admin1') is False
    parcels.run("SELECT versions.pgvsrevert('public.parzellen')", user='user1')
    assert parcels.val("SELECT versions.pgvsdrop('public.parzellen')", user='admin1') is True
    assert parcels.val("SELECT to_regclass('public.parzellen_version')") is None
    assert parcels.val(f"SELECT to_regclass('{LOG}')") is None
    assert parcels.val('SELECT count(*) FROM versions.version_tables') == 0
    assert parcels.val('SELECT count(*) FROM parzellen') == 5
    # can be versioned again
    assert parcels.val("SELECT versions.pgvsinit('public.parzellen')", user='admin1')


# ---------------------------------------------------------------------------
# rights
# ---------------------------------------------------------------------------
def test_public_has_no_access(parcels):
    parcels.run('CREATE ROLE outsider LOGIN')
    try:
        for sql in ('SELECT * FROM public.parzellen_version',
                    'SELECT * FROM public.parzellen_version_time',
                    f'SELECT * FROM {LOG}',
                    "SELECT * FROM versions.pgvscommit('public.parzellen', 'x')"):
            with pytest.raises(errors.InsufficientPrivilege):
                parcels.run(sql, user='outsider')
    finally:
        for c in list(parcels._conns):
            if c == 'outsider':
                parcels._conns.pop(c).close()
        parcels.run('DROP ROLE outsider')


def test_editor_cannot_bypass_versioning(parcels):
    for sql in (f"UPDATE {LOG} SET name = 'hack'",
                f"DELETE FROM {LOG}",
                "UPDATE versions.version_tables SET head_revision = 99",
                "UPDATE parzellen SET name = 'hack'"):
        with pytest.raises(errors.InsufficientPrivilege):
            parcels.run(sql, user='user1')


def test_only_owner_can_init_and_drop(db):
    create_parcels(db, owner='admin1')
    with pytest.raises(psycopg2.Error):
        db.run("SELECT versions.pgvsinit('public.parzellen')", user='user1')
    assert db.val('SELECT count(*) FROM versions.version_tables') == 0
    db.run("SELECT versions.pgvsinit('public.parzellen')", user='admin1')
    with pytest.raises(errors.InsufficientPrivilege):
        db.run("SELECT versions.pgvsdrop('public.parzellen')", user='user1')


def test_proxy_identity(parcels):
    """A web backend with one login can record the real user."""
    c = parcels.conn('proxy1')
    with c.cursor() as cur:
        cur.execute("SET pgvs.editor = 'web_anna'")
        cur.execute("UPDATE parzellen_version SET name = 'anna' WHERE id = 1")
        cur.execute("SELECT name FROM parzellen_version WHERE id = 1")
        assert cur.fetchone()[0] == 'anna'
        cur.execute("SELECT * FROM versions.pgvscommit('public.parzellen', 'web')")
    assert parcels.val("SELECT project FROM versions.pgvslogview('public.parzellen') LIMIT 1") == 'web_anna'


def test_non_proxy_cannot_impersonate(parcels):
    c = parcels.conn('user1')
    with c.cursor() as cur:
        cur.execute("SET pgvs.editor = 'user2'")
        cur.execute("UPDATE parzellen_version SET name = 'fake' WHERE id = 1")
        cur.execute('RESET pgvs.editor')
    assert parcels.val(f'SELECT project FROM {LOG} WHERE NOT commit') == 'user1'


# ---------------------------------------------------------------------------
# table variants
# ---------------------------------------------------------------------------
def test_identity_primary_key(db):
    db.run("""
        CREATE TABLE gebaeude (gid int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
                               nr serial, art text, geom geometry(Point, 2056));
        INSERT INTO gebaeude (art, geom) VALUES ('A', ST_SetSRID(ST_MakePoint(2600000, 1200000), 2056));
        ALTER TABLE gebaeude OWNER TO admin1;
    """)
    db.run("SELECT versions.pgvsinit('gebaeude')", user='admin1')
    db.run("INSERT INTO gebaeude_version (art) VALUES ('B')", user='user1')
    db.run("UPDATE gebaeude_version SET art = 'A2' WHERE gid = 1", user='user1')
    # non-pk serial column is kept and gets its default (2.x dropped it from the view)
    assert db.rows('SELECT gid, nr, art FROM gebaeude_version ORDER BY gid', user='user1') == \
        [(1, 1, 'A2'), (2, 2, 'B')]
    assert commit(db, 'user1', table='gebaeude') == []
    assert db.rows('SELECT gid, art FROM gebaeude ORDER BY gid') == [(1, 'A2'), (2, 'B')]


def test_generated_column(db):
    db.run("""
        CREATE TABLE flaechen (id serial PRIMARY KEY, a numeric, doppelt numeric GENERATED ALWAYS AS (a * 2) STORED);
        INSERT INTO flaechen (a) VALUES (1);
        ALTER TABLE flaechen OWNER TO admin1;
    """)
    db.run("SELECT versions.pgvsinit('flaechen')", user='admin1')
    db.run('UPDATE flaechen_version SET a = 5 WHERE id = 1', user='user1')
    assert commit(db, 'user1', table='flaechen') == []
    assert db.rows('SELECT a, doppelt FROM flaechen') == [(5, 10)]


def test_quoted_names(db):
    db.run("""
        CREATE SCHEMA "Bau Zone";
        GRANT USAGE ON SCHEMA "Bau Zone" TO pgvs_editor, admin1;
        GRANT USAGE, CREATE ON SCHEMA "Bau Zone" TO versions;
        CREATE TABLE "Bau Zone"."Parzellen-2025" (id serial PRIMARY KEY, "Name" text);
        INSERT INTO "Bau Zone"."Parzellen-2025" ("Name") VALUES ('a'), ('b');
        ALTER TABLE "Bau Zone"."Parzellen-2025" OWNER TO admin1;
    """)
    db.run("SELECT versions.pgvsinit('Bau Zone.Parzellen-2025')", user='admin1')
    db.run('UPDATE "Bau Zone"."Parzellen-2025_version" SET "Name" = \'x\' WHERE id = 1', user='user1')
    assert commit(db, 'user1', table='Bau Zone.Parzellen-2025') == []
    assert db.val('SELECT "Name" FROM "Bau Zone"."Parzellen-2025" WHERE id = 1') == 'x'
    # quoted form is accepted as well
    assert len(db.rows("""SELECT * FROM versions.pgvslogview('"Bau Zone"."Parzellen-2025"')""")) == 2


def test_table_without_geometry(db):
    db.run("""CREATE TABLE codes (id serial PRIMARY KEY, txt text);
              INSERT INTO codes (txt) VALUES ('a');
              ALTER TABLE codes OWNER TO admin1;""")
    db.run("SELECT versions.pgvsinit('codes')", user='admin1')
    db.run("UPDATE codes_version SET txt = 'b'", user='user1')
    assert commit(db, 'user1', table='codes') == []


def test_reserved_column_names_are_rejected(db):
    db.run("""CREATE TABLE bad (id serial PRIMARY KEY, revision int);
              ALTER TABLE bad OWNER TO admin1;""")
    with pytest.raises(psycopg2.Error, match='reserved'):
        db.run("SELECT versions.pgvsinit('bad')", user='admin1')


def test_table_without_sequence_is_rejected(db):
    db.run("""CREATE TABLE noseq (id int PRIMARY KEY, t text);
              ALTER TABLE noseq OWNER TO admin1;""")
    with pytest.raises(psycopg2.Error, match='no sequence'):
        db.run("SELECT versions.pgvsinit('noseq')", user='admin1')


# ---------------------------------------------------------------------------
# incremental update
# ---------------------------------------------------------------------------
def test_incremental_update(parcels):
    parcels.run("""
        CREATE TABLE neu (fid serial PRIMARY KEY, name text, flaeche numeric, the_geom geometry(Polygon, 2056));
        INSERT INTO neu (name, flaeche, the_geom)
        SELECT name, flaeche, geom FROM parzellen WHERE id <> 2;              -- 2 removed
        UPDATE neu SET flaeche = 999 WHERE name = 'P3';                       -- 3 changed
        INSERT INTO neu (name, flaeche, the_geom)                             -- one new
        VALUES ('P9', 9, ST_Buffer(ST_MakePoint(2601000, 1200000), 20)::geometry(Polygon, 2056));
        GRANT SELECT ON neu TO user1;
    """)
    res = parcels.val("SELECT versions.pgvsincrementalupdate('public.neu', 'public.parzellen')", user='user1')
    assert res == '{" 2 Objekte archiviert"," 2 Objekte neu eingefuegt",true}'
    assert commit(parcels, 'user1') == []
    assert parcels.rows('SELECT name, flaeche FROM parzellen ORDER BY name') == \
        [('P1', 10), ('P3', 999), ('P4', 40), ('P5', 50), ('P9', 9)]


# ---------------------------------------------------------------------------
# structure changes (pgvsalter)
# ---------------------------------------------------------------------------
def alter(db, ddl, user='admin1', table='public.parzellen'):
    return db.val('SELECT versions.pgvsalter(%s, %s)', (table, ddl), user=user)


def head_equals_table(db):
    return db.val("""
        SELECT count(*) FROM (
            (SELECT * FROM versions.pgvscheckout(NULL::public.parzellen,
                     (SELECT head_revision FROM versions.version_tables))
             EXCEPT SELECT * FROM public.parzellen)
            UNION ALL
            (SELECT * FROM public.parzellen
             EXCEPT SELECT * FROM versions.pgvscheckout(NULL::public.parzellen,
                     (SELECT head_revision FROM versions.version_tables)))) d""") == 0


def test_alter_add_column(parcels):
    make_history(parcels)
    assert alter(parcels, "ADD COLUMN status text NOT NULL DEFAULT 'aktiv'") is True
    assert head_equals_table(parcels)
    # superseded states have no value, the current state has the table's value
    assert parcels.val(f'SELECT count(*) FROM {LOG} WHERE rev_to IS NOT NULL AND status IS NOT NULL') == 0
    assert parcels.val(f"SELECT count(*) FROM {LOG} WHERE rev_to IS NULL AND status = 'aktiv'") == 5
    assert parcels.val('SELECT status FROM parzellen_version WHERE id = 1', user='user1') == 'aktiv'
    # editing with the new column; default applies to inserts via the view
    parcels.run("UPDATE parzellen_version SET status = 'alt' WHERE id = 3", user='user1')
    parcels.run("INSERT INTO parzellen_version (name) VALUES ('mit status')", user='user1')
    assert commit(parcels, 'user1') == []
    assert parcels.rows('SELECT name, status FROM parzellen WHERE id IN (3, 7) ORDER BY id') == \
        [('P3', 'alt'), ('mit status', 'aktiv')]
    # old revisions can still be checked out
    assert checkout(parcels, 1) == [(1, 'r1')] + [(i, f'P{i}') for i in range(2, 6)]


def test_alter_drop_column(parcels):
    make_history(parcels)
    alter(parcels, 'DROP COLUMN flaeche')
    assert parcels.val("""SELECT count(*) FROM information_schema.columns
                            WHERE table_schema = 'versions'
                              AND table_name = 'public_parzellen_version_log'
                              AND column_name = 'flaeche'""") == 0
    assert head_equals_table(parcels)
    parcels.run("UPDATE parzellen_version SET name = 'ohne flaeche' WHERE id = 1", user='user2')
    assert commit(parcels, 'user2') == []


def test_alter_rename_column_keeps_history(parcels):
    make_history(parcels)
    alter(parcels, 'RENAME COLUMN name TO bezeichnung')
    assert parcels.rows(f'SELECT bezeichnung FROM {LOG} WHERE id = 1 ORDER BY revision') == \
        [('P1',), ('r1',), ('r3',)]
    assert parcels.val('SELECT bezeichnung FROM parzellen_version WHERE id = 1', user='user1') == 'r3'
    assert head_equals_table(parcels)


def test_alter_rename_primary_key_and_geometry(parcels):
    alter(parcels, 'RENAME COLUMN id TO fid')
    alter(parcels, 'RENAME COLUMN geom TO the_geom')
    assert parcels.rows("""SELECT version_view_pkey, version_view_geometry_column
                             FROM versions.version_tables""") == [('fid', 'the_geom')]
    parcels.run("UPDATE parzellen_version SET name = 'x' WHERE fid = 2", user='user1')
    parcels.run("INSERT INTO parzellen_version (name) VALUES ('neu')", user='user1')
    assert commit(parcels, 'user1') == []
    assert parcels.val("SELECT fid FROM parzellen WHERE name = 'neu'") == 6


def test_alter_type_with_using(parcels):
    make_history(parcels)
    parcels.run("UPDATE parzellen_version SET flaeche = 12.6 WHERE id = 1", user='user1')
    commit(parcels, 'user1')
    alter(parcels, 'ALTER COLUMN flaeche TYPE integer USING round(flaeche * 10)')
    assert parcels.val('SELECT flaeche FROM parzellen WHERE id = 1') == 126
    assert head_equals_table(parcels)
    # history is converted with a plain cast
    assert parcels.val(f'SELECT flaeche FROM {LOG} WHERE id = 1 AND revision = 0') == 10
    assert parcels.val("""SELECT data_type FROM information_schema.columns
                            WHERE table_name = 'public_parzellen_version_log'
                              AND column_name = 'flaeche'""") == 'integer'


def test_alter_add_serial_column(parcels):
    alter(parcels, 'ADD COLUMN lauf serial')
    parcels.run("INSERT INTO parzellen_version (name) VALUES ('n')", user='user1')
    assert parcels.val("SELECT lauf FROM parzellen_version WHERE name = 'n'", user='user1') == 6
    assert commit(parcels, 'user1') == []


def test_alter_is_tagged(parcels):
    alter(parcels, 'ADD COLUMN bemerkung text')
    assert parcels.val("SELECT tag_text FROM versions.version_tags WHERE tag_text LIKE 'schema%'") == \
        'schema change: ADD COLUMN bemerkung text'


def test_alter_needs_clean_sandboxes(parcels):
    parcels.run("UPDATE parzellen_version SET name = 'x' WHERE id = 1", user='user2')
    with pytest.raises(psycopg2.Error, match='uncommitted changes of: user2'):
        alter(parcels, 'ADD COLUMN x int')
    assert parcels.val("SELECT to_regclass('public.parzellen_version')") is not None


def test_alter_only_owner(parcels):
    with pytest.raises(errors.InsufficientPrivilege):
        alter(parcels, 'ADD COLUMN x int', user='user1')


def test_alter_failure_changes_nothing(parcels):
    with pytest.raises(psycopg2.Error):
        alter(parcels, 'ADD COLUMN name text')          # exists already
    assert parcels.val("SELECT to_regclass('public.parzellen_version')") is not None
    assert parcels.val("SELECT to_regclass('public.parzellen_version_time')") is not None
    parcels.run("UPDATE parzellen_version SET name = 'still works' WHERE id = 1", user='user1')
    assert commit(parcels, 'user1') == []


def test_alter_rejects_table_rename_and_reserved_names(parcels):
    with pytest.raises(psycopg2.Error, match='not supported'):
        alter(parcels, 'RENAME TO andere')
    with pytest.raises(psycopg2.Error, match='reserved'):
        alter(parcels, 'ADD COLUMN revision int')
    assert parcels.val("SELECT to_regclass('public.parzellen')") is not None


# ---------------------------------------------------------------------------
# database encodings
# ---------------------------------------------------------------------------
def test_latin1_database_with_plugin_connection():
    """Install and edit in a LATIN1 database through the plugin's DbObj."""
    import sys
    import uuid
    from conftest import ROOT, Db, connect, create_parcels, setup_roles
    sys.path.insert(0, ROOT)
    from dbtools.dbtools import DbObj

    name = 'pgvs_latin1_' + uuid.uuid4().hex[:6]
    admin = connect('postgres')
    with admin.cursor() as cur:
        cur.execute(f"CREATE DATABASE {name} ENCODING 'LATIN1' LC_COLLATE 'C' LC_CTYPE 'C' TEMPLATE template0")
    try:
        plugin_db = DbObj(dbname=name)
        plugin_db.execute('CREATE EXTENSION postgis')
        with open(INSTALL_SQL, encoding='utf-8') as f:
            plugin_db.execute(f.read())
        test_db = Db(name)
        setup_roles(test_db)
        create_parcels(test_db)
        test_db.run("SELECT versions.pgvsinit('public.parzellen')", user='admin1')
        # umlauts through the plugin connection (UTF8 client, LATIN1 server)
        plugin_db.execute("UPDATE parzellen_version SET name = 'Gebäude Süd' WHERE id = 1")
        plugin_db.query("SELECT * FROM versions.pgvscommit('public.parzellen', 'Änderung')")
        assert plugin_db.value('SELECT name FROM parzellen WHERE id = 1') == 'Gebäude Süd'
        assert plugin_db.value("SELECT logmsg FROM versions.pgvslogview('public.parzellen') LIMIT 1") == \
            'Änderung'
        plugin_db.close()
        test_db.close()
    finally:
        with admin.cursor() as cur:
            cur.execute(f'DROP DATABASE {name} WITH (FORCE)')
        admin.close()
