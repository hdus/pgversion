"""
Integration tests of the QGIS plugin against a real database.

Run with the Python of a QGIS installation, e.g.

    QT_QPA_PLATFORM=offscreen PGHOST=... PGUSER=postgres python3 -m pytest tests

Skipped where QGIS is not importable. Dialogs are answered automatically.
"""
import os
import sys

import pytest

qgis_core = pytest.importorskip('qgis.core')

from qgis.core import QgsDataSourceUri, QgsProject, QgsProviderRegistry, QgsVectorLayer  # noqa: E402
from qgis.gui import QgsMapCanvas  # noqa: E402
from qgis.PyQt.QtCore import QObject, pyqtSignal  # noqa: E402
from qgis.PyQt.QtWidgets import QApplication, QMainWindow, QMessageBox  # noqa: E402

from conftest import ROOT, create_parcels, connect  # noqa: E402

PLUGIN_PARENT = os.path.join(os.path.dirname(ROOT), '_qgis_plugins')

# dialogs that were opened while the busy cursor was shown (see plugin fixture)
busy_dialogs = []


@pytest.fixture(scope='session')
def qgis_app():
    os.environ.setdefault('QT_QPA_PLATFORM', 'offscreen')
    from qgis.testing import start_app
    app = start_app()
    # make the repository importable as package "pgversion"
    os.makedirs(PLUGIN_PARENT, exist_ok=True)
    link = os.path.join(PLUGIN_PARENT, 'pgversion')
    if not os.path.exists(link):
        os.symlink(ROOT, link)
    sys.path.insert(0, PLUGIN_PARENT)
    return app


class FakeIface(QObject):
    """The parts of QgisInterface the plugin uses."""
    currentLayerChanged = pyqtSignal(object)

    def __init__(self):
        super().__init__()
        self.main = QMainWindow()
        self.canvas = QgsMapCanvas(self.main)
        self.messages = []
        self.menu = []
        self._active = None
        self._selected = []

    def mainWindow(self):
        return self.main

    def mapCanvas(self):
        return self.canvas

    def messageBar(self):
        return self

    def pushMessage(self, title, text, level=0, duration=0):
        self.messages.append((title, text))

    def addToolBar(self, name):
        return self.main.addToolBar(name)

    def addPluginToDatabaseMenu(self, menu, action):
        self.menu.append(action)

    def removePluginDatabaseMenu(self, menu, action):
        self.menu.remove(action)

    def activeLayer(self):
        return self._active

    def setActiveLayer(self, layer):
        self._active = layer
        self._selected = [layer]
        self.currentLayerChanged.emit(layer)

    def layerTreeView(self):
        return self

    def selectedLayers(self):
        return self._selected


@pytest.fixture
def boxes(monkeypatch):
    """Answers every message box with Yes and records the texts."""
    shown = []
    busy_dialogs.clear()

    def record(kind):
        def box(parent, title, text, *args, **kwargs):
            shown.append((kind, title, text))
            if QApplication.overrideCursor() is not None:
                busy_dialogs.append((kind, title))
            return QMessageBox.StandardButton.Yes
        return staticmethod(box)

    for kind in ('question', 'warning', 'information', 'critical'):
        monkeypatch.setattr(QMessageBox, kind, record(kind))
    return shown


@pytest.fixture
def plugin(qgis_app, boxes, monkeypatch):
    import pgversion
    from pgversion.forms.CommitMessage import CommitMessageDialog

    def accept(dialog):
        if QApplication.overrideCursor() is not None:
            busy_dialogs.append(('commit dialog', ''))
        dialog.textEdit.setText('commit from QGIS')
        dialog.buttonBox_accepted()
        return dialog.result()
    monkeypatch.setattr(CommitMessageDialog, 'exec', accept)

    iface = FakeIface()
    plg = pgversion.classFactory(iface)
    plg.initGui()
    yield plg
    QgsProject.instance().removeAllMapLayers()
    plg.unload()
    # no dialog or message may appear while the busy cursor is shown
    assert busy_dialogs == []
    assert QApplication.overrideCursor() is None


def layer(db, user, table='parzellen_version', key='id', geom='geom', name='parzellen'):
    uri = QgsDataSourceUri()
    uri.setConnection(os.environ.get('PGHOST', 'localhost'), os.environ.get('PGPORT', '5432'),
                      db.name, user, '')
    uri.setDataSource('public', table, geom, '', key)
    lyr = QgsVectorLayer(uri.uri(False), name, 'postgres')
    assert lyr.isValid(), lyr.dataProvider().error().message()
    return lyr


def add(plugin, lyr):
    QgsProject.instance().addMapLayer(lyr)
    plugin.iface.setActiveLayer(lyr)
    return lyr


def edit(lyr, key, field, value):
    lyr.startEditing()
    feature = next(lyr.getFeatures('"id" = %d' % key))
    assert lyr.changeAttributeValue(feature.id(), lyr.fields().indexOf(field), value)
    assert lyr.commitChanges(), lyr.commitErrors()


# ---------------------------------------------------------------------------
def test_load_and_unload(plugin):
    assert len(plugin.iface.menu) == 11
    assert plugin.toolBar.actions()
    # icons come from files (no compiled Qt resources)
    assert all(not action.icon().isNull() for action in plugin.toolBar.actions())


def test_init_from_qgis(plugin, db):
    create_parcels(db)
    raw_id = add(plugin, layer(db, 'admin1', table='parzellen')).id()
    plugin.doInit()
    assert db.val("SELECT count(*) FROM versions.version_tables") == 1
    assert raw_id not in QgsProject.instance().mapLayers()       # removed after init


def test_install_offered_and_executed(plugin, qgis_app):
    """A database without pgvs: the plugin offers the installation."""
    import uuid
    name = 'pgvs_plain_' + uuid.uuid4().hex[:6]
    admin = connect('postgres')
    with admin.cursor() as cur:
        cur.execute(f'CREATE DATABASE {name}')
    try:
        from conftest import Db
        plain = Db(name)
        plain.run('CREATE EXTENSION postgis')
        create_parcels(plain, owner='postgres')
        add(plugin, layer(plain, os.environ.get('PGUSER', 'postgres'), table='parzellen'))
        plugin.doInit()
        dialog = plugin.tools.vsCheck
        assert dialog is not None and dialog.mode == 'install'
        dialog.btnUpdate_clicked()
        assert plain.val('SELECT versions.pgvsrevision()') == '3.0.0'
        plain.close()
    finally:
        with admin.cursor() as cur:
            cur.execute(f'DROP DATABASE {name} WITH (FORCE)')
        admin.close()


def test_load_dialog(plugin, parcels):
    from pgversion.forms.pgLoadVersion import PgVersionLoadDialog
    meta = QgsProviderRegistry.instance().providerMetadata('postgres')
    uri = QgsDataSourceUri()
    uri.setConnection(os.environ.get('PGHOST', 'localhost'), os.environ.get('PGPORT', '5432'),
                      parcels.name, 'user1', '')
    meta.saveConnection(meta.createConnection(uri.uri(False), {'saveUsername': True}), 'pgvs_test')
    try:
        dlg = PgVersionLoadDialog(plugin)
        dlg.cmbServer.setCurrentText('pgvs_test')
        assert dlg.lblDBUser.text() == 'user1'
        assert dlg.lst_tables.item(0).text() == 'public.parzellen'
        dlg.lst_tables.item(0).setSelected(True)
        dlg.buttonBox_accepted()
        loaded = QgsProject.instance().mapLayersByName('parzellen')
        assert len(loaded) == 1 and loaded[0].featureCount() == 5
        assert loaded[0].id() in plugin.layer_list
    finally:
        meta.deleteConnection('pgvs_test')


def test_edit_diff_commit(plugin, parcels):
    lyr = add(plugin, layer(parcels, 'user1'))
    assert lyr.id() in plugin.layer_list
    assert plugin.actionCommit.isEnabled()

    edit(lyr, 1, 'name', 'aus QGIS')
    assert lyr.name() == 'parzellen (modified)'

    plugin.doDiff()
    diffs = QgsProject.instance().mapLayersByName('parzellen (Diff to HEAD Revision)')
    assert len(diffs) == 1 and diffs[0].featureCount() == 2      # old and new state

    plugin.iface.setActiveLayer(lyr)
    plugin.doCommit()
    assert parcels.val('SELECT name FROM parzellen WHERE id = 1') == 'aus QGIS'
    assert parcels.val("SELECT logmsg FROM versions.pgvslogview('public.parzellen') LIMIT 1") == \
        'commit from QGIS'
    assert lyr.name() == 'parzellen'


def conflict_setup(plugin, parcels):
    """user1 edits objects 2, 3 and 4, user2 commits 2 (name), 3 (geometry)
    and deletes 4 in the meantime."""
    lyr = add(plugin, layer(parcels, 'user1'))
    edit(lyr, 2, 'name', 'mine')
    edit(lyr, 3, 'flaeche', 99)
    edit(lyr, 4, 'name', 'mine 4')
    parcels.run("UPDATE parzellen_version SET name = 'theirs' WHERE id = 2", user='user2')
    parcels.run("UPDATE parzellen_version SET geom = ST_Translate(geom, 5, 0) WHERE id = 3", user='user2')
    parcels.run("DELETE FROM parzellen_version WHERE id = 4", user='user2')
    parcels.run("SELECT * FROM versions.pgvscommit('public.parzellen', 'u2')", user='user2')
    plugin.doCommit()
    window = plugin.w
    assert window is not None
    return lyr, window


def table_rows(window):
    return {window.tblCompare.item(r, 0).text(): [window.tblCompare.item(r, c).text() for c in (1, 2, 3)]
            for r in range(window.tblCompare.rowCount())}


def test_conflict_details(plugin, parcels):
    lyr, window = conflict_setup(plugin, parcels)
    details = {c.key: c for c in plugin.tools.conflict_details(lyr)}
    assert sorted(details) == [2, 3, 4]
    name = details[2]
    assert name.base_revision == 0 and name.theirs.revision == 1
    assert (name.base.values['name'], name.mine.values['name'], name.theirs.values['name']) == \
        ('P2', 'mine', 'theirs')
    assert name.mine_changed('name') and name.theirs_changed('name')
    assert not name.mine_changed_geometry() and not name.theirs_changed_geometry()
    geometry = details[3]
    assert geometry.mine_changed('flaeche') and not geometry.theirs_changed('flaeche')
    assert geometry.theirs_changed_geometry() and not geometry.mine_changed_geometry()
    assert details[4].theirs.deleted and not details[4].mine.deleted
    window.close()


def test_conflict_window_shows_versions(plugin, parcels):
    lyr, window = conflict_setup(plugin, parcels)
    assert window.lstObjects.count() == 3
    assert window.lblTitle.text() == '3 conflicts in parzellen'
    assert window.current == 2                         # first open object selected
    assert 'changed by both' in window.lstObjects.item(0).text()
    assert table_rows(window) == {'name': ['P2', 'mine', 'theirs']}   # only changed attributes
    window.chkOnlyChanged.setChecked(False)
    assert set(table_rows(window)) == {'Geometry', 'name', 'flaeche'}
    assert not window.bands['mine'].asGeometry().isEmpty()
    assert all(not a.icon().isNull() for a in window.toolbar.actions() if a.text())

    window.select(3)
    assert window.lblMapNote.text() == 'Only user2 changed the geometry.'
    window.select(4)
    assert 'deleted by user2' in window.lstObjects.item(2).text()
    assert window.btnTheirs.text() == 'Take the deletion by user2'
    assert table_rows(window)['Object'] == ['exists', 'changed', 'deleted']
    assert window.bands['theirs'].asGeometry().isEmpty()
    window.close()


def test_conflict_window_decisions_apply_and_commit(plugin, parcels):
    lyr, window = conflict_setup(plugin, parcels)
    assert not window.btnApply.isEnabled()
    window.btnMine.click()                            # object 2: mine
    assert window.decisions == {2: 'mine'}
    assert window.btnMine.isChecked() and window.btnMine.text().startswith('✓')
    assert window.progress.value() == 1
    window.select(4)
    window.btnTheirs.click()                          # object 4: deletion of user2
    assert not window.btnApply.isEnabled()
    window.btnAllTheirs.click()                       # object 3 (still open): theirs
    assert window.decisions == {2: 'mine', 3: 'theirs', 4: 'theirs'}
    assert window.btnApply.isEnabled()

    window.btnApply.click()                           # resolves and starts the commit
    assert parcels.val('SELECT name FROM parzellen WHERE id = 2') == 'mine'
    assert parcels.val('SELECT flaeche FROM parzellen WHERE id = 3') == 30      # mine discarded
    assert parcels.val('SELECT count(*) FROM parzellen WHERE id = 4') == 0
    assert parcels.val("SELECT count(*) FROM versions.public_parzellen_version_log "
                       "WHERE NOT commit") == 0


def test_conflict_window_cancel_changes_nothing(plugin, parcels):
    lyr, window = conflict_setup(plugin, parcels)
    window.btnAllMine.click()
    window.btnCancel.click()
    assert parcels.val("SELECT count(*) FROM versions.public_parzellen_version_log "
                       "WHERE NOT commit AND project = 'user1'") == 3
    assert parcels.val('SELECT name FROM parzellen WHERE id = 2') == 'theirs'


def test_resolve_conflicts_is_atomic(plugin, parcels, monkeypatch):
    from pgversion.dbtools.dbtools import DbError
    lyr, window = conflict_setup(plugin, parcels)
    db = plugin.tools.layerDB('test', lyr)
    calls = []
    original = db.execute

    def failing(statement, params=None):
        if 'pgvsmerge' in statement:
            calls.append(params)
            if len(calls) == 2:
                raise DbError('simulated failure')
        return original(statement, params)
    monkeypatch.setattr(db, 'execute', failing)
    with pytest.raises(DbError):
        plugin.tools.resolve_conflicts(lyr, {2: 'theirs', 3: 'theirs', 4: 'theirs'})
    monkeypatch.undo()
    # the first merge was rolled back with the failing second one
    assert parcels.val("SELECT count(*) FROM versions.pgvscheck('public.parzellen')", user='user1') == 3
    window.close()


def test_logview_checkout_tag_rollback(plugin, parcels):
    lyr = add(plugin, layer(parcels, 'user1'))
    edit(lyr, 3, 'name', 'r1')
    plugin.doCommit()

    plugin.doLogView()
    log = plugin.LogViewDialog
    assert log.treeWidget.topLevelItemCount() == 2
    assert log.treeWidget.topLevelItem(0).text(0) == '1'

    plugin.doCheckout('0')
    checkout = QgsProject.instance().mapLayersByName('parzellen (Revision: 0)')
    assert len(checkout) == 1 and checkout[0].isValid()
    names = {f['id']: f['name'] for f in checkout[0].getFeatures()}
    assert names[3] == 'P3'

    log.treeWidget.setCurrentItem(log.treeWidget.topLevelItem(0))      # revision 1
    from qgis.PyQt.QtWidgets import QInputDialog
    original = QInputDialog.getText
    QInputDialog.getText = staticmethod(lambda *a, **k: ('Etappe 1', True))
    try:
        log.setTag()
    finally:
        QInputDialog.getText = original
    assert 'Etappe 1' in [log.cmbTags.itemText(i) for i in range(log.cmbTags.count())]

    plugin.iface.setActiveLayer(lyr)
    plugin.doRollback(log.treeWidget.topLevelItem(1))            # revision 0
    assert parcels.val('SELECT name FROM parzellen WHERE id = 3') == 'P3'
    assert parcels.val('SELECT head_revision FROM versions.version_tables') == 2


def test_revert_and_delete(plugin, parcels):
    lyr = add(plugin, layer(parcels, 'user1'))
    edit(lyr, 4, 'name', 'weg damit')
    plugin.doRevert()
    assert next(lyr.getFeatures('"id" = 4'))['name'] == 'P4'
    assert lyr.name() == 'parzellen'

    lyr.startEditing()
    lyr.selectByExpression('"id" IN (4, 5)')
    plugin.SelectionChanged()
    assert plugin.actionDelete.isEnabled()
    plugin.doDelete()
    lyr.rollBack()
    assert parcels.val('SELECT count(*) FROM parzellen_version', user='user1') == 3
    assert parcels.val('SELECT count(*) FROM parzellen') == 5          # not committed yet


def test_incremental_update_from_memory_layer(plugin, parcels):
    lyr = add(plugin, layer(parcels, 'user1'))
    source = QgsVectorLayer('Polygon?crs=EPSG:2056&field=name:string&field=flaeche:double',
                            'neue_daten', 'memory')
    from qgis.core import QgsFeature, QgsGeometry
    features = []
    for f in lyr.getFeatures():
        if f['id'] == 2:
            continue                                   # removed in the new data
        new = QgsFeature(source.fields())
        new.setGeometry(QgsGeometry(f.geometry()))
        new.setAttributes([f['name'], float(f['flaeche'])])
        features.append(new)
    source.dataProvider().addFeatures(features)
    QgsProject.instance().addMapLayer(source)

    from pgversion.forms.incrementalLayerUpdate import IncrementalLayerUpdateDialog
    plugin.iface.setActiveLayer(lyr)
    dlg = IncrementalLayerUpdateDialog(plugin)
    dlg.mMapLayerComboBox.setLayer(source)
    dlg.doApply()
    assert parcels.val('SELECT count(*) FROM parzellen_version', user='user1') == 4
    # the temporary import table is gone
    assert parcels.val("SELECT count(*) FROM pg_tables WHERE tablename LIKE 'pgvs_import_%'") == 0
    assert lyr.name() == 'parzellen (modified)'


def test_drop(plugin, parcels, boxes):
    lyr_id = add(plugin, layer(parcels, 'admin1')).id()
    plugin.doDrop()
    assert parcels.val('SELECT count(*) FROM versions.version_tables') == 0
    assert lyr_id not in QgsProject.instance().mapLayers()


def test_upgrade_offered_for_2x(plugin, legacy_db, boxes):
    from test_upgrade import build_legacy_history
    build_legacy_history(legacy_db)

    # an editor gets the upgrade dialog, but may not run it
    add(plugin, layer(legacy_db, 'user1'))
    plugin.doCommit()
    dialog = plugin.tools.vsCheck
    assert dialog is not None and dialog.mode == 'upgrade'
    dialog.btnUpdate_clicked()
    assert boxes[-1][0] == 'warning' and 'error' in boxes[-1][2].lower()
    assert legacy_db.val('SELECT versions.pgvsrevision()') == '2.1.22'

    # the administrator upgrades, afterwards the editor works normally
    plugin.tools.vsCheck = None
    add(plugin, layer(legacy_db, os.environ.get('PGUSER', 'postgres'), name='admin'))
    plugin.doLogView()
    plugin.tools.vsCheck.btnUpdate_clicked()
    assert legacy_db.val('SELECT versions.pgvsrevision()') == '3.0.0'

    editor = QgsProject.instance().mapLayersByName('parzellen (modified)')[0]
    plugin.iface.setActiveLayer(editor)
    plugin.doCommit()                       # pending work from 2.x is committed
    assert legacy_db.val('SELECT name FROM parzellen WHERE id = 4') == 'pending1'


# ---------------------------------------------------------------------------
# tables that do not meet the requirements: clear reason and working fix
# ---------------------------------------------------------------------------
def warnings(boxes):
    return [b[2] for b in boxes if b[0] == 'warning']


KEY_CASES = [
    # integer key without sequence (e.g. imported "fid")
    ('CREATE TABLE gebaeude (fid integer PRIMARY KEY, art text, geom geometry(Point, 2056));', 'has no sequence'),
    # no primary key at all
    ('CREATE TABLE gebaeude (fid integer, art text, geom geometry(Point, 2056));', 'has no primary key'),
]


def make_gebaeude(db, ddl):
    db.run(ddl + """
        INSERT INTO gebaeude SELECT g, 'A', ST_SetSRID(ST_MakePoint(2600000 + g, 1200000), 2056)
          FROM generate_series(1, 3) g;
        ALTER TABLE gebaeude OWNER TO admin1;""")


@pytest.mark.parametrize('ddl, expected', KEY_CASES)
def test_init_offers_key_fix_and_versions_table(plugin, db, boxes, ddl, expected):
    make_gebaeude(db, ddl)
    add(plugin, layer(db, 'admin1', table='gebaeude', key=''))
    boxes.clear()
    plugin.doInit()          # every question is answered with Yes

    offer = [b for b in boxes if b[0] == 'question' and b[1] == 'Primary key']
    assert len(offer) == 1 and expected in offer[0][2] and 'ALTER TABLE' in offer[0][2]
    assert warnings(boxes) == []
    assert db.val("SELECT count(*) FROM versions.version_tables WHERE version_table_name = 'gebaeude'") == 1
    # new objects get keys that do not collide with the existing ones
    db.run("INSERT INTO gebaeude_version (art) VALUES ('neu')", user='user1')
    db.run("SELECT * FROM versions.pgvscommit('public.gebaeude', 'neu')", user='user1')
    assert db.val('SELECT count(*) FROM gebaeude') == 4


def test_key_fix_declined_changes_nothing(plugin, db, boxes, monkeypatch):
    make_gebaeude(db, KEY_CASES[0][0])
    add(plugin, layer(db, 'admin1', table='gebaeude', key=''))
    monkeypatch.setattr(QMessageBox, 'question',
                        staticmethod(lambda *a, **k: QMessageBox.StandardButton.No))
    plugin.doInit()
    assert db.val("SELECT attidentity FROM pg_attribute WHERE attrelid = 'gebaeude'::regclass "
                  "AND attname = 'fid'") == ''
    assert db.val('SELECT count(*) FROM versions.version_tables') == 0


def test_key_fix_without_owner_rights_reports_error(plugin, db, boxes):
    make_gebaeude(db, KEY_CASES[0][0])
    db.run('GRANT SELECT ON gebaeude TO user1')
    add(plugin, layer(db, 'user1', table='gebaeude', key=''))
    boxes.clear()
    plugin.doInit()
    assert any('could not be executed' in w for w in warnings(boxes))
    assert db.val('SELECT count(*) FROM versions.version_tables') == 0


def test_init_of_view_is_refused_with_reason(plugin, db, boxes):
    create_parcels(db)
    db.run('CREATE VIEW parzellen_v AS SELECT * FROM parzellen; ALTER VIEW parzellen_v OWNER TO admin1;')
    add(plugin, layer(db, 'admin1', table='parzellen_v', key='id'))
    boxes.clear()
    plugin.doInit()
    assert any('not a table' in w for w in warnings(boxes))


# ---------------------------------------------------------------------------
# incremental update: progress and cancelling
# ---------------------------------------------------------------------------
def memory_copy(lyr, n_skip=2):
    """Memory layer with the objects of lyr except id n_skip."""
    from qgis.core import QgsFeature, QgsGeometry
    source = QgsVectorLayer('Polygon?crs=EPSG:2056&field=name:string&field=flaeche:double',
                            'neue_daten', 'memory')
    features = []
    for f in lyr.getFeatures():
        if f['id'] == n_skip:
            continue
        new = QgsFeature(source.fields())
        new.setGeometry(QgsGeometry(f.geometry()))
        new.setAttributes([f['name'], float(f['flaeche'])])
        features.append(new)
    source.dataProvider().addFeatures(features)
    QgsProject.instance().addMapLayer(source)
    return source


def update_dialog(plugin, lyr, source):
    from pgversion.forms.incrementalLayerUpdate import IncrementalLayerUpdateDialog
    plugin.iface.setActiveLayer(lyr)
    dlg = IncrementalLayerUpdateDialog(plugin)
    dlg.mMapLayerComboBox.setLayer(source)
    return dlg


def import_tables(db):
    return db.val("SELECT count(*) FROM pg_tables WHERE tablename LIKE 'pgvs_import_%'")


def test_incremental_update_shows_progress(plugin, parcels):
    lyr = add(plugin, layer(parcels, 'user1'))
    dlg = update_dialog(plugin, lyr, memory_copy(lyr))
    values, texts = [], []
    dlg.progressBar.valueChanged.connect(values.append)
    original = dlg._status
    dlg._status = lambda text, value=None: (texts.append(text), original(text, value))
    dlg.doApply()
    assert max(values) == 100                                   # import ran to the end
    assert import_tables(parcels) == 0                          # temporary table is gone
    assert any(t.startswith('Importing') for t in texts)
    assert any(t.startswith('Comparing') for t in texts)
    assert not dlg.running and dlg.progressBar.isHidden()
    assert parcels.val('SELECT count(*) FROM parzellen_version', user='user1') == 4


def test_incremental_update_cancel_during_import(plugin, parcels):
    lyr = add(plugin, layer(parcels, 'user1'))
    dlg = update_dialog(plugin, lyr, memory_copy(lyr))
    dlg.BATCH = 1                     # one object per batch: cancel hits the import
    dlg.progressBar.valueChanged.connect(lambda v: dlg.cancel() if v >= 25 and not dlg.cancelled else None)
    dlg.doApply()
    assert dlg.cancelled and not dlg.running
    assert import_tables(parcels) == 0
    assert parcels.val('SELECT count(*) FROM parzellen_version', user='user1') == 5
    assert parcels.val('SELECT count(*) FROM versions.public_parzellen_version_log WHERE NOT commit') == 0
    assert any('cancelled' in m[1] for m in plugin.iface.messages)


def test_incremental_update_cancel_during_comparison(plugin, parcels, monkeypatch):
    from qgis.PyQt.QtCore import QTimer
    lyr = add(plugin, layer(parcels, 'user1'))
    dlg = update_dialog(plugin, lyr, memory_copy(lyr))
    # make the comparison slow enough to hit it with the cancel
    monkeypatch.setattr(dlg, 'compare_statement',
                        lambda: 'SELECT versions.pgvsincrementalupdate(%s, %s), pg_sleep(30)')
    QTimer.singleShot(1500, dlg.cancel)
    import time
    started = time.monotonic()
    dlg.doApply()
    assert time.monotonic() - started < 15                     # server query was cancelled
    assert dlg.cancelled and not dlg.running
    assert import_tables(parcels) == 0
    # one transaction: nothing of the comparison remains
    assert parcels.val('SELECT count(*) FROM versions.public_parzellen_version_log WHERE NOT commit') == 0
    assert any('cancelled' in m[1] for m in plugin.iface.messages)


def test_incremental_update_reports_missing_columns(plugin, parcels, boxes):
    lyr = add(plugin, layer(parcels, 'user1'))
    source = QgsVectorLayer('Polygon?crs=EPSG:2056&field=name:string', 'ohne_flaeche', 'memory')
    QgsProject.instance().addMapLayer(source)
    dlg = update_dialog(plugin, lyr, source)
    boxes.clear()
    dlg.doApply()
    assert any('lacks the columns: flaeche' in b[2] for b in boxes)
    assert import_tables(parcels) == 0


def test_incremental_update_transforms_crs(plugin, parcels):
    """A source in another CRS is transformed to the CRS of the versioned layer."""
    from qgis.core import QgsCoordinateReferenceSystem, QgsCoordinateTransform, QgsFeature, QgsGeometry
    lyr = add(plugin, layer(parcels, 'user1'))
    source = QgsVectorLayer('Polygon?crs=EPSG:4326&field=name:string&field=flaeche:double', 'wgs', 'memory')
    tr = QgsCoordinateTransform(lyr.crs(), QgsCoordinateReferenceSystem('EPSG:4326'), QgsProject.instance())
    f = QgsFeature(source.fields())
    g = QgsGeometry.fromWkt('POLYGON((2650000 1200000, 2650010 1200000, 2650010 1200010, 2650000 1200000))')
    g.transform(tr)
    f.setGeometry(g)
    f.setAttributes(['weit weg', 1.0])
    source.dataProvider().addFeatures([f])
    QgsProject.instance().addMapLayer(source)
    dlg = update_dialog(plugin, lyr, source)
    dlg.doApply()
    x = parcels.val("SELECT round(ST_XMin(geom)) FROM parzellen_version WHERE name = 'weit weg'", user='user1')
    assert x == 2650000


# ---------------------------------------------------------------------------
# German user interface
# ---------------------------------------------------------------------------
@pytest.fixture
def german_plugin(qgis_app, boxes, monkeypatch):
    from qgis.PyQt.QtCore import QSettings
    settings = QSettings()
    old = settings.value('locale/userLocale')
    settings.setValue('locale/userLocale', 'de_CH')
    import pgversion
    iface = FakeIface()
    plg = pgversion.classFactory(iface)
    plg.initGui()
    yield plg
    QgsProject.instance().removeAllMapLayers()
    plg.unload()
    settings.setValue('locale/userLocale', old or 'en')


def test_german_user_interface(german_plugin, db, boxes):
    texts = [a.text() for a in german_plugin.actionList]
    assert 'Änderungen übergeben' in texts
    assert 'Die Ebene zur Versionierung vorbereiten' in texts
    assert 'Inkrementelle Aktualisierung der Ebene' in texts
    # a message with placeholders from the new code
    db.run("""CREATE TABLE gebaeude (fid integer PRIMARY KEY, art text, geom geometry(Point, 2056));
              ALTER TABLE gebaeude OWNER TO admin1;""")
    add(german_plugin, layer(db, 'admin1', table='gebaeude', key=''))
    boxes.clear()
    german_plugin.doInit()
    question = [b for b in boxes if b[1] == 'Primärschlüssel'][0][2]
    assert 'hat keine Sequenz' in question and '"public"."gebaeude"."fid"' in question


@pytest.mark.parametrize('lang, title', [('de', 'PostGIS-Versionierung'), ('en', 'PostGIS versioning'),
                                         ('fr', 'Versionnement PostGIS'), ('es', 'Versionado de PostGIS'),
                                         ('it', 'PostGIS versioning')])
def test_help_language(plugin, lang, title):
    plugin.locale = lang
    plugin.doHelp()
    assert title in plugin.helpDialog.textBrowser.toPlainText()
    plugin.helpDialog.close()
