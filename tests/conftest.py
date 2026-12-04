"""
Test fixtures for the pgvs database part.

The tests need a PostgreSQL server with PostGIS where the connecting
superuser may create databases and roles. Configure with the usual libpq
environment variables (PGHOST, PGPORT, PGUSER, PGPASSWORD). Logins for
the test roles user1/user2/admin1/proxy1 must work without password
(trust) or via ~/.pgpass.

    PGHOST=localhost PGUSER=postgres pytest tests
"""
import os
import uuid

import psycopg2
import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
INSTALL_SQL = os.path.join(ROOT, 'sql', 'pgvs_install.sql')
LEGACY_SQL = os.path.join(HERE, 'legacy', 'pgvs_2_1_22.sql')

USERS = ('user1', 'user2', 'admin1', 'proxy1')


def connect(dbname, user=None):
    params = {'dbname': dbname}
    if user:
        params['user'] = user
    conn = psycopg2.connect(**params)
    conn.autocommit = True
    return conn


class Db:
    """Small helper: one autocommit connection per role."""

    def __init__(self, name):
        self.name = name
        self._conns = {}

    def conn(self, user=None):
        key = user or '__super__'
        if key not in self._conns:
            self._conns[key] = connect(self.name, user)
        return self._conns[key]

    def run(self, sql, params=None, user=None):
        with self.conn(user).cursor() as cur:
            cur.execute(sql, params)

    def rows(self, sql, params=None, user=None):
        with self.conn(user).cursor() as cur:
            cur.execute(sql, params)
            return cur.fetchall()

    def val(self, sql, params=None, user=None):
        r = self.rows(sql, params, user)
        return r[0][0] if r else None

    def close(self):
        for c in self._conns.values():
            c.close()


@pytest.fixture(scope='session', autouse=True)
def roles():
    conn = connect('postgres')
    with conn.cursor() as cur:
        for u in USERS:
            cur.execute("SELECT 1 FROM pg_roles WHERE rolname = %s", (u,))
            if not cur.fetchone():
                cur.execute(f'CREATE ROLE {u} LOGIN')
    conn.close()


def _new_db(install):
    name = 'pgvs_test_' + uuid.uuid4().hex[:8]
    admin = connect('postgres')
    with admin.cursor() as cur:
        cur.execute(f'CREATE DATABASE {name}')
    admin.close()
    db = Db(name)
    db.run('CREATE EXTENSION postgis')
    if install:
        with open(install) as f:
            db.run(f.read())
    return db


def _drop_db(db):
    db.close()
    admin = connect('postgres')
    with admin.cursor() as cur:
        cur.execute(f'DROP DATABASE {db.name} WITH (FORCE)')
    admin.close()


def setup_roles(db):
    # role memberships are cluster wide: start from a clean state
    for u in USERS:
        db.run(f"""
            DO $$ BEGIN
                IF pg_has_role('{u}', 'versions', 'MEMBER') THEN REVOKE versions FROM {u}; END IF;
                IF pg_has_role('{u}', 'pgvs_proxy', 'MEMBER') THEN REVOKE pgvs_proxy FROM {u}; END IF;
            END $$""")
    db.run("""
        GRANT pgvs_editor TO user1, user2, proxy1, admin1;
        GRANT pgvs_proxy TO proxy1;
        GRANT CREATE, USAGE ON SCHEMA public TO admin1;
        GRANT CREATE, USAGE ON SCHEMA public TO versions;
    """)


def create_parcels(db, owner='admin1', n=5, table='parzellen', extra=''):
    db.run(f"""
        CREATE TABLE public.{table} (
            id serial PRIMARY KEY,
            name text,
            flaeche numeric,
            geom geometry(Polygon, 2056) {extra});
        INSERT INTO public.{table} (name, flaeche, geom)
        SELECT 'P' || g, g * 10,
               ST_Buffer(ST_MakePoint(2600000 + g * 100, 1200000), 20)::geometry(Polygon, 2056)
          FROM generate_series(1, {n}) g;
        ALTER TABLE public.{table} OWNER TO {owner};
    """)


@pytest.fixture
def db():
    d = _new_db(INSTALL_SQL)
    setup_roles(d)
    yield d
    _drop_db(d)


@pytest.fixture
def parcels(db):
    """Versioned table public.parzellen with 5 objects, owner admin1."""
    create_parcels(db)
    assert db.val("SELECT versions.pgvsinit('public.parzellen')", user='admin1') is True
    return db


@pytest.fixture
def legacy_db():
    d = _new_db(LEGACY_SQL)
    yield d
    _drop_db(d)
