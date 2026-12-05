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

from qgis.core import QgsDataSourceUri, QgsProject, QgsProviderRegistry, QgsVectorLayer
from qgis.PyQt import uic
from qgis.PyQt.QtCore import QSettings
from qgis.PyQt.QtWidgets import QDialog, QMessageBox

from ..dbtools.dbtools import DbError
from ..pgVersionTools import wait_cursor

FORM_CLASS, _ = uic.loadUiType(os.path.join(os.path.dirname(__file__), 'pgLoadVersion.ui'))

NO_SERVER = '------------'


class PgVersionLoadDialog(QDialog, FORM_CLASS):
    """Lists the versioned tables of a PostgreSQL connection and loads
    their *_version views."""

    def __init__(self, parent):
        QDialog.__init__(self)
        self.setupUi(self)
        self.tools = parent.tools
        self.iface = parent.iface
        self.parent = parent
        self.uri = None
        self.db = None

        self.cmbServer.addItem(NO_SERVER)
        self.cmbServer.addItems(sorted(self._connections().keys()))
        self.cmbServer.setCurrentText(NO_SERVER)

        self.cmbServer.currentIndexChanged.connect(self.cmbServer_currentIndexChanged)
        self.buttonBox.accepted.connect(self.buttonBox_accepted)
        self.buttonBox.rejected.connect(self.reject)

    @staticmethod
    def _connections():
        return QgsProviderRegistry.instance().providerMetadata('postgres').connections()

    def cmbServer_currentIndexChanged(self):
        self.lblDBUser.setText('')
        self.lst_tables.clear()
        self.uri = None
        self.db = None
        name = self.cmbServer.currentText()
        if self.cmbServer.currentIndex() == 0:
            return
        QSettings().setValue('PostgreSQL/connections/selected', name)
        self.initDB(name)

    def initDB(self, name):
        connection = self._connections().get(name)
        if connection is None:
            return
        uri = QgsDataSourceUri(connection.uri())
        try:
            db = self.tools.db_for_uri(uri)
        except DbError as error:
            self.tools.show_error(self.tr('Error'), error)
            self.cmbServer.setCurrentIndex(0)
            return
        if not self.tools.check_PGVS_revision(db):
            self.cmbServer.setCurrentIndex(0)
            return

        self.uri = uri
        self.db = db
        self.lblDBUser.setText(db.dbUser())
        for row in db.query("""
                SELECT version_table_schema AS schema, version_table_name AS table
                  FROM versions.version_tables
                 ORDER BY version_table_schema, version_table_name"""):
            self.lst_tables.addItem('{0}.{1}'.format(row['schema'], row['table']))

    def buttonBox_accepted(self):
        items = self.lst_tables.selectedItems()
        if not items:
            QMessageBox.warning(None, self.tr('Error'), self.tr('No Layer was selected.'))
            return
        for item in items:
            schema, table = item.text().split('.', 1)
            self.loadVersionLayer(schema, table)
        self.accept()

    def loadVersionLayer(self, schema, table):
        """Load the *_version view of a versioned table. Messages are shown
        without busy cursor."""
        try:
            row = self.db.row("""
                SELECT * FROM versions.version_tables
                 WHERE version_table_schema = %s AND version_table_name = %s""", (schema, table))
        except DbError as error:
            QMessageBox.information(
                None, self.tr('DB error'),
                self.tr('The following error came up when loading the layer:\n{0}').format(error))
            return
        if row is None:
            return
        name = row['version_table_name']
        if self.tools.vectorLayerExists(name) or self.tools.vectorLayerExists(name + ' (modified)'):
            QMessageBox.warning(None, '', self.tr('Layer {0} is already loaded').format(table))
            return

        uri = QgsDataSourceUri(self.uri)
        uri.setDataSource(row['version_view_schema'], row['version_view_name'],
                          row['version_view_geometry_column'] or '', '', row['version_view_pkey'])
        with wait_cursor():
            layer = QgsVectorLayer(uri.uri(False), name, 'postgres')
            if layer.isValid():
                QgsProject.instance().addMapLayer(layer)
        if not layer.isValid():
            QMessageBox.warning(None, '', self.tr('Layer {0} could not be loaded').format(table))
