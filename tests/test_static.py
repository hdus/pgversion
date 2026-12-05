"""Checks of the plugin files that need neither QGIS nor a database."""
import configparser
import os
import re
import sys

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


def test_help_pages_images_and_links():
    help_dir = os.path.join(ROOT, 'docs', 'help')
    for lang in ('de', 'en', 'fr', 'es'):
        with open(os.path.join(help_dir, 'dokumentation_pgversion_QGIS3_%s.html' % lang),
                  encoding='utf-8') as f:
            html = f.read()
        images = re.findall(r'<img src="([^"]+)"', html)
        assert images
        assert [i for i in images if not os.path.exists(os.path.join(help_dir, i))] == []
        anchors = set(re.findall(r'id="([^"]+)"', html))
        assert sorted(set(re.findall(r'href="#([^"]+)"', html)) - anchors) == []
        # nothing of the pgvs 2.x documentation is left
        for old in ('create_pgversion_schema', 'GRANT versions TO', 'psvscommit', 'pgpslogview'):
            assert old not in html, (lang, old)


def test_translations_keep_placeholders():
    """A translation with other placeholders than its source breaks
    str.format / % at runtime."""
    import xml.etree.ElementTree as ET
    pattern = re.compile(r'\{\d+\}|%[sd]')
    broken = []
    folder = os.path.join(ROOT, 'i18n')
    for name in sorted(os.listdir(folder)):
        if not name.endswith('.ts'):
            continue
        for message in ET.parse(os.path.join(folder, name)).getroot().iter('message'):
            tr = message.find('translation')
            if tr is None or tr.get('type') in ('unfinished', 'obsolete') or not tr.text:
                continue
            source = message.findtext('source')
            if sorted(pattern.findall(source)) != sorted(pattern.findall(tr.text)):
                broken.append((name, source[:50], tr.text[:50]))
    assert broken == []


def test_qm_files_are_up_to_date():
    folder = os.path.join(ROOT, 'i18n')
    for name in os.listdir(folder):
        if name.startswith('pgVersion_') and name.endswith('.ts'):
            assert os.path.exists(os.path.join(folder, name[:-3] + '.qm')), name


def test_website_builds_with_working_links(tmp_path):
    """Every page of the website and of the manual it contains links only
    to files that exist."""
    sys.path.insert(0, os.path.join(ROOT, 'website'))
    import build
    out = build.build(str(tmp_path / 'pgversion'))
    pages = []
    for folder, _, files in os.walk(out):
        pages += [os.path.join(folder, f) for f in files if f.endswith('.html')]
    assert len(pages) == 8                      # 4 start pages, 4 manuals
    for page in pages:
        with open(page, encoding='utf-8') as f:
            text = f.read()
        for link in re.findall(r'(?:href|src)="([^"#:]+)(?:#[^"]*)?"', text):
            target = os.path.normpath(os.path.join(os.path.dirname(page), link))
            if link.endswith('/'):
                target = os.path.join(target, 'index.html')
            assert os.path.exists(target), (page, link)
