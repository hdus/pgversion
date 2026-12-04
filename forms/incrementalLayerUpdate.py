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
import uuid

from qgis.core import Qgis, QgsDataSourceUri, QgsProject, QgsVectorLayerExporter
from qgis.PyQt import uic
from qgis.PyQt.QtWidgets import QDialog, QDialogButtonBox, QMessageBox

from ..dbtools.dbtools import DbError, qualified_name, sql
from ..pgVersionTools import wait_cursor

FORM_CLASS, _ = uic.loadUiType(os.path.join(os.path.dirname(__file__), 'incrementalLayerUpdate.ui'))


class IncrementalLayerUpdateDialog(QDialog, FORM_CLASS):
    """Brings a versioned layer to the content of another layer.

    The differences become uncommitted changes of the current user
    (versions.pgvsincrementalupdate); the user commits them afterwards.
    Layers that are not in the same PostgreSQL database are imported
    into a temporary table first.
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

    def handleButtonClick(self, button):
        role = self.buttonBox.buttonRole(button)
        if role == QDialogButtonBox.ButtonRole.ApplyRole:
            self.doApply()
        elif role == QDialogButtonBox.ButtonRole.RejectRole:
            self.close()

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

        db = self.tools.layerDB('incrementalUpdate', self.update_layer)
        imported = None
        with wait_cursor():
            try:
                if self._same_database(source):
                    uri = QgsDataSourceUri(source.source())
                    source_name = qualified_name(uri.schema() or 'public', uri.table())
                else:
                    imported = self.import_to_postgis(source)
                    if imported is None:
                        return
                    source_name = qualified_name(self.versioned.schema, imported)
                result = db.value('SELECT versions.pgvsincrementalupdate(%s, %s)',
                                  (source_name, self.versioned.name))
            except DbError as error:
                QMessageBox.information(None, self.tr('Update Error'), str(error))
                return
            finally:
                if imported is not None:
                    db.execute(sql.SQL('DROP TABLE IF EXISTS {}').format(
                        sql.Identifier(self.versioned.schema, imported)))

        self.show_result(result)
        self.close()

    def import_to_postgis(self, source):
        """Import a layer into a temporary table next to the versioned
        table. Returns the table name or None."""
        table = 'pgvs_import_' + uuid.uuid4().hex[:12]
        uri = QgsDataSourceUri(self.update_layer.source())
        uri.setDataSource(self.versioned.schema, table, 'geom', '', 'pgvs_import_id')
        error, message = QgsVectorLayerExporter.exportLayer(
            source, uri.uri(False), 'postgres', self.update_layer.crs(), False,
            {'lowercaseFieldNames': True})[:2]
        if error != Qgis.VectorExportResult.Success:
            QMessageBox.information(None, self.tr('Import Error'), message)
            return None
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
