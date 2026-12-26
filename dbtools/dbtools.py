# -*- coding: utf-8 -*-
"""
/***************************************************************************
PgVersion database access
                             -------------------
begin                : 2013-02-02
copyright            : (C) 2013-2026 by Dr. Horst Duester
email                : horst.duester@kappasys.ch
 ***************************************************************************/

/***************************************************************************
 *                                                                         *
 *   This program is free software; you can redistribute it and/or modify  *
 *   it under the terms of the GNU General Public License as published by  *
 *   the Free Software Foundation; either version 2 of the License, or     *
 *   (at your option) any later version.                                   *
 *                                                                         *
 ***************************************************************************/

Thin wrapper around psycopg2. Every statement runs in autocommit mode
(each pgvs function call is its own transaction) unless a block
runs in transaction(). Values are always
passed as parameters, identifiers through psycopg2.sql.
"""
from contextlib import contextmanager

try:
    import psycopg2
    import psycopg2.extensions
    import psycopg2.extras
    from psycopg2 import sql
    from psycopg2.extras import execute_values
except ImportError:  # pragma: no cover - depends on the QGIS installation
    psycopg2 = None
    sql = None
    execute_values = None


class DbError(Exception):
    """Error of a database operation, with a readable message."""

    def __init__(self, message, pgcode=None):
        super().__init__(message)
        self.pgcode = pgcode


def quote_ident(name):
    """Quote an identifier like PostgreSQL's quote_ident (always quoted)."""
    return '"' + str(name).replace('"', '""') + '"'


def qualified_name(schema, table):
    """'"schema"."table"' - the form pgvs functions accept for any name."""
    return quote_ident(schema) + '.' + quote_ident(table)


def _message(error):
    if psycopg2 is not None and isinstance(error, psycopg2.Error):
        text = (error.pgerror or str(error)).strip()
        if text.startswith('ERROR:'):
            text = text[len('ERROR:'):].strip()
        return text
    return str(error)


class DbObj:
    """One PostgreSQL connection.

    Either pass a libpq connection string (dsn), e.g. from
    QgsDataSourceUri.connectionInfo(True), or single parameters.
    """

    def __init__(self, dsn=None, service=None, hostname=None, port=None,
                 dbname=None, username=None, password=None, connect_timeout=None):
        if psycopg2 is None:
            raise DbError('The Python module psycopg2 is missing. '
                          'Please install it for the Python of QGIS.')
        self.service = service or ''
        params = {
            'service': service,
            'host': hostname,
            'port': port,
            'dbname': dbname,
            'user': username,
            'password': password,
            'connect_timeout': connect_timeout,
        }
        params = {k: v for k, v in params.items() if v not in (None, '')}
        try:
            if dsn:
                self.conn = psycopg2.connect(dsn, **params)
            else:
                self.conn = psycopg2.connect(**params)
        except psycopg2.Error as e:
            raise DbError(_message(e), getattr(e, 'pgcode', None)) from e
        self.conn.autocommit = True
        # Python strings are unicode: talk UTF8 with the server, it converts
        # to the database encoding (e.g. LATIN1)
        self.conn.set_client_encoding('UTF8')

    # -----------------------------------------------------------------
    # statements
    # -----------------------------------------------------------------
    def _fail(self, error):
        """Leave no aborted transaction behind (e.g. a failed script with
        its own BEGIN) and turn the error into a DbError."""
        try:
            if self.conn.info.transaction_status != psycopg2.extensions.TRANSACTION_STATUS_IDLE:
                with self.conn.cursor() as cur:
                    cur.execute('ROLLBACK')
        except psycopg2.Error:
            pass
        return DbError(_message(error), getattr(error, 'pgcode', None))

    def _cursor(self):
        if self.conn is None or self.conn.closed:
            raise DbError('The database connection is closed.')
        return self.conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)

    def query(self, statement, params=None):
        """All rows as list of dicts (column name -> value)."""
        try:
            with self._cursor() as cur:
                cur.execute(statement, params)
                if cur.description is None:
                    return []
                return [dict(r) for r in cur.fetchall()]
        except psycopg2.Error as e:
            raise self._fail(e) from e

    def row(self, statement, params=None):
        """First row as dict or None."""
        rows = self.query(statement, params)
        return rows[0] if rows else None

    def value(self, statement, params=None):
        """First column of the first row or None."""
        r = self.row(statement, params)
        return next(iter(r.values())) if r else None

    def execute(self, statement, params=None):
        """Statement without result. Returns the NOTICE messages."""
        try:
            del self.conn.notices[:]
            with self._cursor() as cur:
                cur.execute(statement, params)
            return [n.strip() for n in self.conn.notices]
        except psycopg2.Error as e:
            raise self._fail(e) from e

    @contextmanager
    def transaction(self):
        """Run the statements of the block in one transaction: all or
        nothing. The connection stays in autocommit mode otherwise."""
        self.execute('BEGIN')
        try:
            yield self
        except BaseException:
            try:
                with self.conn.cursor() as cur:
                    cur.execute('ROLLBACK')
            except psycopg2.Error:
                pass
            raise
        self.execute('COMMIT')

    def columns(self, statement, params=None):
        """Column names of a query result in order."""
        try:
            with self._cursor() as cur:
                cur.execute(statement, params)
                return [d[0] for d in cur.description or []]
        except psycopg2.Error as e:
            raise self._fail(e) from e

    # -----------------------------------------------------------------
    # catalog helpers
    # -----------------------------------------------------------------
    def table_exists(self, schema, table):
        return self.value('SELECT to_regclass(%s) IS NOT NULL',
                          (qualified_name(schema, table),)) is True

    def pgvs_installed(self):
        return self.value("SELECT to_regclass('versions.version_tables') IS NOT NULL") is True

    # -----------------------------------------------------------------
    # connection properties
    # -----------------------------------------------------------------
    def _dsn(self, key):
        return self.conn.get_dsn_parameters().get(key, '')

    def dbUser(self):
        return self.value('SELECT session_user')

    def dbName(self):
        return self._dsn('dbname')

    def dbHost(self):
        return self._dsn('host')

    def dbPort(self):
        return self._dsn('port')

    def dbService(self):
        return self.service

    def cancel(self):
        """Cancel the statement running on this connection (thread safe)."""
        try:
            if self.conn is not None and not self.conn.closed:
                self.conn.cancel()
        except psycopg2.Error:
            pass

    def close(self):
        if self.conn is not None and not self.conn.closed:
            self.conn.close()
