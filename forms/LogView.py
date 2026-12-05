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

from qgis.PyQt import uic
from qgis.PyQt.QtCore import Qt, pyqtSignal
from qgis.PyQt.QtGui import QIcon
from qgis.PyQt.QtWidgets import (QDialog, QInputDialog, QLineEdit,
                                 QMessageBox, QTreeWidgetItem)

try:
    from qgis.PyQt.QtGui import QAction          # Qt6 (QGIS 4)
except ImportError:
    from qgis.PyQt.QtWidgets import QAction      # Qt5 (QGIS 3)

from ..dbtools.dbtools import DbError

FORM_CLASS, _ = uic.loadUiType(os.path.join(os.path.dirname(__file__), 'LogView.ui'))


class LogView(QDialog, FORM_CLASS):
    """Commit log of a versioned layer with tags, checkout, diff and rollback."""

    rollbackLayer = pyqtSignal(QTreeWidgetItem)
    diffLayer = pyqtSignal()
    checkoutLayer = pyqtSignal(str)
    checkoutTag = pyqtSignal(str, str)

    def __init__(self, parent):
        QDialog.__init__(self, None)
        self.setupUi(self)

        self.iface = parent.iface
        self.tools = parent.tools
        self.theLayer = None
        self.versioned = None

        self.myAction = QAction(QIcon(''), self.tr('Set Tag for current revision'), self)
        self.myAction.setStatusTip(self.tr('Set Tag for current revision'))
        self.myAction.triggered.connect(self.setTag)
        self.treeWidget.addAction(self.myAction)
        self.treeWidget.setContextMenuPolicy(Qt.ContextMenuPolicy.ActionsContextMenu)

        self.btnRollback.clicked.connect(self.btnRollback_clicked)
        self.btnDiff.clicked.connect(self.btnDiff_clicked)
        self.btnCheckout.clicked.connect(self.btnCheckout_clicked)
        self.buttonBox.rejected.connect(self.close)
        self.btnTag.clicked.connect(self.btnTag_clicked)

    def _db(self):
        return self.tools.layerDB('logview', self.theLayer)

    def setLayer(self, theLayer):
        self.theLayer = theLayer
        self.versioned = self.tools.versioned_table(theLayer)
        self.setWindowTitle(self.tr('Log-View for Layer: {0}').format(theLayer.name()))

    def showLog(self):
        """Fill the commit list of the layer set with setLayer."""
        self.treeWidget.clear()
        rows = self._db().query(
            'SELECT revision, datum, project, logmsg FROM versions.pgvslogview(%s) ORDER BY revision DESC',
            (self.versioned.name,))
        items = []
        for row in rows:
            item = QTreeWidgetItem()
            item.setText(0, str(row['revision']))
            item.setText(1, str(row['datum']))
            item.setText(2, str(row['project']))
            item.setText(3, str(row['logmsg']))
            items.append(item)
        self.treeWidget.addTopLevelItems(items)

    def createTagList(self):
        self.cmbTags.clear()
        if self.versioned is None:
            return
        rows = self._db().query("""
            SELECT tag_text, revision FROM versions.version_tags
             WHERE version_table_id = %s ORDER BY tags_id DESC""",
                                (self.versioned.version_table_id,))
        self.cmbTags.addItem(' ------ ', -1)
        for row in rows:
            self.cmbTags.addItem(row['tag_text'], row['revision'])

    def _current_revision(self):
        item = self.treeWidget.currentItem()
        return int(item.text(0)) if item is not None else None

    def setTag(self):
        revision = self._current_revision()
        if revision is None:
            return
        text, ok = QInputDialog.getText(self, self.tr('Set Tag for Revision '), '',
                                        QLineEdit.EchoMode.Normal)
        if not ok or not text.strip():
            return
        if self.hasTag(revision):
            QMessageBox.information(None, self.tr('Warning'), self.tr('This version is already tagged'))
            return
        try:
            self._db().execute("""
                INSERT INTO versions.version_tags (version_table_id, revision, tag_text)
                VALUES (%s, %s, %s)""", (self.versioned.version_table_id, revision, text.strip()))
        except DbError as error:
            self.tools.show_error(self.tr('DB error'), error)
        self.createTagList()

    def hasTag(self, revision):
        return self._db().value("""
            SELECT EXISTS (SELECT 1 FROM versions.version_tags
                            WHERE version_table_id = %s AND revision = %s)""",
                                (self.versioned.version_table_id, revision)) is True

    def btnRollback_clicked(self):
        item = self.treeWidget.currentItem()
        if item is None:
            QMessageBox.information(None, self.tr('Warning'),
                                    self.tr('Please select a revision for rollback'))
            return
        self.rollbackLayer.emit(item)

    def btnDiff_clicked(self):
        self.diffLayer.emit()
        self.close()

    def btnCheckout_clicked(self):
        item = self.treeWidget.currentItem()
        if item is None:
            return
        self.checkoutLayer.emit(item.text(0))
        self.close()

    def btnTag_clicked(self):
        if self.cmbTags.currentIndex() > 0:
            self.checkoutTag.emit(str(self.cmbTags.currentData()), self.cmbTags.currentText())
