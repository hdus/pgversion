# -*- coding: utf-8 -*-
"""
Builds the static PgVersion website.

    python3 website/build.py [output folder]

Default output: website/dist/pgversion. The folder can be copied as it is
to any web server path (e.g. https://www.kappasys.ch/pgversion/): all links
are relative, nothing is loaded from other servers (no fonts, no scripts,
no tracking).

The user manual, its screenshots and the plugin icon are taken from the
plugin itself, so the website always shows the documentation of the
version it was built from.
"""
import html
import os
import re
import shutil
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)

from texts import LANGUAGE_NAMES, LANGUAGES, SQL, TEXTS  # noqa: E402

HELP_DIR = os.path.join(ROOT, 'docs', 'help')
HELP_PAGE = 'dokumentation_pgversion_QGIS3_{}.html'
PLUGIN_REPO = 'https://plugins.qgis.org/plugins/pgversion/'
GITHUB = 'https://github.com/hdus/pgversion'
SQL_README = GITHUB + '/blob/master/sql/README.md'
CONTACT = 'horst.duester@kappasys.ch'
KAPPASYS = 'https://www.kappasys.ch/'


def plugin_version():
    with open(os.path.join(ROOT, 'metadata.txt'), encoding='utf-8') as f:
        match = re.search(r'^version=(.+)$', f.read(), re.M)
    return match.group(1).strip() if match else ''


def esc(text):
    return html.escape(text, quote=True)


def prefix(lang):
    """Relative path from the page of a language to the site root."""
    return '' if lang == 'en' else '../'


def page_path(lang):
    return 'index.html' if lang == 'en' else '%s/index.html' % lang


def page(lang, version):
    t = TEXTS[lang]
    up = prefix(lang)
    nav_ids = ['features', 'conflicts', 'start', 'docs', 'download']
    nav = ''.join('<a href="#%s">%s</a>' % (i, esc(n)) for i, n in zip(nav_ids, t['nav']))
    switch = ''.join(
        '<a href="%s%s" hreflang="%s"%s>%s</a>' % (
            up, '' if code == 'en' else code + '/', code,
            ' aria-current="true"' if code == lang else '', code.upper())
        for code in LANGUAGES)
    alternates = ''.join('<link rel="alternate" hreflang="%s" href="%s%s">\n' % (
        code, up, '' if code == 'en' else code + '/') for code in LANGUAGES)
    features = ''.join('<li><h3>%s</h3><p>%s</p></li>' % (esc(a), esc(b)) for a, b in t['features'])
    steps = ''.join('<li><h3>%s</h3><p>%s</p></li>' % (esc(a), esc(b)) for a, b in t['how'])
    download = ''.join('<li>%s</li>' % esc(s) for s in t['download_steps'])
    facts = ''.join('<li>%s</li>' % esc(f) for f in t['facts'])
    legend = ''.join('<li><span class="swatch %s" aria-hidden="true"></span>%s</li>' % (kind, esc(label))
                     for kind, label in zip(('base', 'mine', 'theirs'), t['legend']))
    help_page = 'docs/' + HELP_PAGE.format(lang)
    shot = 'docs/image_{0}/conflict_window_{0}.png'.format(lang)
    shot_deleted = 'docs/image_{0}/conflict_window_deleted_{0}.png'.format(lang)
    other_help = ' · '.join('<a href="%sdocs/%s" hreflang="%s">%s</a>' % (
        up, HELP_PAGE.format(c), c, LANGUAGE_NAMES[c]) for c in LANGUAGES if c != lang)
    return f"""<!DOCTYPE html>
<html lang="{lang}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{esc(t['title'])}</title>
<meta name="description" content="{esc(t['description'])}">
{alternates}<link rel="icon" href="{up}assets/pgversion.svg" type="image/svg+xml">
<link rel="stylesheet" href="{up}assets/style.css">
</head>
<body>
<header class="top">
  <div class="wrap top-row">
    <a class="brand" href="#"><img src="{up}assets/pgversion.svg" alt="" width="28" height="28">PgVersion</a>
    <nav class="menu" aria-label="Sections">{nav}</nav>
    <nav class="lang" aria-label="Language">{switch}</nav>
  </div>
</header>

<main>
<section class="hero">
  <div class="wrap hero-grid">
    <div>
      <p class="eyebrow">PgVersion {esc(version)} · pgvs 3</p>
      <h1>{esc(t['lead'])}</h1>
      <p class="intro">{esc(t['hero'])}</p>
      <p class="actions">
        <a class="button primary" href="#download">{esc(t['cta_install'])}</a>
        <a class="button" href="{up}{help_page}">{esc(t['cta_docs'])}</a>
      </p>
      <ul class="facts">{facts}</ul>
    </div>
    <figure class="shot"><img src="{up}{shot}" alt="{esc(t['conflict_alt'])}" width="1200" height="780"></figure>
  </div>
</section>

<section id="features" class="band">
  <div class="wrap">
    <h2>{esc(t['features_title'])}</h2>
    <ul class="cards">{features}</ul>
  </div>
</section>

<section id="conflicts" class="band alt">
  <div class="wrap split">
    <div>
      <h2>{esc(t['conflict_title'])}</h2>
      <p>{esc(t['conflict_text'])}</p>
      <ul class="legend">{legend}</ul>
    </div>
    <figure class="shot">
      <img src="{up}{shot_deleted}" alt="{esc(t['conflict_alt'])}" width="1200" height="780">
    </figure>
  </div>
</section>

<section id="start" class="band">
  <div class="wrap">
    <h2>{esc(t['how_title'])}</h2>
    <ol class="steps">{steps}</ol>
    <div class="split code-split">
      <div>
        <h3>{esc(t['sql_title'])}</h3>
        <p>{esc(t['sql_text'])}</p>
      </div>
      <pre class="code"><code>{esc(SQL[lang])}</code></pre>
    </div>
  </div>
</section>

<section id="docs" class="band alt">
  <div class="wrap">
    <h2>{esc(t['docs_title'])}</h2>
    <p>{esc(t['docs_text'])}</p>
    <ul class="links">
      <li><a href="{up}{help_page}">{esc(t['docs_link'])}</a>
        <span class="other">{other_help}</span></li>
      <li><a href="{SQL_README}">{esc(t['docs_more'])}</a></li>
    </ul>
  </div>
</section>

<section id="download" class="band">
  <div class="wrap split">
    <div>
      <h2>{esc(t['download_title'])}</h2>
      <ol class="plain">{download}</ol>
      <ul class="links">
        <li><a href="{PLUGIN_REPO}">{esc(t['download_repo'])}</a></li>
        <li><a href="{GITHUB}">{esc(t['download_source'])}</a></li>
      </ul>
    </div>
    <div class="contact">
      <h2>{esc(t['author_title'])}</h2>
      <p>{esc(t['author_text'])}</p>
      <p><strong>Dr. Horst Duester</strong><br>
      <a href="mailto:{CONTACT}">{CONTACT}</a><br>
      <a href="{KAPPASYS}">Kappasys</a></p>
    </div>
  </div>
</section>
</main>

<footer class="foot">
  <div class="wrap">
    <p>{esc(t['license'])}</p>
    <p>© 2010–2026 Dr. Horst Duester, <a href="{KAPPASYS}">Kappasys</a></p>
  </div>
</footer>
</body>
</html>
"""


HELP_BAR = ('<link rel="stylesheet" href="style/style.css">\n'
            '<link rel="stylesheet" href="../assets/docs.css">\n</head>')


def copy_help(out):
    """The plugin's help pages with a link back to the website."""
    docs = os.path.join(out, 'docs')
    os.makedirs(docs, exist_ok=True)
    for name in os.listdir(HELP_DIR):
        source = os.path.join(HELP_DIR, name)
        if os.path.isdir(source):
            shutil.copytree(source, os.path.join(docs, name), dirs_exist_ok=True)
    for lang in LANGUAGES:
        with open(os.path.join(HELP_DIR, HELP_PAGE.format(lang)), encoding='utf-8') as f:
            text = f.read()
        back = '<nav class="sitebar"><a href="../%s">← PgVersion</a> %s</nav>' % (
            '' if lang == 'en' else lang + '/',
            ' '.join('<a href="%s" hreflang="%s">%s</a>' % (HELP_PAGE.format(c), c, c.upper())
                     for c in LANGUAGES))
        text = text.replace('</head>', HELP_BAR, 1).replace('<body>', '<body>\n' + back, 1)
        with open(os.path.join(docs, HELP_PAGE.format(lang)), 'w', encoding='utf-8') as f:
            f.write(text)


def build(out):
    if os.path.isdir(out):
        shutil.rmtree(out)
    os.makedirs(os.path.join(out, 'assets'))
    for name in os.listdir(os.path.join(HERE, 'assets')):
        shutil.copy(os.path.join(HERE, 'assets', name), os.path.join(out, 'assets', name))
    shutil.copy(os.path.join(ROOT, 'icons', 'pgversion-log.svg'), os.path.join(out, 'assets', 'pgversion.svg'))
    copy_help(out)
    version = plugin_version()
    for lang in LANGUAGES:
        target = os.path.join(out, page_path(lang))
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, 'w', encoding='utf-8') as f:
            f.write(page(lang, version))
    return out


if __name__ == '__main__':
    target = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, 'dist', 'pgversion')
    print(build(target))
