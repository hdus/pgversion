# -*- coding: utf-8 -*-
"""
/***************************************************************************
Plugin for the Postgres Versioning System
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
import threading
import time
import uuid

from qgis.core import (Qgis, QgsCoordinateTransform, QgsDataSourceUri, QgsFeatureRequest,
                       QgsProject)
from qgis.PyQt import uic
from qgis.PyQt.QtCore import QCoreApplication, QDate, QDateTime, QTime
from qgis.PyQt.QtWidgets import QDialog, QDialogButtonBox, QLabel, QMessageBox, QProgressBar

from ..dbtools.dbtools import DbError, execute_values, qualified_name, sql

FORM_CLASS, _ = uic.loadUiType(os.path.join(os.path.dirname(__file__), 'incrementalLayerUpdate.ui'))


class IncrementalLayerUpdateDialog(QDialog, FORM_CLASS):
    """Brings a versioned layer to the content of another layer.

    The differences become uncommitted changes of the current user
    (versions.pgvsincrementalupdate); the user commits them afterwards.
    Layers that are not in the same PostgreSQL database are imported
    batch by batch into a temporary table of the session first.
    """

    def __init__(self, parent):
        QDialog.__init__(self)
        self.setupUi(self)
        self.iface = parent.iface
        self.tools = parent.tools
        self.layer_list = parent.layer_list
        self.update_layer = self.iface.layerTreeView().selectedLayers()[0]
        self.versioned = self.tools.versioned_table(self.update_layer)

        excepted = [self.update_layer] + [
            layer for layer in QgsProject.instance().mapLayers().values()
            if layer.type() != Qgis.LayerType.Vector]
        self.mMapLayerComboBox.setExceptedLayerList(excepted)
        self.buttonBox.clicked.connect(self.handleButtonClick)

        self.progressBar = QProgressBar(self)
        self.progressBar.setRange(0, 100)
        self.statusLabel = QLabel(self)
        self.gridLayout.addWidget(self.statusLabel, 2, 0, 1, 2)
        self.gridLayout.addWidget(self.progressBar, 3, 0, 1, 2)
        self.progressBar.hide()
        self.statusLabel.hide()

        self.running = False
        self.cancelled = False
        self.db = None

    def handleButtonClick(self, button):
        role = self.buttonBox.buttonRole(button)
        if role == QDialogButtonBox.ButtonRole.ApplyRole:
            if not self.running:
                self.doApply()
        elif role == QDialogButtonBox.ButtonRole.RejectRole:
            if self.running:
                self.cancel()
            else:
                self.close()

    def closeEvent(self, event):
        if self.running:
            self.cancel()
            event.ignore()
        else:
            event.accept()

    def cancel(self):
        """Stop the running import or the comparison in the database."""
        self.cancelled = True
        self.statusLabel.setText(self.tr('Cancelling ...'))
        if self.db is not None:
            self.db.cancel()

    # -----------------------------------------------------------------
    # progress display
    # -----------------------------------------------------------------
    def _start(self):
        self.running = True
        self.cancelled = False
        self.mMapLayerComboBox.setEnabled(False)
        apply_button = self.buttonBox.button(QDialogButtonBox.StandardButton.Apply)
        if apply_button is not None:
            apply_button.setEnabled(False)
        self.progressBar.show()
        self.statusLabel.show()

    def _finish(self):
        self.running = False
        self.mMapLayerComboBox.setEnabled(True)
        apply_button = self.buttonBox.button(QDialogButtonBox.StandardButton.Apply)
        if apply_button is not None:
            apply_button.setEnabled(True)

    def _status(self, text, value=None):
        self.statusLabel.setText(text)
        if value is None:
            self.progressBar.setRange(0, 0)          # busy indicator
        else:
            self.progressBar.setRange(0, 100)
            self.progressBar.setValue(int(value))
        QCoreApplication.processEvents()

    def _same_database(self, layer):
        if not self.tools.is_postgres(layer):
            return False
        a = QgsDataSourceUri(layer.source())
        b = QgsDataSourceUri(self.update_layer.source())
        return (a.service(), a.host(), a.port(), a.database()) == \
               (b.service(), b.host(), b.port(), b.database())

    def doApply(self):
        source = self.mMapLayerComboBox.currentLayer()
        if source is None:
            QMessageBox.warning(self, self.tr('Warning'), self.tr('Please select an import layer.'))
            return

        self.db = self.tools.layerDB('incrementalUpdate', self.update_layer)
        imported = None
        result = None
        self._start()
        try:
            if self._same_database(source):
                uri = QgsDataSourceUri(source.source())
                source_name = qualified_name(uri.schema() or 'public', uri.table())
            else:
                imported = self.import_to_postgis(source)
                if imported is None:
                    return
                source_name = qualified_name('pg_temp', imported)
            result = self.compare(source_name)
        except DbError as error:
            if self.cancelled:
                self.iface.messageBar().pushMessage(
                    'Info', self.tr('Incremental update cancelled, nothing was changed.'),
                    level=Qgis.MessageLevel.Info, duration=5)
            else:
                QMessageBox.information(None, self.tr('Update Error'), str(error))
            return
        finally:
            if imported is not None:
                try:
                    self.db.execute(sql.SQL('DROP TABLE IF EXISTS {}').format(
                        sql.Identifier('pg_temp', imported)))
                except DbError:
                    pass
            self._finish()
            self.progressBar.hide()
            self.statusLabel.hide()

        self.show_result(result)
        self.close()

    def compare_statement(self):
        return 'SELECT versions.pgvsincrementalupdate(%s, %s)'

    def compare(self, source_name):
        """Run the comparison in the database in a worker thread, so QGIS
        stays responsive and the query can be cancelled."""
        outcome = {}

        def work():
            try:
                outcome['result'] = self.db.value(self.compare_statement(),
                                                  (source_name, self.versioned.name))
            except DbError as error:
                outcome['error'] = error

        worker = threading.Thread(target=work, daemon=True)
        started = time.monotonic()
        worker.start()
        while worker.is_alive():
            if not self.cancelled:
                self._status(self.tr('Comparing with {0} in the database ... {1} s').format(
                    self.update_layer.name(), int(time.monotonic() - started)))
            else:
                QCoreApplication.processEvents()
            worker.join(0.1)
        if 'error' in outcome:
            raise outcome['error']
        if self.cancelled:
            raise DbError(self.tr('cancelled'))
        return outcome['result']

    BATCH = 1000

    def compared_columns(self):
        """Columns pgvsincrementalupdate compares (without key, geometry,
        generated and identity columns) with their types."""
        return self.db.query("""
            SELECT a.attname AS name, format_type(a.atttypid, a.atttypmod) AS type
              FROM pg_attribute a
             WHERE a.attrelid = to_regclass(%s) AND a.attnum > 0 AND NOT a.attisdropped
               AND a.attgenerated = '' AND a.attidentity = ''
               AND a.attname NOT IN (%s, %s)
             ORDER BY a.attnum""", (qualified_name(self.versioned.schema, self.versioned.table),
                                    self.versioned.pkey, self.versioned.geom))

    @staticmethod
    def _py(value):
        """QGIS attribute value -> value psycopg2 can send."""
        if value is None or (hasattr(value, 'isNull') and value.isNull()):
            return None
        if isinstance(value, QDateTime):
            return value.toPyDateTime()
        if isinstance(value, QDate):
            return value.toPyDate()
        if isinstance(value, QTime):
            return value.toPyTime()
        return value

    def import_to_postgis(self, source):
        """Copy a layer batch by batch into a temporary table of the
        session. Returns the table name or None (cancelled / error)."""
        columns = self.compared_columns()
        fields = {f.name().lower(): f.name() for f in source.fields()}
        missing = [c['name'] for c in columns if c['name'].lower() not in fields]
        if missing:
            QMessageBox.information(None, self.tr('Import Error'), self.tr(
                'The layer {0} lacks the columns: {1}').format(source.name(), ', '.join(missing)))
            return None

        table = 'pgvs_import_' + uuid.uuid4().hex[:12]
        self.db.execute(sql.SQL('CREATE TEMP TABLE {} (geom geometry{})').format(
            sql.Identifier(table),
            sql.SQL('').join(sql.SQL(', {} {}').format(sql.Identifier(c['name']), sql.SQL(c['type']))
                             for c in columns)))

        srid = self.update_layer.crs().postgisSrid()
        transform = None
        if source.crs() != self.update_layer.crs():
            transform = QgsCoordinateTransform(source.crs(), self.update_layer.crs(), QgsProject.instance())
        insert = sql.SQL('INSERT INTO {} (geom{}) VALUES %s').format(
            sql.Identifier(table),
            sql.SQL('').join(sql.SQL(', {}').format(sql.Identifier(c['name'])) for c in columns))
        template = '(ST_SetSRID(ST_GeomFromWKB(%s), %s)' + ', %s' * len(columns) + ')'
        source_fields = [fields[c['name'].lower()] for c in columns]

        total = max(source.featureCount(), 1)
        done = 0
        batch = []

        def flush():
            with self.db.conn.cursor() as cur:
                execute_values(cur, insert.as_string(self.db.conn), batch, template=template,
                               page_size=self.BATCH)
            batch.clear()

        self._status(self.tr('Importing {0} objects of {1} ...').format(total, source.name()), 0)
        try:
            for feature in source.getFeatures(QgsFeatureRequest()):
                geometry = feature.geometry()
                if transform is not None and not geometry.isNull():
                    geometry.transform(transform)
                wkb = bytes(geometry.asWkb()) if not geometry.isNull() else None
                batch.append([wkb, srid] + [self._py(feature[f]) for f in source_fields])
                done += 1
                if len(batch) >= self.BATCH:
                    flush()
                    self._status(self.tr('Importing {0} objects of {1} ... {2} %').format(
                        total, source.name(), done * 100 // total), done * 100 // total)
                    if self.cancelled:
                        break
            if batch and not self.cancelled:
                flush()
        except Exception as error:   # shown to the user, the temp table is removed
            self.db.execute(sql.SQL('DROP TABLE IF EXISTS {}').format(sql.Identifier('pg_temp', table)))
            QMessageBox.information(None, self.tr('Import Error'), str(error))
            return None

        if self.cancelled:
            self.db.execute(sql.SQL('DROP TABLE IF EXISTS {}').format(sql.Identifier('pg_temp', table)))
            self.iface.messageBar().pushMessage(
                'Info', self.tr('Incremental update cancelled, nothing was changed.'),
                level=Qgis.MessageLevel.Info, duration=5)
            return None
        self._status(self.tr('Importing {0} objects of {1} ... 100 %').format(total, source.name()), 100)
        return table

    def show_result(self, result):
        # '{" 2 Objekte archiviert"," 3 Objekte neu eingefuegt",true}'
        parts = [p.strip(' "') for p in (result or '').strip('{}').split(',')]
        self.iface.messageBar().pushMessage(
            'Info', ', '.join(parts[:2]), level=Qgis.MessageLevel.Info, duration=5)
        if self.update_layer.id() not in self.layer_list:
            self.layer_list.append(self.update_layer.id())
        self.tools.setModified(self.layer_list)
        self.update_layer.triggerRepaint()
