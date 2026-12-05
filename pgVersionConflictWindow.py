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

Conflict window: one entry per object in conflict, the three versions of
the selected object (base, mine, theirs) on a map and side by side in a
table, a decision per object, and one action that applies all decisions
and starts the commit.
"""
from qgis.core import (Qgis, QgsApplication, QgsGeometry, QgsRectangle, QgsSingleSymbolRenderer,
                       QgsSymbol)
from qgis.gui import QgsMapCanvas, QgsMapToolPan, QgsMapToolZoom, QgsRubberBand
from qgis.PyQt.QtCore import QSettings, Qt
from qgis.PyQt.QtGui import QBrush, QColor, QFont, QPainter, QPen, QPixmap
from qgis.PyQt.QtWidgets import (QAbstractItemView, QCheckBox, QFrame, QHBoxLayout,
                                 QHeaderView, QLabel, QListWidget, QListWidgetItem,
                                 QMainWindow, QMessageBox, QProgressBar, QPushButton,
                                 QSplitter, QTableWidget, QTableWidgetItem, QVBoxLayout,
                                 QWidget)

from .dbtools.dbtools import DbError
from .pgVersionTools import wait_cursor

try:
    from qgis.PyQt.QtGui import QAction          # Qt6 (QGIS 4)
except ImportError:
    from qgis.PyQt.QtWidgets import QAction      # Qt5 (QGIS 3)

MINE, THEIRS = 'mine', 'theirs'

# colours: base grey dashed, mine orange, theirs blue (differ in lightness too)
BASE_COLOR = QColor('#6B7280')
MINE_COLOR = QColor('#C2410C')
THEIRS_COLOR = QColor('#1D4ED8')
MINE_TINT = QColor('#FFF1E6')
THEIRS_TINT = QColor('#EAF0FF')
OPEN_TINT = QColor('#F3F4F6')
TEXT_ON_TINT = QColor('#1F2933')

BUTTON_STYLE = (
    'QPushButton {{ min-height: 40px; padding: 6px 14px; font-weight: 600; color: {text};'
    ' background: #FFFFFF; border: 1px solid {border}; border-radius: 6px; }}'
    ' QPushButton:checked {{ background: {tint}; border: 2px solid {color}; }}'
    ' QPushButton:disabled {{ color: #9CA3AF; border-color: #E5E7EB; }}')
APPLY_STYLE = (
    'QPushButton { min-height: 32px; padding: 4px 16px; font-weight: 600; color: #FFFFFF;'
    ' background: #1F2933; border: none; border-radius: 6px; }'
    ' QPushButton:disabled { color: #6B7280; background: #E5E7EB; }')


def _swatch(color, width, dashed=False):
    """Small line sample for the map legend."""
    pixmap = QPixmap(24, 12)
    pixmap.fill(Qt.GlobalColor.transparent)
    painter = QPainter(pixmap)
    pen = QPen(color, width)
    if dashed:
        pen.setStyle(Qt.PenStyle.DashLine)
    painter.setPen(pen)
    painter.drawLine(1, 6, 23, 6)
    painter.end()
    return pixmap


def _value_text(value):
    return 'NULL' if value is None else str(value)


class ConflictWindow(QMainWindow):
    """Shows the conflicting versions of objects and resolves them."""

    def __init__(self, layer, type='conflict', parent=None):
        QMainWindow.__init__(self)
        self.iface = parent.iface
        self.layer = layer
        self.parent = parent
        self.tools = parent.tools
        self.versioned = self.tools.versioned_table(layer)
        self.conflicts = {}             # objectkey -> Conflict, in list order
        self.decisions = {}             # objectkey -> MINE | THEIRS
        self.current = None             # objectkey shown on the right
        self.notice = ''

        self.setWindowTitle(self.tr('Resolve conflicts – {0}').format(layer.name()))
        self.resize(1200, 820)
        self._build_ui()
        if type == 'conflict':
            self.load()

    # -----------------------------------------------------------------
    # user interface
    # -----------------------------------------------------------------
    def _build_ui(self):
        central = QWidget()
        root = QVBoxLayout(central)
        root.setContentsMargins(12, 8, 12, 8)
        root.setSpacing(10)
        self.setCentralWidget(central)

        # header: what happened and how far the user is
        header = QHBoxLayout()
        texts = QVBoxLayout()
        self.lblTitle = QLabel()
        font = self.lblTitle.font()
        font.setPointSizeF(font.pointSizeF() * 1.35)
        font.setWeight(QFont.Weight.DemiBold)
        self.lblTitle.setFont(font)
        self.lblIntro = QLabel()
        self.lblIntro.setWordWrap(True)
        texts.addWidget(self.lblTitle)
        texts.addWidget(self.lblIntro)
        header.addLayout(texts, 1)
        state = QVBoxLayout()
        state.addStretch(1)
        self.lblProgress = QLabel()
        self.progress = QProgressBar()
        self.progress.setTextVisible(False)
        self.progress.setFixedHeight(8)
        self.progress.setFixedWidth(220)
        state.addWidget(self.lblProgress)
        state.addWidget(self.progress)
        header.addLayout(state)
        root.addLayout(header)

        splitter = QSplitter(Qt.Orientation.Horizontal)
        root.addWidget(splitter, 1)

        # left: the objects in conflict and the bulk decisions
        left = QWidget()
        left_layout = QVBoxLayout(left)
        left_layout.setContentsMargins(0, 0, 0, 0)
        left_layout.addWidget(self._caption(self.tr('Objects in conflict')))
        self.lstObjects = QListWidget()
        self.lstObjects.setSpacing(2)
        self.lstObjects.setWordWrap(True)
        self.lstObjects.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        self.lstObjects.currentItemChanged.connect(self._object_selected)
        left_layout.addWidget(self.lstObjects, 1)
        left_layout.addWidget(QLabel(self.tr('For all open objects:')))
        self.btnAllMine = QPushButton(self.tr('Keep my version'))
        self.btnAllTheirs = QPushButton(self.tr('Take the other version'))
        self.btnAllMine.setStyleSheet(self._button_style(MINE_COLOR, MINE_TINT, '#9A3412', '#E5B79B'))
        self.btnAllTheirs.setStyleSheet(self._button_style(THEIRS_COLOR, THEIRS_TINT, '#1E40AF', '#A9BDF2'))
        self.btnAllMine.clicked.connect(lambda: self.decide_open(MINE))
        self.btnAllTheirs.clicked.connect(lambda: self.decide_open(THEIRS))
        left_layout.addWidget(self.btnAllMine)
        left_layout.addWidget(self.btnAllTheirs)
        left.setMinimumWidth(260)
        splitter.addWidget(left)

        # right: map, comparison, decision
        right = QWidget()
        right_layout = QVBoxLayout(right)
        right_layout.setContentsMargins(0, 0, 0, 0)
        details = QSplitter(Qt.Orientation.Vertical)
        right_layout.addWidget(details, 1)
        details.addWidget(self._build_map())
        details.addWidget(self._build_table())
        details.setSizes([360, 260])

        decision = QHBoxLayout()
        self.btnMine = QPushButton()
        self.btnTheirs = QPushButton()
        for button in (self.btnMine, self.btnTheirs):
            button.setCheckable(True)
            decision.addWidget(button, 1)
        self.btnMine.setStyleSheet(self._button_style(MINE_COLOR, MINE_TINT, '#9A3412', '#E5B79B'))
        self.btnTheirs.setStyleSheet(self._button_style(THEIRS_COLOR, THEIRS_TINT, '#1E40AF', '#A9BDF2'))
        self.btnMine.clicked.connect(lambda: self.decide(self.current, MINE))
        self.btnTheirs.clicked.connect(lambda: self.decide(self.current, THEIRS))
        right_layout.addLayout(decision)
        splitter.addWidget(right)
        splitter.setStretchFactor(1, 1)
        splitter.setSizes([300, 900])

        # footer
        line = QFrame()
        line.setFrameShape(QFrame.Shape.HLine)
        root.addWidget(line)
        footer = QHBoxLayout()
        self.lblFooter = QLabel()
        self.lblFooter.setWordWrap(True)
        footer.addWidget(self.lblFooter, 1)
        self.btnCancel = QPushButton(self.tr('Cancel'))
        self.btnCancel.clicked.connect(self.close)
        self.btnApply = QPushButton(self.tr('Apply and commit …'))
        self.btnApply.setStyleSheet(APPLY_STYLE)
        self.btnApply.clicked.connect(self.apply)
        footer.addWidget(self.btnCancel)
        footer.addWidget(self.btnApply)
        root.addLayout(footer)

    def _build_map(self):
        box = QFrame()
        box.setFrameShape(QFrame.Shape.StyledPanel)
        layout = QVBoxLayout(box)
        layout.setContentsMargins(6, 6, 6, 6)

        legend = QHBoxLayout()
        self.lblObject = QLabel()
        bold = self.lblObject.font()
        bold.setWeight(QFont.Weight.DemiBold)
        self.lblObject.setFont(bold)
        legend.addWidget(self.lblObject)
        legend.addSpacing(12)
        self.lblLegendBase = QLabel()
        self.lblLegendMine = QLabel(self.tr('My version'))
        self.lblLegendTheirs = QLabel()
        for label, color, width, dashed in ((self.lblLegendBase, BASE_COLOR, 2, True),
                                            (self.lblLegendMine, MINE_COLOR, 3, False),
                                            (self.lblLegendTheirs, THEIRS_COLOR, 3, False)):
            sample = QLabel()
            sample.setPixmap(_swatch(color, width, dashed))
            legend.addWidget(sample)
            legend.addWidget(label)
            legend.addSpacing(8)
        legend.addStretch(1)
        layout.addLayout(legend)

        self.canvas = QgsMapCanvas()
        self.canvas.setCanvasColor(Qt.GlobalColor.white)
        self.canvas.enableAntiAliasing(QSettings().value('/qgis/enable_anti_aliasing', True, type=bool))
        self.canvas.setDestinationCrs(self.layer.crs())
        # the objects around in neutral grey, so the versions stand out
        self.background = self.layer.clone()
        symbol = QgsSymbol.defaultSymbol(self.layer.geometryType())
        if symbol is not None:
            symbol.setColor(QColor('#DCE1D8'))
            self.background.setRenderer(QgsSingleSymbolRenderer(symbol))
        self.canvas.setLayers([self.background])
        self.canvas.setExtent(self.layer.extent())
        self.canvas.setMinimumHeight(180)
        layout.addWidget(self.canvas, 1)

        self.lblMapNote = QLabel()
        self.lblMapNote.setWordWrap(True)
        layout.addWidget(self.lblMapNote)

        # map tools in the window's tool bar (standard QGIS theme icons)
        def tool_action(icon, text):
            return QAction(QgsApplication.getThemeIcon(icon), text, self)

        actionPan = tool_action('/mActionPan.svg', self.tr('Pan'))
        actionZoomIn = tool_action('/mActionZoomIn.svg', self.tr('Zoom in'))
        actionZoomOut = tool_action('/mActionZoomOut.svg', self.tr('Zoom out'))
        actionZoomFull = tool_action('/mActionZoomFullExtent.svg', self.tr('Fullextent'))
        self.actionZoomObject = tool_action('/mActionZoomToSelected.svg', self.tr('Zoom to object'))
        for action in (actionPan, actionZoomIn, actionZoomOut):
            action.setCheckable(True)

        self.toolPan = QgsMapToolPan(self.canvas)
        self.toolPan.setAction(actionPan)
        self.toolZoomIn = QgsMapToolZoom(self.canvas, False)
        self.toolZoomIn.setAction(actionZoomIn)
        self.toolZoomOut = QgsMapToolZoom(self.canvas, True)
        self.toolZoomOut.setAction(actionZoomOut)
        actionPan.triggered.connect(lambda: self.canvas.setMapTool(self.toolPan))
        actionZoomIn.triggered.connect(lambda: self.canvas.setMapTool(self.toolZoomIn))
        actionZoomOut.triggered.connect(lambda: self.canvas.setMapTool(self.toolZoomOut))
        actionZoomFull.triggered.connect(self.canvas.zoomToFullExtent)
        self.actionZoomObject.triggered.connect(self.zoom_to_object)

        self.toolbar = self.addToolBar(self.tr('Canvas actions'))
        for action in (actionPan, actionZoomIn, actionZoomOut, actionZoomFull, self.actionZoomObject):
            self.toolbar.addAction(action)
        self.canvas.setMapTool(self.toolPan)

        # the three versions of the selected object
        geometry_type = self.layer.geometryType()
        self.bands = {}
        styles = (('base', BASE_COLOR, 2, 0, True),
                  (MINE, MINE_COLOR, 3, 35, False),
                  (THEIRS, THEIRS_COLOR, 3, 28, False))
        for name, color, width, fill_alpha, dashed in styles:
            band = QgsRubberBand(self.canvas, geometry_type)
            band.setStrokeColor(color)
            fill = QColor(color)
            fill.setAlpha(fill_alpha)
            band.setFillColor(fill)
            band.setWidth(width)
            if dashed:
                band.setLineStyle(Qt.PenStyle.DashLine)
            if geometry_type == Qgis.GeometryType.Point:
                band.setIcon(QgsRubberBand.IconType.ICON_CIRCLE)
                band.setIconSize(14 if name == 'base' else 10)
            self.bands[name] = band

        box.setVisible(bool(self.versioned and self.versioned.geom))
        return box

    def _build_table(self):
        box = QFrame()
        box.setFrameShape(QFrame.Shape.StyledPanel)
        layout = QVBoxLayout(box)
        layout.setContentsMargins(6, 6, 6, 6)
        top = QHBoxLayout()
        top.addWidget(self._caption(self.tr('Comparison of the versions')))
        top.addStretch(1)
        self.chkOnlyChanged = QCheckBox(self.tr('Only changed attributes'))
        self.chkOnlyChanged.setChecked(True)
        self.chkOnlyChanged.toggled.connect(self._fill_table)
        top.addWidget(self.chkOnlyChanged)
        layout.addLayout(top)

        self.tblCompare = QTableWidget(0, 4)
        self.tblCompare.setEditTriggers(QAbstractItemView.EditTrigger.NoEditTriggers)
        self.tblCompare.setSelectionMode(QAbstractItemView.SelectionMode.NoSelection)
        self.tblCompare.verticalHeader().setVisible(False)
        self.tblCompare.horizontalHeader().setSectionResizeMode(QHeaderView.ResizeMode.Stretch)
        self.tblCompare.horizontalHeader().setSectionResizeMode(0, QHeaderView.ResizeMode.ResizeToContents)
        layout.addWidget(self.tblCompare, 1)

        hint = QLabel(self.tr('Tinted: changed compared with the base state. '
                              'Warning sign: changed in both versions.'))
        hint.setWordWrap(True)
        layout.addWidget(hint)
        return box

    @staticmethod
    def _caption(text):
        label = QLabel(text)
        font = label.font()
        font.setWeight(QFont.Weight.DemiBold)
        label.setFont(font)
        return label

    @staticmethod
    def _button_style(color, tint, text, border):
        return BUTTON_STYLE.format(color=color.name(), tint=tint.name(), text=text, border=border)

    # -----------------------------------------------------------------
    # data
    # -----------------------------------------------------------------
    def load(self):
        """Read the conflicts. Without conflicts the window closes and the
        commit starts. Returns True if conflicts are shown, False if
        there are none, None after a database error."""
        try:
            with wait_cursor():
                conflicts = self.tools.conflict_details(self.layer)
        except DbError as error:
            QMessageBox.warning(None, self.tr('Error'), str(error))
            return None
        if not conflicts:
            # all resolved: the commit dialog waits for the user, so no
            # busy cursor from here on
            self.close()
            self.parent.doCommit()
            return False

        self.conflicts = {c.key: c for c in conflicts}
        self.decisions = {k: v for k, v in self.decisions.items() if k in self.conflicts}

        count = len(conflicts)
        table = self.versioned.table if self.versioned else self.layer.name()
        if count == 1:
            self.lblTitle.setText(self.tr('1 conflict in {0}').format(table))
        else:
            self.lblTitle.setText(self.tr('{0} conflicts in {1}').format(count, table))
        others = ', '.join(sorted({c.theirs.user for c in conflicts if c.theirs is not None}))
        self.lblIntro.setText(self.tr(
            '{0} committed these objects after you started editing them. Decide for each object '
            'which version applies. Nothing is changed until you click "Apply and commit".').format(others))

        self.lstObjects.blockSignals(True)
        self.lstObjects.clear()
        for conflict in conflicts:
            item = QListWidgetItem()
            item.setData(Qt.ItemDataRole.UserRole, conflict.key)
            self.lstObjects.addItem(item)
            self._update_item(item)
        self.lstObjects.blockSignals(False)

        first_open = next((c.key for c in conflicts if c.key not in self.decisions), conflicts[0].key)
        self.select(first_open)
        self._update_state()
        return True

    def _item(self, key):
        for row in range(self.lstObjects.count()):
            item = self.lstObjects.item(row)
            if item.data(Qt.ItemDataRole.UserRole) == key:
                return item
        return None

    def select(self, key):
        item = self._item(key)
        if item is not None:
            self.lstObjects.setCurrentItem(item)
            self._show(key)

    def _object_selected(self, item, previous=None):
        if item is not None:
            self._show(item.data(Qt.ItemDataRole.UserRole))

    # -----------------------------------------------------------------
    # texts
    # -----------------------------------------------------------------
    def _title(self, conflict):
        return self.tr('Object {0}').format(conflict.key)

    def _status(self, key):
        choice = self.decisions.get(key)
        if choice == MINE:
            return self.tr('my version')
        if choice == THEIRS:
            return self.tr('version of {0}').format(self.conflicts[key].theirs.user)
        return self.tr('open')

    def _rows(self, conflict):
        """Rows of the comparison: (name, base, mine, theirs, mine changed,
        theirs changed)."""
        mine, theirs, base = conflict.mine, conflict.theirs, conflict.base
        rows = []
        if mine.deleted or theirs.deleted:
            rows.append((self.tr('Object'), self.tr('exists'),
                         self.tr('deleted') if mine.deleted else self.tr('changed'),
                         self.tr('deleted') if theirs.deleted else self.tr('changed'),
                         True, True))
        if self.versioned and self.versioned.geom:
            rows.append((self.tr('Geometry'), self._geometry_text(base),
                         self._geometry_text(mine, base), self._geometry_text(theirs, base),
                         not mine.deleted and conflict.mine_changed_geometry(),
                         not theirs.deleted and conflict.theirs_changed_geometry()))
        for name in conflict.attributes():
            rows.append((name,
                         _value_text(base.values.get(name)) if base else '–',
                         '–' if mine.deleted else _value_text(mine.values.get(name)),
                         '–' if theirs.deleted else _value_text(theirs.values.get(name)),
                         not mine.deleted and conflict.mine_changed(name),
                         not theirs.deleted and conflict.theirs_changed(name)))
        return rows

    def _geometry_text(self, version, base=None):
        """Short description of a geometry; a geometry that was only moved
        compared with the base state says by how much."""
        if version is None or version.deleted:
            return '–'
        if not version.wkt:
            return 'NULL'
        geometry = QgsGeometry.fromWkt(version.wkt)
        decimals = 6 if self.layer.crs().isGeographic() else 1
        text = self._shape_text(geometry, decimals)
        if base is not None and base.wkt and base.wkt != version.wkt:
            before = QgsGeometry.fromWkt(base.wkt)
            if self._shape_text(before, decimals) == text:
                shift = geometry.centroid().distance(before.centroid())
                if shift > 0:
                    return self.tr('{0}, moved by {1}').format(text, round(shift, decimals))
        return text

    def _shape_text(self, geometry, decimals):
        vertices = sum(1 for _ in geometry.vertices())
        kind = geometry.type()
        if kind == Qgis.GeometryType.Polygon:
            return self.tr('{0} vertices, area {1}').format(vertices, round(geometry.area(), decimals))
        if kind == Qgis.GeometryType.Line:
            return self.tr('{0} vertices, length {1}').format(vertices, round(geometry.length(), decimals))
        if vertices == 1:
            point = geometry.vertexAt(0)
            return '{0}, {1}'.format(round(point.x(), decimals + 1), round(point.y(), decimals + 1))
        return self.tr('{0} points').format(vertices)

    def _summary(self, conflict):
        if conflict.theirs.deleted:
            return self.tr('deleted by {0}').format(conflict.theirs.user)
        if conflict.mine.deleted:
            return self.tr('deleted by you, changed by {0}').format(conflict.theirs.user)
        rows = self._rows(conflict)
        both = [r[0] for r in rows if r[4] and r[5]]
        if both:
            return self.tr('{0} · changed by both').format(self._names(both))
        changed = [r[0] for r in rows if r[4] or r[5]]
        if changed:
            return self.tr('{0} · changed separately').format(self._names(changed))
        return self.tr('no differences')

    @staticmethod
    def _names(names):
        return ', '.join(names[:2]) + (' …' if len(names) > 2 else '')

    def _map_note(self, conflict):
        user = conflict.theirs.user
        if conflict.theirs.deleted:
            return self.tr('{0} deleted the object. Keeping your version restores it.').format(user)
        if conflict.mine.deleted:
            return self.tr('You deleted the object, {0} changed it. '
                           'Taking the version of {0} keeps it.').format(user)
        mine, theirs = conflict.mine_changed_geometry(), conflict.theirs_changed_geometry()
        if mine and theirs:
            return self.tr('You and {0} both changed the geometry.').format(user)
        if mine:
            return self.tr('Only you changed the geometry.')
        if theirs:
            return self.tr('Only {0} changed the geometry.').format(user)
        return self.tr('Geometry unchanged, only attributes differ.')

    # -----------------------------------------------------------------
    # showing one object
    # -----------------------------------------------------------------
    def _update_item(self, item):
        key = item.data(Qt.ItemDataRole.UserRole)
        conflict = self.conflicts[key]
        item.setText('{0}  ·  {1}\n{2}'.format(self._title(conflict), self._status(key),
                                               self._summary(conflict)))
        choice = self.decisions.get(key)
        tint = MINE_TINT if choice == MINE else THEIRS_TINT if choice == THEIRS else OPEN_TINT
        item.setBackground(QBrush(tint))
        item.setForeground(QBrush(TEXT_ON_TINT))

    def _show(self, key):
        conflict = self.conflicts.get(key)
        if conflict is None:
            return
        self.current = key
        theirs = conflict.theirs
        self.lblObject.setText(self._title(conflict))
        self.lblLegendBase.setText(self.tr('Base (rev. {0})').format(conflict.base_revision))
        self.lblLegendTheirs.setText(self.tr('{0} (rev. {1}, {2})').format(
            theirs.user, theirs.revision, theirs.time))
        self.lblMapNote.setText(self._map_note(conflict))
        self._draw(conflict)
        self._fill_table()
        self._update_buttons()

    def _draw(self, conflict):
        geometry_type = self.layer.geometryType()
        for band in self.bands.values():
            band.reset(geometry_type)
        for name, version in (('base', conflict.base), (MINE, conflict.mine), (THEIRS, conflict.theirs)):
            if version is None or version.deleted or not version.wkt:
                continue
            geometry = QgsGeometry.fromWkt(version.wkt)
            if not geometry.isNull():
                self.bands[name].addGeometry(geometry, self.layer)
        self.zoom_to_object()

    def zoom_to_object(self):
        conflict = self.conflicts.get(self.current)
        if conflict is None:
            return
        rect = QgsRectangle()
        rect.setNull()
        for version in (conflict.base, conflict.mine, conflict.theirs):
            if version is not None and version.wkt:
                box = QgsGeometry.fromWkt(version.wkt).boundingBox()
                if rect.isNull():
                    rect = box
                else:
                    rect.combineExtentWith(box)
        if rect.isNull():
            return
        if rect.width() == 0 and rect.height() == 0:
            margin = max(self.layer.extent().width() * 0.02, 1e-4)
            rect = QgsRectangle(rect.xMinimum() - margin, rect.yMinimum() - margin,
                                rect.xMaximum() + margin, rect.yMaximum() + margin)
        else:
            rect.scale(1.6)
        self.canvas.setExtent(rect)
        self.canvas.refresh()

    def _fill_table(self):
        conflict = self.conflicts.get(self.current)
        self.tblCompare.setRowCount(0)
        if conflict is None:
            return
        theirs = conflict.theirs
        self.tblCompare.setHorizontalHeaderLabels([
            self.tr('Attribute'),
            self.tr('Base (rev. {0})').format(conflict.base_revision),
            self.tr('My version'),
            self.tr('{0} (rev. {1}, {2})').format(theirs.user, theirs.revision, theirs.time)])
        rows = self._rows(conflict)
        if self.chkOnlyChanged.isChecked():
            rows = [r for r in rows if r[4] or r[5]]
        warning = QgsApplication.getThemeIcon('/mIconWarning.svg')
        self.tblCompare.setRowCount(len(rows))
        for row, (name, base, mine, other, mine_changed, theirs_changed) in enumerate(rows):
            label = QTableWidgetItem(name)
            if mine_changed and theirs_changed:
                label.setIcon(warning)
                label.setToolTip(self.tr('changed in both versions'))
            self.tblCompare.setItem(row, 0, label)
            self.tblCompare.setItem(row, 1, QTableWidgetItem(base))
            for column, text, changed, tint in ((2, mine, mine_changed, MINE_TINT),
                                                (3, other, theirs_changed, THEIRS_TINT)):
                item = QTableWidgetItem(text)
                if changed:
                    item.setBackground(QBrush(tint))
                    item.setForeground(QBrush(TEXT_ON_TINT))
                self.tblCompare.setItem(row, column, item)
        self.tblCompare.resizeRowsToContents()

    def _update_buttons(self):
        conflict = self.conflicts.get(self.current)
        if conflict is None:
            return
        user = conflict.theirs.user
        choice = self.decisions.get(self.current)
        if conflict.theirs.deleted:
            mine = self.tr('Keep my version (object stays)')
            theirs = self.tr('Take the deletion by {0}').format(user)
        elif conflict.mine.deleted:
            mine = self.tr('Keep my deletion')
            theirs = self.tr('Take the version of {0} (object stays)').format(user)
        else:
            mine = self.tr('Keep my version')
            theirs = self.tr('Take the version of {0}').format(user)
        self.btnMine.setText(('✓ ' if choice == MINE else '') + mine)
        self.btnTheirs.setText(('✓ ' if choice == THEIRS else '') + theirs)
        self.btnMine.setChecked(choice == MINE)
        self.btnTheirs.setChecked(choice == THEIRS)

    def _update_state(self):
        total, done = len(self.conflicts), len(self.decisions)
        self.progress.setMaximum(max(total, 1))
        self.progress.setValue(done)
        self.lblProgress.setText(self.tr('{0} of {1} decided').format(done, total))
        ready = total > 0 and done == total
        self.btnApply.setEnabled(ready)
        open_left = done < total
        self.btnAllMine.setEnabled(open_left)
        self.btnAllTheirs.setEnabled(open_left)
        if self.notice:
            text = self.notice
        elif ready:
            text = self.tr('All conflicts decided. Your other changes are committed with them.')
        else:
            text = self.tr('Cancel leaves everything unchanged: your changes stay saved '
                           'but are not committed.')
        self.lblFooter.setText(text)

    # -----------------------------------------------------------------
    # decisions
    # -----------------------------------------------------------------
    def decide(self, key, choice):
        if key not in self.conflicts:
            return
        self.decisions[key] = choice
        self.notice = ''
        item = self._item(key)
        if item is not None:
            self._update_item(item)
        self._update_buttons()
        self._update_state()

    def decide_open(self, choice):
        for key in self.conflicts:
            if key not in self.decisions:
                self.decide(key, choice)

    def apply(self):
        """Apply all decisions in one transaction and start the commit."""
        if len(self.decisions) < len(self.conflicts):
            return
        try:
            with wait_cursor():
                self.tools.resolve_conflicts(self.layer, self.decisions)
        except DbError as error:
            QMessageBox.warning(None, self.tr('Error'), str(error))
            return
        self.decisions = {}
        self.layer.triggerRepaint()
        self.tools.setModified(self.parent.layer_list)
        if self.load() is True:
            # somebody committed further changes in the meantime
            self.notice = self.tr('Meanwhile further conflicts arose. Please decide them too.')
            self._update_state()

    def closeEvent(self, event):
        for band in self.bands.values():
            band.reset(self.layer.geometryType())
        event.accept()
