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

from qgis.core import Qgis, QgsDataSourceUri, QgsProject, QgsVectorLayer
from qgis.PyQt.QtCore import QCoreApplication, QObject, QSettings, QTranslator
from qgis.PyQt.QtGui import QIcon
from qgis.PyQt.QtWidgets import QDialog, QMessageBox

from .about.doAbout import DlgAbout
from .dbtools.dbtools import DbError, qualified_name, quote_ident, sql
from .forms.CommitMessage import CommitMessageDialog
from .forms.help import HelpDialog
from .forms.incrementalLayerUpdate import IncrementalLayerUpdateDialog
from .forms.LogView import LogView
from .forms.pgLoadVersion import PgVersionLoadDialog
from .pgVersionConflictWindow import ConflictWindow
from .pgVersionTools import PLUGIN_PATH, PgVersionTools, icon_path, wait_cursor

try:
    from qgis.PyQt.QtGui import QAction          # Qt6 (QGIS 4)
except ImportError:
    from qgis.PyQt.QtWidgets import QAction      # Qt5 (QGIS 3)

MENU = 'PG Version'
HELP_LANGUAGES = ('de', 'en', 'fr', 'es')


class PgVersion(QObject):

    def __init__(self, iface):
        QObject.__init__(self)
        self.iface = iface
        self.w = None
        self.layer_list = []
        self.versioned_layers = []
        self._current_layer = None
        self.plugin_path = PLUGIN_PATH
        self.tools = PgVersionTools(self)

        self.locale = (QSettings().value('locale/userLocale') or 'en')[0:2]
        locale_path = os.path.join(self.plugin_path, 'i18n', 'pgVersion_{}.qm'.format(self.locale))
        self.translator = None
        if os.path.exists(locale_path):
            self.translator = QTranslator()
            self.translator.load(locale_path)
            QCoreApplication.installTranslator(self.translator)

    # -----------------------------------------------------------------
    # GUI
    # -----------------------------------------------------------------
    def _action(self, icon, text, slot):
        action = QAction(QIcon(icon_path(icon) if icon else ''), text, self.iface.mainWindow())
        action.triggered.connect(slot)
        return action

    def initGui(self):
        self.helpDialog = HelpDialog()
        self.LogViewDialog = LogView(self)

        self.toolBar = self.iface.addToolBar(MENU)
        self.toolBar.setObjectName(MENU)

        self.actionInit = self._action('pgversion-init.svg',
                                       self.tr('Prepare Layer for Versioning'), self.doInit)
        self.actionLoad = self._action('pgversion-commit.svg',
                                       self.tr('Load Versioned Layer'), self.doLoad)
        self.actionCommit = self._action('pgversion-load.svg',
                                         self.tr('Commit Changes'), self.doCommit)
        self.actionRevert = self._action('pgversion-revert.svg',
                                         self.tr('Revert to HEAD Revision'), self.doRevert)
        self.actionLogView = self._action('pgversion-log.svg',
                                          self.tr('Show Logs'), self.doLogView)
        self.actionDiff = self._action('pgversion-diff.svg',
                                       self.tr('Show Diffs'), self.doDiff)
        self.actionDrop = self._action('pgversion-drop.svg',
                                       self.tr('Drop Versioning from Layer'), self.doDrop)
        self.actionHelp = self._action('pgversion-help.svg', self.tr('Help'), self.doHelp)
        self.actionAbout = self._action('', self.tr('About'), self.doAbout)
        self.actionDelete = self._action('pgversion-drop.svg',
                                         self.tr('Bulk delete directly in the database'), self.doDelete)
        self.actionIncrementalUpdate = self._action('pgversion-incremental_update.svg',
                                                    self.tr('Incremental Layer Update'),
                                                    self.doIncrementalUpdate)

        self.actionDelete.setEnabled(False)
        self.set_actions(False)

        self.actionList = [self.actionInit, self.actionLoad, self.actionCommit, self.actionDiff,
                           self.actionRevert, self.actionLogView, self.actionDrop, self.actionDelete,
                           self.actionIncrementalUpdate, self.actionHelp, self.actionAbout]
        for action in (self.actionInit, self.actionLoad, self.actionCommit, self.actionRevert,
                       self.actionDiff, self.actionIncrementalUpdate, self.actionLogView,
                       self.actionDelete, self.actionHelp):
            self.toolBar.addAction(action)
        for action in self.actionList:
            self.iface.addPluginToDatabaseMenu(MENU, action)

        self.LogViewDialog.diffLayer.connect(self.doDiff)
        self.LogViewDialog.rollbackLayer.connect(self.doRollback)
        self.LogViewDialog.checkoutLayer.connect(self.doCheckout)
        self.LogViewDialog.checkoutTag.connect(self.doCheckout)

        self.iface.currentLayerChanged.connect(self.layer_changed)
        QgsProject.instance().layersAdded.connect(self.add_layers)
        QgsProject.instance().layerWillBeRemoved.connect(self.remove_layer)
        QgsProject.instance().cleared.connect(self.tools.forget_failures)

        # layers of a project that was open before the plugin was loaded
        self.add_layers(QgsProject.instance().mapLayers().values())
        self.layer_changed(self.iface.activeLayer())

    def unload(self):
        QSettings().setValue('/pgVersion/commit_messages', '')
        for action in self.actionList:
            self.iface.removePluginDatabaseMenu(MENU, action)
        self.iface.mainWindow().removeToolBar(self.toolBar)
        self.toolBar.deleteLater()

        for signal, slot in ((self.iface.currentLayerChanged, self.layer_changed),
                             (QgsProject.instance().layersAdded, self.add_layers),
                             (QgsProject.instance().layerWillBeRemoved, self.remove_layer),
                             (QgsProject.instance().cleared, self.tools.forget_failures)):
            try:
                signal.disconnect(slot)
            except TypeError:
                pass
        self._disconnect_current_layer()
        if self.translator is not None:
            QCoreApplication.removeTranslator(self.translator)
        self.tools.close_all()

    def set_actions(self, isActive):
        for action in (self.actionCommit, self.actionRevert, self.actionDiff,
                       self.actionLogView, self.actionIncrementalUpdate):
            action.setEnabled(isActive)

    # -----------------------------------------------------------------
    # layer bookkeeping
    # -----------------------------------------------------------------
    def _disconnect_current_layer(self):
        layer, self._current_layer = self._current_layer, None
        if layer is None or self._is_deleted(layer):
            return
        for signal in (layer.selectionChanged, layer.editingStarted, layer.editingStopped):
            try:
                signal.disconnect(self.SelectionChanged)
            except (TypeError, RuntimeError):
                pass

    def layer_changed(self, layer):
        self._disconnect_current_layer()
        if layer is not None and layer.type() == Qgis.LayerType.Vector:
            self._current_layer = layer
            layer.selectionChanged.connect(self.SelectionChanged)
            layer.editingStarted.connect(self.SelectionChanged)
            layer.editingStopped.connect(self.SelectionChanged)
        self.set_actions(layer is not None and layer.id() in self.layer_list)
        self.SelectionChanged()

    def SelectionChanged(self):
        layer = self.iface.activeLayer()
        self.actionDelete.setEnabled(
            layer is not None and layer.id() in self.layer_list
            and layer.isEditable() and layer.selectedFeatureCount() > 0)

    def add_layers(self, layers):
        for layer in layers:
            self.add_layer(layer)

    def add_layer(self, layer):
        # invalid: QGIS itself could not open the layer, do not try once more
        if layer.id() in self.layer_list or not layer.isValid():
            return
        if not self.tools.hasVersion(layer, background=True):
            return
        self.layer_list.append(layer.id())
        self.versioned_layers.append(layer)
        layer.editingStopped.connect(lambda: self.tools.setModified(self.layer_list))
        layer.setCustomProperty('pg_version', True)
        self.tools.setModified([layer.id()])

    def remove_layer(self, layer_id):
        if self._current_layer is not None and (self._is_deleted(self._current_layer)
                                                or self._current_layer.id() == layer_id):
            self._disconnect_current_layer()
        if layer_id in self.layer_list:
            self.layer_list.remove(layer_id)
        self.versioned_layers = [lyr for lyr in self.versioned_layers
                                 if not self._is_deleted(lyr) and lyr.id() != layer_id]

    @staticmethod
    def _is_deleted(layer):
        try:
            layer.id()
            return False
        except RuntimeError:
            return True

    def _versioned_active_layer(self):
        """Active layer and its VersionedTable, with a message if it is not versioned."""
        layer = self.iface.activeLayer()
        try:
            self.tools.layerDB('active layer', layer)
        except DbError as error:
            self.tools.show_error(self.tr('DB error'), error)
            return None, None
        versioned = self.tools.versioned_table(layer) if layer is not None else None
        if versioned is None or not self.tools.hasVersion(layer):
            QMessageBox.warning(None, self.tr('Warning'), self.tr('Please select a versioned layer!'))
            return None, None
        # older database part: offer the upgrade instead of calling old functions
        if not self.tools.check_PGVS_revision(self.tools.layerDB('revision', layer)):
            return None, None
        return layer, versioned

    # -----------------------------------------------------------------
    # actions
    # -----------------------------------------------------------------
    def doDelete(self):
        layer, versioned = self._versioned_active_layer()
        if layer is None or layer.selectedFeatureCount() == 0:
            return
        answer = QMessageBox.question(
            None, self.tr('Question'),
            self.tr('Are you sure to delete all selected features. You cannot undo this action!'),
            QMessageBox.StandardButton.No | QMessageBox.StandardButton.Yes)
        if answer != QMessageBox.StandardButton.Yes:
            return

        keys = [feature[versioned.pkey] for feature in layer.selectedFeatures()]
        try:
            with wait_cursor():
                self.tools.layerDB('doDelete', layer).execute(
                    sql.SQL('DELETE FROM {} WHERE {} = ANY(%s)').format(
                        sql.Identifier(versioned.schema, versioned.view), sql.Identifier(versioned.pkey)),
                    (keys,))
        except DbError as error:
            self.tools.show_error(self.tr('DB error'), error)
            return
        layer.removeSelection()
        layer.dataProvider().reloadData()
        layer.triggerRepaint()
        self.tools.setModified(self.layer_list)

    def doInit(self):
        layer = self.iface.activeLayer()
        if layer is None:
            QMessageBox.warning(None, '', self.tr('Please select a layer for versioning'))
            return
        if not self.tools.is_postgres(layer):
            QMessageBox.warning(None, '', self.tr('Please select a postgres layer for versioning'))
            return
        if self.tools.layerTable(layer).lstrip().startswith('('):
            QMessageBox.warning(None, self.tr('Layer error'),
                                self.tr('Please select a postgres layer for versioning.'))
            return

        schema = self.tools.layerSchema(layer)
        table = self.tools.layerTable(layer)
        try:
            db = self.tools.layerDB('doInit', layer)
            if not self.tools.check_PGVS_revision(db):
                return
            if self.tools.versionExists(layer):
                QMessageBox.information(None, '', self.tr(
                    'The layer: {0} was already versioned.\n'
                    'If you want to use the versioned layer, then add the\n'
                    'following table from the DB: {0}_version or \n'
                    'add the layer through the Load Versioned Layer button').format(layer.name()))
                return
            problem = self.tools.key_problem(layer)
            if problem is not None and not self.fix_key(db, problem):
                return
        except DbError as error:
            self.tools.show_error(self.tr('DB error'), error)
            return

        answer = QMessageBox.question(
            None, '', self.tr('Do you want to create the version environment for the table {0}?').format(
                schema + '.' + table),
            QMessageBox.StandardButton.Yes | QMessageBox.StandardButton.No)
        if answer != QMessageBox.StandardButton.Yes:
            return

        try:
            with wait_cursor():
                db.value('SELECT versions.pgvsinit(%s)', (qualified_name(schema, table),))
        except DbError as error:
            QMessageBox.warning(None, self.tr('Init Error'), self.tr(
                'Initialisation of table {0} failed!\n\nError:\n{1}').format(schema + '.' + table, error))
            return

        QMessageBox.information(None, 'Init', self.tr(
            'Init was successful!\n\n'
            'Editors need the role pgvs_editor (GRANT pgvs_editor TO <user>).\n'
            'Please reload the table {0} via Database -> PG Version!\n\n'
            'Further information on rights management can be found in sql/README.md').format(table))
        QgsProject.instance().removeMapLayer(layer.id())
        self.iface.mapCanvas().refreshAllLayers()

    def fix_key(self, db, problem):
        """Show why the table cannot be versioned and offer to run the
        SQL fix. True if the fix was applied."""
        if not problem.fix:
            QMessageBox.warning(None, self.tr('Warning'), problem.message)
            return False
        answer = QMessageBox.question(
            None, self.tr('Primary key'),
            problem.message + '\n\n' + problem.fix + '\n\n' +
            self.tr('Execute this SQL now? This needs the rights of the table owner.'),
            QMessageBox.StandardButton.Yes | QMessageBox.StandardButton.No)
        if answer != QMessageBox.StandardButton.Yes:
            return False
        try:
            with wait_cursor():
                db.execute(problem.fix)
        except DbError as error:
            QMessageBox.warning(None, self.tr('Primary key'), self.tr(
                'The SQL could not be executed:\n{0}').format(error))
            return False
        return True

    def doLoad(self):
        self.dlg = PgVersionLoadDialog(self)
        if self.dlg.exec() == QDialog.DialogCode.Accepted:
            self.set_actions(True)

    def doRollback(self, item):
        if item is None:
            QMessageBox.information(None, self.tr('Error'), self.tr('Please select a valid revision'))
            return
        layer, versioned = self._versioned_active_layer()
        if layer is None:
            return
        revision = int(item.text(0))

        answer = QMessageBox.question(
            None, '', self.tr('Are you sure to rollback to revision {0}?').format(revision),
            QMessageBox.StandardButton.Yes | QMessageBox.StandardButton.Cancel)
        if answer != QMessageBox.StandardButton.Yes:
            return
        if self.tools.isModified(layer):
            QMessageBox.warning(None, self.tr('Warning'), self.tr(
                'Layer {0} has uncommitted changes. Please commit them or revert to the '
                'HEAD revision before the rollback.').format(layer.name()))
            return

        try:
            with wait_cursor():
                self.tools.layerDB('doRollback', layer).value(
                    'SELECT versions.pgvsrollback(%s, %s)', (versioned.name, revision))
        except DbError as error:
            self.tools.show_error(self.tr('Rollback'), error)
            return
        self.LogViewDialog.close()
        layer.dataProvider().reloadData()
        layer.triggerRepaint()
        self.tools.setModified(self.layer_list)
        self.iface.messageBar().pushMessage(
            'Info', self.tr('Rollback to revision {0} was successful!').format(revision),
            level=Qgis.MessageLevel.Info, duration=3)

    def doCommit(self):
        layer, versioned = self._versioned_active_layer()
        if layer is None:
            return
        if not self.tools.isModified(layer):
            self.iface.messageBar().pushMessage(
                'Info', self.tr('No layer changes for committing, everything is OK'),
                level=Qgis.MessageLevel.Info, duration=3)
            return

        try:
            has_conflicts = self.tools.has_conflicts(layer)
        except DbError as error:
            self.tools.show_error(self.tr('DB error'), error)
            return

        if has_conflicts:
            self.w = ConflictWindow(layer, 'conflict', self)
            self.w.show()
            return

        dialog = CommitMessageDialog()
        if dialog.exec() != QDialog.DialogCode.Accepted:
            return
        try:
            with wait_cursor():
                conflicts = self.tools.layerDB('commit', layer).query(
                    'SELECT * FROM versions.pgvscommit(%s, %s)', (versioned.name, dialog.message()))
        except DbError as error:
            self.tools.show_error(self.tr('Commit'), error)
            return
        if conflicts:
            # somebody committed in the meantime
            self.w = ConflictWindow(layer, 'conflict', self)
            self.w.show()
            return

        layer.dataProvider().reloadData()
        self.tools.layerRepaint()
        self.tools.setModified(self.layer_list)
        self.iface.messageBar().pushMessage(
            'Info', self.tr('Commit of your changes was successful'),
            level=Qgis.MessageLevel.Info, duration=3)

    def doCheckout(self, revision, tag=None):
        if revision is None:
            QMessageBox.information(None, self.tr('Error'), self.tr('Please select a valid revision'))
            return
        layer, versioned = self._versioned_active_layer()
        if layer is None:
            return
        revision = int(revision)
        answer = QMessageBox.question(
            None, '', self.tr('Are you sure to checkout the layer to revision {0}?').format(revision),
            QMessageBox.StandardButton.Yes | QMessageBox.StandardButton.Cancel)
        if answer != QMessageBox.StandardButton.Yes:
            return

        with wait_cursor():
            # A QGIS query layer needs literal SQL: the name is quoted with
            # quote_ident, the revision is an int.
            query = 'SELECT * FROM versions.pgvscheckout(NULL::{0}, {1})'.format(  # nosec B608
                qualified_name(versioned.schema, versioned.table), revision)
            uri = QgsDataSourceUri(layer.source())
            uri.setDataSource('', '(%s\n)' % query, versioned.geom or '', '', versioned.pkey)
            suffix = ' (Tag: %s)' % tag if tag else ' (Revision: %s)' % revision
            checkout = QgsVectorLayer(uri.uri(False), versioned.table + suffix, 'postgres')
            if checkout.isValid():
                QgsProject.instance().addMapLayer(checkout)

        if checkout.isValid():
            self.iface.messageBar().pushMessage(
                'Info', self.tr('Checkout to revision {0} was successful!').format(revision),
                level=Qgis.MessageLevel.Info, duration=3)
        else:
            self.iface.messageBar().pushMessage(
                'Warning', self.tr('Something went wrong during checkout to revision {0}!').format(revision),
                level=Qgis.MessageLevel.Warning, duration=3)
        self.LogViewDialog.close()

    def doRevert(self):
        layer, versioned = self._versioned_active_layer()
        if layer is None:
            return
        if not self.tools.isModified(layer):
            self.iface.messageBar().pushMessage(
                'Warning', self.tr('The selected Layer is already at the HEAD Revision.'),
                level=Qgis.MessageLevel.Warning, duration=3)
            return
        answer = QMessageBox.question(
            None, '', self.tr('Are you sure to revert to the HEAD revision?'),
            QMessageBox.StandardButton.Yes | QMessageBox.StandardButton.Cancel)
        if answer != QMessageBox.StandardButton.Yes:
            return
        try:
            head = self.tools.layerDB('revert', layer).value(
                'SELECT versions.pgvsrevert(%s)', (versioned.name,))
        except DbError as error:
            self.tools.show_error(self.tr('Revert'), error)
            return
        layer.dataProvider().reloadData()
        layer.triggerRepaint()
        self.tools.setModified(self.layer_list)
        self.iface.messageBar().pushMessage(
            'Info', self.tr('All changes are set back to the HEAD revision: {0}').format(head),
            level=Qgis.MessageLevel.Info, duration=3)

    def doLogView(self):
        layer, versioned = self._versioned_active_layer()
        if layer is None:
            return
        try:
            self.LogViewDialog.setLayer(layer)
            self.LogViewDialog.createTagList()
            self.LogViewDialog.showLog()
        except DbError as error:
            self.tools.show_error(self.tr('DB error'), error)
            return
        self.LogViewDialog.show()

    def doDiff(self):
        layer, versioned = self._versioned_active_layer()
        if layer is None:
            return
        if not self.tools.isModified(layer):
            self.iface.messageBar().pushMessage(
                'Warning', self.tr('The selected Layer is at the HEAD Revision.'),
                level=Qgis.MessageLevel.Warning, duration=3)
            return

        with wait_cursor():
            db = self.tools.layerDB('diff', layer)
            head = int(db.value('SELECT head_revision FROM versions.version_tables WHERE version_table_id = %s',
                                (versioned.version_table_id,)))
            with open(os.path.join(self.plugin_path, 'sql', 'diff.sql'), encoding='utf-8') as f:
                query = f.read().format(
                    table=qualified_name(versioned.schema, versioned.table),
                    view=qualified_name(versioned.schema, versioned.view),
                    log=qualified_name('versions', versioned.log_name),
                    pkey=quote_ident(versioned.pkey),
                    head=head)
            query = '\n'.join(line for line in query.splitlines() if not line.startswith('--'))

            uri = QgsDataSourceUri(layer.source())
            uri.setDataSource('', '(%s\n)' % query, versioned.geom or '', '', 'rownum')
            name = versioned.table + ' (Diff to HEAD Revision)'
            diff_layer = QgsVectorLayer(uri.uri(False), name, 'postgres')
            mem_layer = self.tools.create_memory_layer(diff_layer, name) if diff_layer.isValid() else None

        if mem_layer is None:
            self.LogViewDialog.close()
            return
        style = {
            Qgis.GeometryType.Point: 'diff_point.qml',
            Qgis.GeometryType.Line: 'diff_linestring.qml',
            Qgis.GeometryType.Polygon: 'diff_polygon.qml',
        }.get(layer.geometryType())
        if style:
            mem_layer.loadNamedStyle(os.path.join(self.plugin_path, 'legends', style))
        QgsProject.instance().addMapLayer(mem_layer)
        self.iface.messageBar().pushMessage(
            'Info', self.tr('Diff to HEAD revision was successful!'),
            level=Qgis.MessageLevel.Info, duration=3)
        self.LogViewDialog.close()

    def doDrop(self):
        layer, versioned = self._versioned_active_layer()
        if layer is None:
            return
        answer = QMessageBox.question(
            None, '', self.tr('Are you sure to to drop pgvs from the table {0}?').format(
                versioned.schema + '.' + versioned.table),
            QMessageBox.StandardButton.Yes | QMessageBox.StandardButton.Cancel)
        if answer != QMessageBox.StandardButton.Yes:
            return
        if self.tools.isModified(layer):
            QMessageBox.warning(None, self.tr('Warning'), self.tr(
                'Layer {0} has uncommited changes, please commit them or revert to HEAD revision').format(
                    layer.name()))
            return
        try:
            dropped = self.tools.layerDB('doDrop', layer).value(
                'SELECT versions.pgvsdrop(%s)', (versioned.name,))
        except DbError as error:
            self.tools.show_error(self.tr('Drop'), error)
            return
        if not dropped:
            QMessageBox.warning(None, self.tr('Warning'), self.tr(
                'Other users still have uncommitted changes in {0}. '
                'The versioning was not removed.').format(versioned.table))
            return

        name = layer.name()
        QgsProject.instance().removeMapLayer(layer.id())
        self.iface.messageBar().pushMessage(
            'Info', self.tr('Versioning for layer {0} dropped!').format(name),
            level=Qgis.MessageLevel.Info, duration=3)
        self.iface.mapCanvas().refreshAllLayers()

    def doIncrementalUpdate(self):
        selected = self.iface.layerTreeView().selectedLayers()
        if not selected or not self.tools.hasVersion(selected[0]):
            QMessageBox.information(None, self.tr('Error'),
                                    self.tr('Please select a versioned layer to upgrade'))
            return
        self.upgradeDlg = IncrementalLayerUpdateDialog(self)
        self.upgradeDlg.show()

    def doHelp(self):
        locale = self.locale if self.locale in HELP_LANGUAGES else 'en'
        help_dir = os.path.join(self.plugin_path, 'docs', 'help')
        with open(os.path.join(help_dir, 'style', 'style.css'), encoding='utf-8') as f:
            css = f.read()
        with open(os.path.join(help_dir, 'dokumentation_pgversion_QGIS3_%s.html' % locale),
                  encoding='utf-8') as f:
            html = f.read()
        self.helpDialog.textBrowser.setSearchPaths([help_dir])
        self.helpDialog.textBrowser.setHtml(html.replace('</head>', '<style>%s</style></head>' % css))
        self.helpDialog.show()

    def doAbout(self):
        self.about = DlgAbout(self.plugin_path)
        self.about.show()
