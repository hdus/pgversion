"""Checks of the plugin files that need neither QGIS nor a database."""
import configparser
import os
import re

from conftest import ROOT


def plugin_sources():
    for folder, dirs, files in os.walk(ROOT):
        dirs[:] = [d for d in dirs if d not in ('.git', 'tests', '__pycache__')]
        for name in files:
            if name.endswith('.py'):
                path = os.path.join(folder, name)
                with open(path, encoding='utf-8') as f:
                    yield path, f.read()


def test_icon_files_exist():
    """Qt6 does not show icons whose file is missing (Qt5 hid that)."""
    names = set()
    for path, text in plugin_sources():
        names |= set(re.findall(r"""self\._action\(\s*'([^']+\.(?:svg|png))'""", text))
        names |= set(re.findall(r"""icon_path\(\s*'([^']+)'\)""", text))
    assert names, 'no icon references found'
    missing = sorted(n for n in names if not os.path.exists(os.path.join(ROOT, 'icons', n)))
    assert missing == []


def test_no_direct_pyqt_imports():
    """Only qgis.PyQt works with both Qt5 (QGIS 3) and Qt6 (QGIS 4)."""
    offenders = [path for path, text in plugin_sources()
                 if re.search(r'^\s*(from|import) PyQt[56]', text, re.M)]
    assert offenders == []


def test_metadata_qgis_range():
    meta = configparser.ConfigParser(interpolation=None)
    meta.read(os.path.join(ROOT, 'metadata.txt'), encoding='utf-8')
    general = meta['general']
    assert general['qgisMinimumVersion'] == '3.40'
    assert float(general['qgisMaximumVersion']) >= 4.0
    assert os.path.exists(os.path.join(ROOT, general['icon']))


def test_sql_files_are_ascii():
    """The scripts must run in databases with any encoding (e.g. LATIN1)."""
    for folder in ('sql',):
        for name in os.listdir(os.path.join(ROOT, folder)):
            if name.endswith('.sql'):
                with open(os.path.join(ROOT, folder, name), 'rb') as f:
                    data = f.read()
                bad = [i for i, b in enumerate(data) if b > 127]
                assert bad == [], '%s has non-ASCII bytes at %s' % (name, bad[:5])
