# PgVersion website

Static website of the plugin in English, German, French and Spanish,
built from `texts.py`, the stylesheets in `assets/` and the plugin's own
user manual (`docs/help/`) and icon.

```bash
python3 website/build.py                    # -> website/dist/pgversion
python3 website/build.py /var/www/kappasys/pgversion
```

The output folder can be served from any path: all links are relative and
nothing is loaded from other servers (no web fonts, scripts or tracking).
Rebuild after changes to the texts or to the manual.
