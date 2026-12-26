# -*- coding: utf-8 -*-
"""
/***************************************************************************
Tools for Database Management
-------------------------------------------------------------------------------
begin                : 2010-07-31
copyright            : (C) 2010-2026 by Dr. Horst Duester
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
"""
import os
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import datetime

from qgis.core import (
    Qgis,
    QgsCredentials,
    QgsDataSourceUri,
    QgsFeature,
    QgsProject,
    QgsSettings,
    QgsVectorLayer,
)
from qgis.PyQt.QtCore import QObject, Qt
from qgis.PyQt.QtWidgets import QApplication, QMessageBox

from .dbtools.dbtools import DbError, DbObj, qualified_name, quote_ident, sql
from .forms.dbVersionCheck import DbVersionCheckDialog

PGVS_REVISION = '3.0.0'
PLUGIN_PATH = os.path.dirname(os.path.abspath(__file__))
INSTALL_SQL = os.path.join(PLUGIN_PATH, 'sql', 'pgvs_install.sql')


def icon_path(name):
    """Icons are loaded from files: no compiled Qt resources, so the
    plugin runs with Qt5 (QGIS 3) and Qt6 (QGIS 4)."""
    return os.path.join(PLUGIN_PATH, 'icons', name)


# log columns that are not shown in the conflict table
_INTERNAL_COLUMNS = ('action', 'systime', 'commit', 'base_revision', 'rev_to')


@dataclass
class VersionedTable:
    """A table under pgvs versioning (row of versions.version_tables)."""
    version_table_id: int
    schema: str
    table: str
    view: str
    pkey: str
    geom: str

    @property
    def name(self):
        """Argument for the pgvs functions."""
        return qualified_name(self.schema, self.table)

    @property
    def log(self):
        """Log table as psycopg2 identifier."""
        return sql.Identifier('versions', f'{self.schema}_{self.table}_version_log')

    @property
    def log_name(self):
        return f'{self.schema}_{self.table}_version_log'


@dataclass
class ConflictVersion:
    """One version of an object in conflict."""
    user: str
    systime: int            # ms since epoch
    revision: int           # None for a pending (uncommitted) version
    deleted: bool
    values: dict            # attribute name -> value (no key, no geometry)
    wkt: str = None

    @property
    def time(self):
        if self.systime is None:
            return ''
        return datetime.fromtimestamp(float(self.systime) / 1000.0).strftime('%x %H:%M')


@dataclass
class Conflict:
    """An object changed by the editor and, since then, by somebody else."""
    key: int
    pkey: str
    base_revision: int
    base: ConflictVersion   # state the editor started from
    mine: ConflictVersion   # the editor's pending version
    theirs: ConflictVersion  # latest committed version of the other editor

    def attributes(self):
        """Attribute names in table order."""
        for version in (self.base, self.mine, self.theirs):
            if version is not None:
                return list(version.values)
        return []

    @staticmethod
    def _changed(version, base, getter):
        if version is None or base is None:
            return True
        if version.deleted:
            return True
        return getter(version) != getter(base)

    def mine_changed(self, name):
        return self._changed(self.mine, self.base, lambda v: v.values.get(name))

    def theirs_changed(self, name):
        return self._changed(self.theirs, self.base, lambda v: v.values.get(name))

    def mine_changed_geometry(self):
        return self._changed(self.mine, self.base, lambda v: v.wkt)

    def theirs_changed_geometry(self):
        return self._changed(self.theirs, self.base, lambda v: v.wkt)


@dataclass
class KeyProblem:
    """Why a table cannot be versioned, with the SQL that fixes it."""
    message: str
    fix: str = None


@contextmanager
def wait_cursor():
    QApplication.setOverrideCursor(Qt.CursorShape.WaitCursor)
    try:
        yield
    finally:
        QApplication.restoreOverrideCursor()


def as_tuple(revision):
    try:
        return tuple(int(x) for x in str(revision).split('.'))
    except ValueError:
        return (0,)


class PgVersionTools(QObject):

    def __init__(self, parent):
        QObject.__init__(self, parent)
        self.pgvsRevision = PGVS_REVISION
        self.parent = parent
        self.iface = parent.iface
        self._dbs = {}
        self._failed = {}       # connection key -> error of the last attempt
        self.vsCheck = None

    # -----------------------------------------------------------------
    # connections
    # -----------------------------------------------------------------
    def db_for_uri(self, uri, background=False):
        """Cached connection for a QgsDataSourceUri.

        Handles pg_service, QGIS authentication configurations and asks
        for missing credentials like QGIS does.

        background: the plugin looks at a layer on its own, without an
        action of the user. A database that could not be reached before is
        not tried again then, and the user is told only once.
        """
        key = uri.connectionInfo(False)
        db = self._dbs.get(key)
        if db is not None and not db.conn.closed:
            return db
        if background and key in self._failed:
            raise DbError(self._failed[key])

        try:
            try:
                db = self._connect(uri)
            except DbError as error:
                if uri.authConfigId():
                    raise
                db = self._ask_credentials(uri, str(error))
        except DbError as error:
            self._failed[key] = str(error)
            if background:
                self._report_unreachable(uri, error)
            raise
        self._failed.pop(key, None)
        self._dbs[key] = db
        return db

    @staticmethod
    def _connect(uri):
        # same timeout as QGIS itself; a pg_service may define its own
        timeout = None if uri.service() else QgsSettings().value(
            'PostgreSQL/default_timeout', 30, type=int)
        return DbObj(dsn=uri.connectionInfo(True), service=uri.service() or None,
                     connect_timeout=timeout)

    def _report_unreachable(self, uri, error):
        self.iface.messageBar().pushMessage('PgVersion', self.tr(
            'No connection to database {0}. Versioning is not available for its layers, '
            'reload the project to try again. Error: {1}').format(
                uri.database() or uri.service(), error), Qgis.MessageLevel.Warning, 0)

    def forget_failures(self):
        """Try unreachable databases again (new project)."""
        self._failed.clear()

    def _ask_credentials(self, uri, message):
        realm = uri.connectionInfo(False)
        user, password = uri.username(), uri.password()
        while True:
            ok, user, password = QgsCredentials.instance().get(realm, user, password, message)
            if not ok:
                raise DbError(self.tr('No database connection established.') + '\n' + message.strip())
            uri.setUsername(user)
            uri.setPassword(password)
            try:
                db = self._connect(uri)
            except DbError as error:
                message = str(error)
                continue
            QgsCredentials.instance().put(realm, user, password)
            return db

    def layerDB(self, connectionName, layer, background=False):
        """Connection of a layer (None for non-PostgreSQL layers)."""
        if not self.is_postgres(layer):
            return None
        return self.db_for_uri(QgsDataSourceUri(layer.source()), background)

    def close_all(self):
        for db in self._dbs.values():
            db.close()
        self._dbs.clear()

    # -----------------------------------------------------------------
    # layer properties
    # -----------------------------------------------------------------
    @staticmethod
    def is_postgres(layer):
        return (layer is not None
                and layer.type() == Qgis.LayerType.Vector
                and layer.dataProvider() is not None
                and layer.dataProvider().name() == 'postgres')

    @staticmethod
    def layer_uri(layer):
        return QgsDataSourceUri(layer.source())

    def layerSchema(self, layer):
        return self.layer_uri(layer).schema() or 'public'

    def layerTable(self, layer):
        return self.layer_uri(layer).table()

    def layerGeomCol(self, layer):
        return self.layer_uri(layer).geometryColumn()

    def layerKeyCol(self, layer):
        return self.layer_uri(layer).keyColumn()

    # -----------------------------------------------------------------
    # pgvs metadata
    # -----------------------------------------------------------------
    def versioned_table(self, layer, background=False):
        """VersionedTable of a layer showing a *_version view or the
        versioned table itself, else None (also without connection)."""
        try:
            return self._find_versioned_table(layer, background)
        except DbError:
            return None

    def _find_versioned_table(self, layer, background):
        if not self.is_postgres(layer):
            return None
        table = self.layerTable(layer)
        if not table or table.lstrip().startswith('('):     # query layer (checkout, diff)
            return None
        db = self.layerDB('versioned_table', layer, background)
        if not db.pgvs_installed():
            return None
        row = db.row("""
            SELECT version_table_id, version_table_schema, version_table_name,
                   version_view_name, version_view_pkey, version_view_geometry_column
              FROM versions.version_tables
             WHERE (version_view_schema = %(s)s AND version_view_name = %(t)s)
                OR (version_table_schema = %(s)s AND version_table_name = %(t)s)""",
                     {'s': self.layerSchema(layer), 't': table})
        if row is None:
            return None
        return VersionedTable(row['version_table_id'], row['version_table_schema'],
                              row['version_table_name'], row['version_view_name'],
                              row['version_view_pkey'], row['version_view_geometry_column'])

    def hasVersion(self, layer, background=False):
        """True if the layer shows a *_version view of pgvs."""
        vt = self.versioned_table(layer, background)
        return vt is not None and self.layerTable(layer) == vt.view

    def versionExists(self, layer):
        """True if the table of the layer is versioned already."""
        return self.versioned_table(layer) is not None

    def key_problem(self, layer):
        """None if the table of the layer has what pgvs needs as primary
        key (one integer column fed by a sequence), otherwise a
        KeyProblem with the reason and, where possible, the SQL fix."""
        db = self.layerDB('key_problem', layer)
        if db is None:
            return KeyProblem(self.tr('The layer is not a PostgreSQL layer.'))
        schema, table = self.layerSchema(layer), self.layerTable(layer)
        name = qualified_name(schema, table)
        kind = db.value("SELECT relkind FROM pg_class WHERE oid = to_regclass(%s)", (name,))
        if kind is None:
            return KeyProblem(self.tr('Table {0} was not found.').format(name))
        if kind not in ('r', 'p'):
            return KeyProblem(self.tr('{0} is a view or another kind of relation, not a table. '
                                      'Only tables can be versioned.').format(name))

        keys = db.query("""
            SELECT a.attname AS col,
                   format_type(a.atttypid, a.atttypmod) AS type,
                   a.atttypid IN ('int2'::regtype, 'int4'::regtype, 'int8'::regtype) AS is_int,
                   a.attidentity <> '' OR pg_get_expr(d.adbin, d.adrelid) LIKE 'nextval(%%' AS has_seq
              FROM pg_index i
              JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY (i.indkey)
              LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
             WHERE i.indrelid = to_regclass(%s) AND i.indisprimary""", (name,))

        if not keys:
            return KeyProblem(
                self.tr('Table {0} has no primary key.\n\n'
                        'pgvs needs a primary key on one integer column fed by a sequence. '
                        'A new key column pgvs_id can be added.').format(name),
                sql.SQL('ALTER TABLE {} ADD COLUMN pgvs_id integer '
                        'GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY;').format(
                    sql.Identifier(schema, table)).as_string(db.conn))
        if len(keys) > 1:
            return KeyProblem(self.tr(
                'Table {0} has a primary key over several columns ({1}).\n\n'
                'pgvs needs a primary key on one integer column fed by a sequence.'
            ).format(name, ', '.join(k['col'] for k in keys)))
        key = keys[0]
        col = quote_ident(key['col'])
        if not key['is_int']:
            return KeyProblem(self.tr(
                'The primary key {0}.{1} is of type {2}.\n\n'
                'pgvs needs a primary key on one integer column fed by a sequence.'
            ).format(name, col, key['type']))
        if not key['has_seq']:
            return KeyProblem(
                self.tr('The primary key {0}.{1} has no sequence (serial or identity), '
                        'so new objects get no key. An identity can be added to the column; '
                        'it continues after the highest existing key.').format(name, col),
                sql.SQL('ALTER TABLE {tbl} ALTER COLUMN {col} ADD GENERATED BY DEFAULT AS IDENTITY;\n'
                        'SELECT setval(pg_get_serial_sequence({tbl_name}, {col_name}), max({col})) '
                        'FROM {tbl};').format(
                    tbl=sql.Identifier(schema, table), col=sql.Identifier(key['col']),
                    tbl_name=sql.Literal(name), col_name=sql.Literal(key['col'])).as_string(db.conn))
        return None

    def hasSerial(self, layer):
        """Primary key with sequence (serial, identity or DEFAULT nextval)."""
        return self.key_problem(layer) is None

    def isModified(self, layer):
        """True if the current user has uncommitted changes in the layer,
        None if the database cannot tell."""
        try:
            vt = self._find_versioned_table(layer, True)
            if vt is None:
                return False
            return self.layerDB('isModified', layer, True).value(
                sql.SQL('SELECT EXISTS (SELECT 1 FROM {} '
                        'WHERE NOT commit AND project = versions.pgvs_user())').format(vt.log)) is True
        except DbError:
            return None

    def setModified(self, layer_ids):
        """Mark versioned layers with uncommitted changes with '(modified)'."""
        for layer_id in set(layer_ids):
            layer = QgsProject.instance().mapLayer(layer_id)
            if layer is None:
                continue
            modified = self.isModified(layer)
            if modified is None:        # no connection: keep the mark as it is
                continue
            name = layer.name().replace(' (modified)', '')
            layer.setName(name + ' (modified)' if modified else name)

    def vectorLayerExists(self, name):
        return any(layer.type() == Qgis.LayerType.Vector
                   and layer.name() == name and layer.isValid()
                   for layer in QgsProject.instance().mapLayers().values())

    def layerRepaint(self):
        for layer in self.iface.mapCanvas().layers():
            layer.triggerRepaint()

    # -----------------------------------------------------------------
    # conflicts
    # -----------------------------------------------------------------
    def conflicts(self, layer):
        """Rows of versions.pgvscheck for the table of the layer."""
        vt = self.versioned_table(layer)
        if vt is None:
            return []
        return self.layerDB('conflicts', layer).query(
            'SELECT * FROM versions.pgvscheck(%s) ORDER BY objectkey', (vt.name,))

    def has_conflicts(self, layer):
        return bool(self.conflicts(layer))

    def conflict_details(self, layer):
        """The conflicts of the layer as list of Conflict, each with the
        state the editor started from (base), the editor's pending version
        and the version committed by the other editor."""
        vt = self.versioned_table(layer)
        if vt is None:
            return []
        rows = self.conflicts(layer)
        if not rows:
            return []
        db = self.layerDB('conflict_details', layer)
        keys = [r['objectkey'] for r in rows]
        pk = sql.Identifier(vt.pkey)

        def wkt(alias):
            if not vt.geom:
                return sql.SQL('NULL::text AS pgvs_wkt')
            return sql.SQL('ST_AsText({}) AS pgvs_wkt').format(sql.Identifier(alias, vt.geom))

        # the editor's pending versions and the versions of the others
        ids = [r['myversion_log_id'] for r in rows] + [r['conflict_version_log_id'] for r in rows]
        versions = {r['version_log_id']: r for r in db.query(
            sql.SQL('SELECT l.*, {} FROM {} l WHERE l.version_log_id = ANY(%s)').format(wkt('l'), vt.log),
            (ids,))}

        # revision each pending change is based on, and the state at it
        base_revisions = {r['k']: r['base'] for r in db.query(
            sql.SQL('SELECT {pk} AS k, min(base_revision) AS base FROM {log} '
                    'WHERE NOT commit AND project = versions.pgvs_user() AND {pk} = ANY(%s) '
                    'GROUP BY {pk}').format(pk=pk, log=vt.log), (keys,))}
        base = {r[vt.pkey]: r for r in db.query(sql.SQL("""
            SELECT DISTINCT ON (l.{pk}) l.*, {wkt}
              FROM {log} l
              JOIN unnest(%s::bigint[], %s::bigint[]) AS b(k, rev) ON b.k = l.{pk}
             WHERE l.commit AND l.action <> 'delete'
               AND l.revision <= b.rev AND (l.rev_to IS NULL OR l.rev_to > b.rev)
             ORDER BY l.{pk}, l.revision DESC, l.version_log_id DESC""").format(
            pk=pk, wkt=wkt('l'), log=vt.log),
            (list(base_revisions), list(base_revisions.values())))}

        hidden = set(_INTERNAL_COLUMNS) | {'project', 'revision', 'logmsg', 'version_log_id',
                                           'pgvs_wkt', vt.pkey, vt.geom}

        def version(row):
            if row is None:
                return None
            return ConflictVersion(
                user=(row['project'] or '').strip(),
                systime=row['systime'],
                revision=row['revision'] if row['commit'] else None,
                deleted=row['action'] == 'delete',
                values={k: v for k, v in row.items() if k not in hidden},
                wkt=row['pgvs_wkt'])

        return [Conflict(key=r['objectkey'],
                         pkey=vt.pkey,
                         base_revision=base_revisions.get(r['objectkey']),
                         base=version(base.get(r['objectkey'])),
                         mine=version(versions.get(r['myversion_log_id'])),
                         theirs=version(versions.get(r['conflict_version_log_id'])))
                for r in rows]

    def resolve_conflicts(self, layer, decisions):
        """Apply the decisions {objectkey: 'mine' | 'theirs'} in one
        transaction: 'mine' keeps the editor's version (rebased onto HEAD),
        'theirs' discards the editor's change of the object."""
        vt = self.versioned_table(layer)
        if vt is None or not decisions:
            return
        db = self.layerDB('resolve_conflicts', layer)
        editor = db.value('SELECT versions.pgvs_user()')
        others = {c['objectkey']: c['conflict_user'] for c in self.conflicts(layer)}
        with db.transaction():
            for key, choice in sorted(decisions.items()):
                if key not in others:
                    continue                    # resolved meanwhile
                target = editor if choice == 'mine' else others[key]
                db.execute('SELECT versions.pgvsmerge(%s, %s, %s)', (vt.name, key, target))

    # -----------------------------------------------------------------
    # memory layer
    # -----------------------------------------------------------------
    def create_memory_layer(self, layer, name):
        features = list(layer.getFeatures())
        if not features:
            self.iface.messageBar().pushMessage(
                'Warning', self.tr('No diffs to HEAD detected!'),
                level=Qgis.MessageLevel.Warning, duration=3)
            return None
        geometry = {
            Qgis.GeometryType.Point: 'MultiPoint',
            Qgis.GeometryType.Line: 'MultiLineString',
            Qgis.GeometryType.Polygon: 'MultiPolygon',
        }.get(layer.geometryType(), 'None')
        mem_layer = QgsVectorLayer('%s?crs=%s' % (geometry, layer.crs().authid()), name, 'memory')
        provider = mem_layer.dataProvider()
        provider.addAttributes(layer.fields().toList())
        mem_layer.updateFields()
        copies = []
        for feature in features:
            copy = QgsFeature(mem_layer.fields())
            copy.setGeometry(feature.geometry())
            copy.setAttributes(feature.attributes())
            copies.append(copy)
        provider.addFeatures(copies)
        mem_layer.updateExtents()
        return mem_layer

    # -----------------------------------------------------------------
    # revision of the database part
    # -----------------------------------------------------------------
    def check_PGVS_revision(self, db):
        """True if pgvs is installed in the expected revision. Otherwise
        offers installation or upgrade and returns False."""
        try:
            if not db.pgvs_installed():
                self.vsCheck = DbVersionCheckDialog(db, '', INSTALL_SQL, 'install',
                                                    on_success=self._after_install)
                self.vsCheck.messageTextEdit.setText(self.tr("""
pgvs is not installed in the selected DB.
Please contact your DB-administrator to install the DB-functions from the file:

%s

If you have appropriate DB permissions you can install the DB
functions directly with click on Install pgvs.""") % INSTALL_SQL)
                self.vsCheck.btnUpdate.setText(self.tr('Install pgvs'))
                self.vsCheck.show()
                return False

            db_revision = db.value('SELECT versions.pgvsrevision()')
        except DbError as error:
            QMessageBox.warning(None, self.tr('DB error'), str(error))
            return False

        if as_tuple(db_revision) < as_tuple(self.pgvsRevision):
            self.vsCheck = DbVersionCheckDialog(db, db_revision, INSTALL_SQL, 'upgrade',
                                                on_success=self._after_install)
            self.vsCheck.messageTextEdit.setText(self.tr("""
The Plugin expects pgvs revision %s but DB-functions of revision %s are installed.
Please contact your DB-administrator to upgrade the DB-functions from the file:

%s

If you have appropriate DB permissions you can update the DB directly with click on DB-Update.""") % (
                self.pgvsRevision, db_revision, INSTALL_SQL))
            self.vsCheck.btnUpdate.setText(self.tr('Upgrade pgvs to Revision %s') % self.pgvsRevision)
            self.vsCheck.show()
            return False

        if as_tuple(db_revision)[0] > as_tuple(self.pgvsRevision)[0]:
            QMessageBox.warning(
                None, self.tr('pgvs revision'),
                self.tr('The database uses pgvs revision {0}, this plugin supports {1}. '
                        'Please update the PgVersion plugin.').format(db_revision, self.pgvsRevision))
            return False
        return True

    def _after_install(self):
        """Refresh the state of the loaded layers after install/upgrade."""
        layer_list = getattr(self.parent, 'layer_list', None)
        if layer_list is not None:
            for layer in QgsProject.instance().mapLayers().values():
                self.parent.add_layer(layer)
            self.setModified(layer_list)

    def show_error(self, title, error):
        QMessageBox.warning(None, title, str(error))
