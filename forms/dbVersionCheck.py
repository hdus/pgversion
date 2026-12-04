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
from qgis.PyQt.QtWidgets import QDialog, QMessageBox

from ..dbtools.dbtools import DbError

FORM_CLASS, _ = uic.loadUiType(os.path.join(os.path.dirname(__file__), 'dbVersionCheck.ui'))


class DbVersionCheckDialog(QDialog, FORM_CLASS):
    """Offers installation or upgrade of the pgvs database part."""

    def __init__(self, myDb, pgvs_revision, install_path, mode, parent=None, on_success=None):
        QDialog.__init__(self, parent)
        self.on_success = on_success
        self.setupUi(self)
        self.myDb = myDb
        self.install_path = install_path
        self.mode = mode
        self.pgvs_revision = pgvs_revision

        self.messageTextEdit.setReadOnly(True)
        self.btnUpdate.clicked.connect(self.btnUpdate_clicked)
        self.btnClose.clicked.connect(self.close)

    def btnUpdate_clicked(self):
        with open(self.install_path, encoding='utf-8') as f:
            script = f.read()
        try:
            self.myDb.execute(script)
        except DbError as error:
            QMessageBox.warning(
                None, self.tr('DB error'),
                self.tr('The following error came up when initializing the DB:\n{0}').format(error))
            return

        if self.mode == 'install':
            QMessageBox.information(None, self.tr('Installation'),
                                    self.tr('Installation of pgvs was successful'))
        else:
            QMessageBox.information(None, self.tr('Upgrade'),
                                    self.tr('Upgrade of pgvs was successful'))
        if self.on_success is not None:
            self.on_success()
        self.close()
