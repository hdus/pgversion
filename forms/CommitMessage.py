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
from qgis.PyQt.QtCore import QSettings
from qgis.PyQt.QtWidgets import QDialog, QMessageBox

FORM_CLASS, _ = uic.loadUiType(os.path.join(os.path.dirname(__file__), 'CommitMessage.ui'))

SETTINGS_KEY = '/pgVersion/commit_messages'


class CommitMessageDialog(QDialog, FORM_CLASS):
    """Asks for the commit message; offers the recent messages."""

    def __init__(self, parent=None):
        QDialog.__init__(self, parent)
        self.setupUi(self)
        self.settings = QSettings()
        self.messages = []
        for message in self.settings.value(SETTINGS_KEY, [], str) or []:
            if message and message not in self.messages:
                self.messages.append(message)
        self.cmbMessages.addItems(self.messages)
        self.textEdit.setText('')

        self.buttonBox.accepted.connect(self.buttonBox_accepted)
        self.buttonBox.rejected.connect(self.reject)
        self.cmbMessages.activated.connect(self.cmbMessages_activated)

    def message(self):
        return self.textEdit.toPlainText().strip()

    def buttonBox_accepted(self):
        text = self.message()
        if not text:
            QMessageBox.critical(None, self.tr('Error'), self.tr('Please write a commit message'))
            return
        if text in self.messages:
            self.messages.remove(text)
        self.messages.insert(0, text)
        self.settings.setValue(SETTINGS_KEY, self.messages[:20])
        self.accept()

    def cmbMessages_activated(self):
        self.textEdit.setText(self.cmbMessages.currentText())
