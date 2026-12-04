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
import configparser
import os

from qgis.PyQt import uic
from qgis.PyQt.QtWidgets import QDialog

FORM_CLASS, _ = uic.loadUiType(os.path.join(os.path.dirname(__file__), 'about.ui'))


def read_metadata(plugin_dir):
    parser = configparser.ConfigParser(interpolation=None)
    parser.read(os.path.join(plugin_dir, 'metadata.txt'), encoding='utf-8')
    return dict(parser['general']) if parser.has_section('general') else {}


class DlgAbout(QDialog, FORM_CLASS):

    def __init__(self, plugindir):
        QDialog.__init__(self)
        self.setupUi(self)
        meta = read_metadata(plugindir)
        name = meta.get('name', 'PgVersion')
        version = meta.get('version', '')

        self.setWindowTitle(self.tr('About ') + name + ' ' + version)
        self.lblVersion.setText(self.tr('Version: ') + version)
        self.tabWidget.setTabText(0, name)
        self.tabWidget.setTabText(1, self.tr('Author'))
        self.tabWidget.setTabText(2, self.tr('Contact'))
        self.tabWidget.setTabText(3, self.tr('Sponsors'))
        self.tabWidget.setTabText(4, self.tr('Change Log'))

        contrib = self.tr('<p><center><b>Author(s):</b></center></p>')
        contrib += '<p>{0}<br><br>'.format(meta.get('author', ''))

        sponsors = self.tr('<b>The development of PgVersion was funded by:</b><br><br>')
        sponsors += self.tr('- Sourcepole AG, Weberstrasse 5, CH-8004 Zurich<br>')
        sponsors += self.tr('- Canton of Glarus / Switzerland<br>')
        sponsors += self.tr('- Lower Saxony Ministry of Food, Agriculture and consumer protection / Germany<br>')

        contact = self.tr('Contact:\n')
        for key in ('author', 'email', 'homepage', 'tracker', 'repository'):
            if meta.get(key):
                contact += meta[key] + '\n'

        self.memAbout.setText(meta.get('description', ''))
        self.memContrib.setText(contrib)
        self.memSponsor.setText(sponsors)
        self.memAcknowl.setText(contact)
        self.memChangeLog.setText(meta.get('changelog', '').strip())
