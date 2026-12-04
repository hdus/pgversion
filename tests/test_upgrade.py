"""Upgrade of a pgvs 2.1.22 database (plugin 3.6.4) to pgvs 3."""
from conftest import INSTALL_SQL, USERS, create_parcels

LOG = 'versions.public_parzellen_version_log'


def legacy_commit(db, user, msg):
    return db.rows("SELECT * FROM versions.pgvscommit('public.parzellen', %s)", (msg,), user=user)


def build_legacy_history(db):
    """2.x model: editors are members of the owner role 'versions'."""
    for u in USERS:
        db.run(f"""DO $$ BEGIN
                     IF pg_has_role('{u}', 'pgvs_proxy', 'MEMBER') THEN REVOKE pgvs_proxy FROM {u}; END IF;
                   EXCEPTION WHEN undefined_object THEN NULL; END $$""")
    db.run("""
        GRANT versions TO user1, user2;
        GRANT USAGE, CREATE ON SCHEMA public TO versions;
    """)
    create_parcels(db, owner='versions')
    db.run("SELECT versions.pgvsinit('public.parzellen')", user='user1')

    db.run("UPDATE parzellen_version SET name = 'r1' WHERE id = 1", user='user1')
    legacy_commit(db, 'user1', 'rev1')
    db.run('DELETE FROM parzellen_version WHERE id = 2', user='user2')
    db.run("""INSERT INTO parzellen_version (name, flaeche) VALUES ('neu', 1)""", user='user2')
    legacy_commit(db, 'user2', 'rev2')
    db.run("UPDATE parzellen_version SET name = 'r3' WHERE id = 1", user='user1')
    legacy_commit(db, 'user1', 'rev3')
    # uncommitted work of both users
    db.run("UPDATE parzellen_version SET name = 'pending2' WHERE id = 3", user='user2')
    db.run("UPDATE parzellen_version SET name = 'pending1' WHERE id = 4", user='user1')


def state(db, rev):
    return db.rows('SELECT id, name FROM versions.pgvscheckout(NULL::public.parzellen, %s) ORDER BY id',
                   (rev,), user='user1')


def test_upgrade_keeps_history_and_pending_work(legacy_db):
    db = legacy_db
    build_legacy_history(db)
    assert db.val('SELECT versions.pgvsrevision()') == '2.1.22'
    table_before = db.rows('SELECT id, name FROM parzellen ORDER BY id')
    # expected states per revision, written down by hand (the 2.x
    # checkout is not trusted here)
    expected = {
        0: [(1, 'P1'), (2, 'P2'), (3, 'P3'), (4, 'P4'), (5, 'P5')],
        1: [(1, 'r1'), (2, 'P2'), (3, 'P3'), (4, 'P4'), (5, 'P5')],
        2: [(1, 'r1'), (3, 'P3'), (4, 'P4'), (5, 'P5'), (6, 'neu')],
        3: [(1, 'r3'), (3, 'P3'), (4, 'P4'), (5, 'P5'), (6, 'neu')],
    }
    assert table_before == expected[3]

    with open(INSTALL_SQL) as f:
        db.run(f.read())

    assert db.val('SELECT versions.pgvsrevision()') == '3.0.0'
    assert db.val('SELECT head_revision FROM versions.version_tables') == 3
    assert [r[0] for r in db.rows("SELECT revision FROM versions.pgvslogview('public.parzellen')")] == \
        [3, 2, 1, 0]
    for rev, rows in expected.items():
        assert state(db, rev) == rows, rev
    assert db.rows('SELECT id, name FROM parzellen ORDER BY id') == table_before

    # pending work survived and is still private
    assert db.val('SELECT name FROM parzellen_version WHERE id = 3', user='user2') == 'pending2'
    assert db.val('SELECT name FROM parzellen_version WHERE id = 3', user='user1') == 'P3'
    assert db.val('SELECT name FROM parzellen_version WHERE id = 4', user='user1') == 'pending1'

    # and can be committed
    assert legacy_commit(db, 'user2', 'after upgrade') == []
    assert db.val('SELECT name FROM parzellen WHERE id = 3') == 'pending2'
    assert legacy_commit(db, 'user1', 'after upgrade 2') == []
    assert db.val('SELECT head_revision FROM versions.version_tables') == 5

    # time view: one valid state per object at any moment
    assert db.val("""
        SELECT count(*) FROM public.parzellen_version_time a
          JOIN public.parzellen_version_time b
            ON a.id = b.id AND a.rownum < b.rownum
           AND a.start_time < b.end_time AND b.start_time < a.end_time""", user='user1') == 0

    # new objects do not collide with keys handed out by 2.x
    db.run("INSERT INTO parzellen_version (name) VALUES ('nach upgrade')", user='user1')
    assert db.val("SELECT id FROM parzellen_version WHERE name = 'nach upgrade'", user='user1') == 7
    assert legacy_commit(db, 'user1', 'insert') == []

    # public access of 2.x is gone
    assert db.val("""SELECT count(*) FROM information_schema.role_table_grants
                      WHERE table_name = 'parzellen_version' AND grantee = 'PUBLIC'""") == 0


def test_upgrade_detects_conflicts_of_pending_work(legacy_db):
    db = legacy_db
    build_legacy_history(db)
    with open(INSTALL_SQL) as f:
        db.run(f.read())
    # user2 changes the object user1 has been editing since before the upgrade
    db.run("UPDATE parzellen_version SET flaeche = 0 WHERE id = 4", user='user2')
    assert legacy_commit(db, 'user2', 'x') == []
    conflicts = legacy_commit(db, 'user1', 'y')
    assert [(c[0], c[5]) for c in conflicts] == [(4, 'user2')]


def test_upgrade_twice(legacy_db):
    db = legacy_db
    build_legacy_history(db)
    with open(INSTALL_SQL) as f:
        sql = f.read()
    db.run(sql)
    db.run(sql)
    assert db.val('SELECT head_revision FROM versions.version_tables') == 3
    assert state(db, 2)[-1] == (6, 'neu')
