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
from qgis.core import QgsApplication, QgsFeatureRequest, QgsProject
from qgis.gui import QgsMapCanvas, QgsMapToolPan, QgsMapToolZoom, QgsRubberBand
from qgis.PyQt.QtCore import QSettings, Qt
from qgis.PyQt.QtGui import QColor
from qgis.PyQt.QtWidgets import (QComboBox, QDockWidget, QMainWindow,
                                 QMessageBox, QPushButton, QTableWidget)

from .dbtools.dbtools import DbError
from .pgVersionTools import wait_cursor

try:
    from qgis.PyQt.QtGui import QAction          # Qt6 (QGIS 4)
except ImportError:
    from qgis.PyQt.QtWidgets import QAction      # Qt5 (QGIS 3)


class ConflictWindow(QMainWindow):
    """Shows the conflicting versions of objects and resolves them."""

    def __init__(self, layer, type='conflict', parent=None):
        QMainWindow.__init__(self)
        self.iface = parent.iface
        self.layer = layer
        self.parent = parent
        self.tools = parent.tools
        self.versioned = self.tools.versioned_table(layer)
        self.conflict_layer = None
        self.headers = []

        settings = QSettings()
        self.canvas = QgsMapCanvas()
        self.canvas.setCanvasColor(Qt.GlobalColor.white)
        self.canvas.enableAntiAliasing(settings.value('/qgis/enable_anti_aliasing', True, type=bool))
        self.canvas.setLayers([layer])
        self.canvas.setExtent(layer.extent())
        self.setCentralWidget(self.canvas)

        # standard QGIS map tool icons (follow the QGIS theme)
        def tool_action(icon, text):
            return QAction(QgsApplication.getThemeIcon(icon), text, self)

        actionZoomIn = tool_action('/mActionZoomIn.svg', self.tr('Zoom in'))
        actionZoomOut = tool_action('/mActionZoomOut.svg', self.tr('Zoom out'))
        actionZoomFull = tool_action('/mActionZoomFullExtent.svg', self.tr('Fullextent'))
        actionPan = tool_action('/mActionPan.svg', self.tr('Pan'))
        for action in (actionZoomIn, actionZoomOut, actionPan):
            action.setCheckable(True)

        self.toolPan = QgsMapToolPan(self.canvas)
        self.toolPan.setAction(actionPan)
        self.toolZoomIn = QgsMapToolZoom(self.canvas, False)
        self.toolZoomIn.setAction(actionZoomIn)
        self.toolZoomOut = QgsMapToolZoom(self.canvas, True)
        self.toolZoomOut.setAction(actionZoomOut)

        actionZoomIn.triggered.connect(lambda: self.canvas.setMapTool(self.toolZoomIn))
        actionZoomOut.triggered.connect(lambda: self.canvas.setMapTool(self.toolZoomOut))
        actionZoomFull.triggered.connect(self.canvas.zoomToFullExtent)
        actionPan.triggered.connect(lambda: self.canvas.setMapTool(self.toolPan))

        self.toolbar = self.addToolBar(self.tr('Canvas actions'))
        for action in (actionPan, actionZoomIn, actionZoomOut, actionZoomFull):
            self.toolbar.addAction(action)

        self.tabView = QTableWidget()
        self.dockWidget = QDockWidget()
        self.dockWidget.setWidget(self.tabView)
        self.addDockWidget(Qt.DockWidgetArea.BottomDockWidgetArea, self.dockWidget)

        self.canvas.setMapTool(self.toolPan)
        self.rBand = QgsRubberBand(self.canvas, self.layer.geometryType())
        self.rBand.setColor(QColor(0, 0, 255))
        self.rBand.setWidth(5)

        if type == 'conflict':
            self.cmbMerge = QComboBox()
            self.btnMerge = QPushButton(self.tr('solve conflict'))
            self.toolbar.addWidget(self.cmbMerge)
            self.toolbar.addWidget(self.btnMerge)
            self.btnMerge.clicked.connect(self.runMerge)
            self.manageConflicts()

        self.tabView.itemSelectionChanged.connect(self.showConfObject)

    def closeEvent(self, event):
        self._remove_conflict_layer()
        event.accept()

    def _remove_conflict_layer(self):
        if self.conflict_layer is not None:
            QgsProject.instance().removeMapLayer(self.conflict_layer.id())
            self.conflict_layer = None

    def manageConflicts(self):
        """Fill combo box, map and table with the current conflicts.
        Without conflicts the window closes and the commit starts."""
        with wait_cursor():
            self._remove_conflict_layer()
            records = self.tools.confRecords(self.layer)
        if records is None:
            # all resolved: the commit dialog waits for the user, so no
            # busy cursor from here on
            self.close()
            self.parent.doCommit()
            return

        with wait_cursor():
            self.cmbMerge.clear()
            self.cmbMerge.addItems(records)

            self.conflict_layer = self.tools.conflictLayer(self.layer)
            if self.conflict_layer is not None and self.conflict_layer.isValid():
                QgsProject.instance().addMapLayer(self.conflict_layer, False)
                self.canvas.setLayers([self.conflict_layer, self.layer])
                self.canvas.setExtent(self.conflict_layer.extent())
                self.canvas.refresh()

            table = self.tools.tableRecords(self.layer)
            if table is not None:
                rows, self.headers = table
                self.tools.createGridView(self.tabView, rows, self.headers)

    def showConfObject(self):
        """Highlight the version selected in the table."""
        self.rBand.reset(self.layer.geometryType())
        row = self.tabView.currentRow()
        if row < 0 or self.conflict_layer is None or 'version_log_id' not in self.headers:
            return
        item = self.tabView.item(row, self.headers.index('version_log_id'))
        if item is None:
            return
        request = QgsFeatureRequest().setFilterExpression('"version_log_id" = %d' % int(item.text()))
        for feature in self.conflict_layer.getFeatures(request):
            self.rBand.addGeometry(feature.geometry(), self.conflict_layer)

    def runMerge(self):
        choice = self.cmbMerge.currentText()
        parts = [p.strip() for p in choice.split(' - ')]
        if len(parts) < 2:
            return

        db = self.tools.layerDB('Merge', self.layer)
        try:
            with wait_cursor():
                if parts[0].startswith('Commit all'):
                    user = parts[1]
                    keys = sorted({c['objectkey'] for c in self.tools.conflicts(self.layer)
                                   if user in (c['myuser'], c['conflict_user'])})
                else:
                    user = parts[1]
                    keys = [int(parts[0])]
                for key in keys:
                    db.execute('SELECT versions.pgvsmerge(%s, %s, %s)', (self.versioned.name, key, user))
        except (DbError, ValueError) as error:
            QMessageBox.warning(None, self.tr('Error'), str(error))
            return

        self.layer.triggerRepaint()
        self.tools.setModified(self.parent.layer_list)
        self.manageConflicts()
