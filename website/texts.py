# -*- coding: utf-8 -*-
"""Texts of the PgVersion website, one dict per language."""

LANGUAGES = ('en', 'de', 'fr', 'es')
LANGUAGE_NAMES = {'en': 'English', 'de': 'Deutsch', 'fr': 'Français', 'es': 'Español'}

SQL = {
    'en': """-- once per database (superuser)
\\i pgvs_install.sql
GRANT pgvs_editor TO anna, ben;

-- put a table under versioning (table owner)
SELECT versions.pgvsinit('public.buildings');

-- edit the view, then commit
UPDATE public.buildings_version SET kind = 'residential' WHERE id = 42;
SELECT * FROM versions.pgvscommit('public.buildings', 'kind corrected');

-- history, older states, rollback
SELECT * FROM versions.pgvslogview('public.buildings');
SELECT * FROM versions.pgvscheckout(NULL::public.buildings, 3);
SELECT versions.pgvsrollback('public.buildings', 3);""",
    'de': """-- einmal pro Datenbank (Superuser)
\\i pgvs_install.sql
GRANT pgvs_editor TO anna, ben;

-- Tabelle unter Versionierung stellen (Tabellenbesitzer)
SELECT versions.pgvsinit('public.gebaeude');

-- in der View bearbeiten, dann übergeben
UPDATE public.gebaeude_version SET art = 'Wohnhaus' WHERE id = 42;
SELECT * FROM versions.pgvscommit('public.gebaeude', 'Gebäudeart korrigiert');

-- Historie, ältere Stände, Rollback
SELECT * FROM versions.pgvslogview('public.gebaeude');
SELECT * FROM versions.pgvscheckout(NULL::public.gebaeude, 3);
SELECT versions.pgvsrollback('public.gebaeude', 3);""",
    'fr': """-- une fois par base (superutilisateur)
\\i pgvs_install.sql
GRANT pgvs_editor TO anna, ben;

-- mettre une table sous versionnement (propriétaire de la table)
SELECT versions.pgvsinit('public.batiments');

-- modifier la vue, puis valider
UPDATE public.batiments_version SET type = 'habitation' WHERE id = 42;
SELECT * FROM versions.pgvscommit('public.batiments', 'type corrigé');

-- historique, états antérieurs, retour arrière
SELECT * FROM versions.pgvslogview('public.batiments');
SELECT * FROM versions.pgvscheckout(NULL::public.batiments, 3);
SELECT versions.pgvsrollback('public.batiments', 3);""",
    'es': """-- una vez por base de datos (superusuario)
\\i pgvs_install.sql
GRANT pgvs_editor TO anna, ben;

-- poner una tabla bajo versionado (propietario de la tabla)
SELECT versions.pgvsinit('public.edificios');

-- editar la vista y confirmar
UPDATE public.edificios_version SET tipo = 'vivienda' WHERE id = 42;
SELECT * FROM versions.pgvscommit('public.edificios', 'tipo corregido');

-- historial, estados anteriores, restablecer
SELECT * FROM versions.pgvslogview('public.edificios');
SELECT * FROM versions.pgvscheckout(NULL::public.edificios, 3);
SELECT versions.pgvsrollback('public.edificios', 3);""",
}

TEXTS = {
 'en': {
  'legend': ['Base state (grey, dashed)', 'My version (orange)', 'Version of the other editor (blue)'],
  'title': 'PgVersion – version control for PostGIS tables',
  'description': 'PgVersion and pgvs: version PostGIS tables like source code. Revisions, history, '
                 'conflict resolution and rollback, in QGIS and in SQL.',
  'nav': ['Features', 'Conflicts', 'Quick start', 'Documentation', 'Download'],
  'lead': 'Version control for PostGIS tables',
  'hero': 'Several people edit the same data. Every change becomes a revision, every '
          'state stays retrievable, and nobody overwrites the work of others unnoticed.',
  'cta_install': 'Install in QGIS',
  'cta_docs': 'Read the manual',
  'facts': ['QGIS 3.40 – 4.x', 'PostgreSQL 15+ / PostGIS 3', 'Open source, GPL'],
  'features_title': 'What PgVersion does',
  'features': [
      ('Own working view', 'Every editor sees the current state together with his or her own '
       'uncommitted changes. Others see them only after the commit.'),
      ('Revisions and history', 'A commit creates a revision. All states are kept and can be '
       'displayed, compared, tagged and checked out.'),
      ('Conflicts made visible', 'If someone else changed the same object in the meantime, '
       'nothing is overwritten. You decide per object which version applies.'),
      ('Rollback without loss', 'Go back to any revision. The rollback is a new revision: the '
       'history in between stays complete.'),
      ('Change the structure', 'Add, rename or drop columns with pgvsalter. The history follows '
       'the new structure.'),
      ('Time slider', 'A time view with start and end time per state plays back the development '
       'of the data in the QGIS temporal controller.'),
      ('Secure by design', 'Editors only work through the version view. The database enforces '
       'it, not only the plugin. Web applications can name the real editor.'),
      ('Incremental update', 'Bring a versioned table to the state of a new delivery '
       '(GeoPackage, shapefile …). Only the differences are taken over.'),
  ],
  'conflict_title': 'Conflicts you can see',
  'conflict_text': 'When two people changed the same object, the conflict window shows the '
                   'state you started from, your version and the other version side by side, '
                   'on the map and attribute by attribute. Decide per object, then apply and '
                   'commit in one step. Cancel leaves everything unchanged.',
  'conflict_alt': 'The PgVersion conflict window',
  'how_title': 'How it works',
  'how': [
      ('Install pgvs', 'One SQL script sets up the schema versions with all functions and roles. '
       'The plugin can do it for you. Upgrades from pgvs 2.x keep the full history.'),
      ('Version a table', 'Select the layer and click "Prepare Layer for Versioning". The plugin '
       'checks the primary key and offers a fix if needed.'),
      ('Edit and commit', 'Load the versioned layer, edit as usual and commit with a message. '
       'The log shows who changed what and when.'),
  ],
  'sql_title': 'Also without QGIS',
  'sql_text': 'pgvs is plain PL/pgSQL in the database. Every function works directly in SQL, '
              'for scripts and web applications alike.',
  'docs_title': 'Documentation',
  'docs_text': 'The manual covers installation, the rights model, all functions and every '
               'tool of the plugin. It is also built into the plugin (help button).',
  'docs_link': 'User manual',
  'docs_more': 'Database part, rights model and functions (GitHub)',
  'download_title': 'Download',
  'download_steps': ['In QGIS open Plugins → Manage and Install Plugins.',
                     'Search for "PgVersion" and click Install.',
                     'The tools appear in the toolbar and under Database → PG Version.'],
  'download_repo': 'QGIS plugin repository',
  'download_source': 'Source code and issues on GitHub',
  'author_title': 'Author and support',
  'author_text': 'PgVersion is developed by Dr. Horst Duester, Kappasys. For support, '
                 'training or customisations please get in touch.',
  'license': 'PgVersion is free software under the GNU General Public License, version 2 or later.',
 },
 'de': {
  'legend': ['Ausgangsstand (grau, gestrichelt)', 'Meine Fassung (orange)', 'Fassung des anderen Bearbeiters (blau)'],
  'title': 'PgVersion – Versionsverwaltung für PostGIS-Tabellen',
  'description': 'PgVersion und pgvs: PostGIS-Tabellen versionieren wie Quellcode. Revisionen, '
                 'Historie, Konfliktlösung und Rollback, in QGIS und in SQL.',
  'nav': ['Funktionen', 'Konflikte', 'Schnellstart', 'Dokumentation', 'Download'],
  'lead': 'Versionsverwaltung für PostGIS-Tabellen',
  'hero': 'Mehrere Personen bearbeiten dieselben Daten. Jede Änderung wird zur Revision, '
          'jeder Stand bleibt abrufbar, und niemand überschreibt unbemerkt die Arbeit anderer.',
  'cta_install': 'In QGIS installieren',
  'cta_docs': 'Zur Anleitung',
  'facts': ['QGIS 3.40 – 4.x', 'PostgreSQL 15+ / PostGIS 3', 'Open Source, GPL'],
  'features_title': 'Was PgVersion kann',
  'features': [
      ('Eigene Arbeitsansicht', 'Jeder Bearbeiter sieht den aktuellen Stand zusammen mit seinen '
       'eigenen, noch nicht übergebenen Änderungen. Andere sehen sie erst nach dem Commit.'),
      ('Revisionen und Historie', 'Ein Commit erzeugt eine Revision. Alle Stände bleiben '
       'erhalten und lassen sich anzeigen, vergleichen, taggen und auschecken.'),
      ('Konflikte sichtbar', 'Hat jemand anders dasselbe Objekt inzwischen geändert, wird '
       'nichts überschrieben. Sie entscheiden pro Objekt, welche Fassung gilt.'),
      ('Rollback ohne Verlust', 'Zurück zu jeder beliebigen Revision. Das Rollback ist eine neue '
       'Revision: die Historie dazwischen bleibt vollständig.'),
      ('Struktur ändern', 'Spalten hinzufügen, umbenennen oder löschen mit pgvsalter. Die '
       'Historie folgt der neuen Struktur.'),
      ('Zeitschieber', 'Eine Zeit-View mit Start- und Endzeit pro Stand spielt die Entwicklung '
       'der Daten in der Zeitsteuerung von QGIS ab.'),
      ('Sicher aufgebaut', 'Bearbeiter arbeiten nur über die Versions-View. Das setzt die '
       'Datenbank durch, nicht nur das Plugin. Webanwendungen können den echten Bearbeiter '
       'angeben.'),
      ('Inkrementelle Aktualisierung', 'Eine versionierte Tabelle auf den Stand einer neuen '
       'Lieferung bringen (GeoPackage, Shapefile …). Übernommen werden nur die Unterschiede.'),
  ],
  'conflict_title': 'Konflikte, die man sieht',
  'conflict_text': 'Haben zwei Personen dasselbe Objekt geändert, zeigt das Konfliktfenster den '
                   'Ausgangsstand, Ihre Fassung und die andere Fassung nebeneinander, in der Karte '
                   'und Attribut für Attribut. Sie entscheiden pro Objekt und wenden alles in einem '
                   'Schritt an. Abbrechen lässt alles unverändert.',
  'conflict_alt': 'Das Konfliktfenster von PgVersion',
  'how_title': 'So funktioniert es',
  'how': [
      ('pgvs installieren', 'Ein SQL-Skript richtet das Schema versions mit allen Funktionen und '
       'Rollen ein. Das Plugin erledigt das auf Wunsch. Ein Upgrade von pgvs 2.x übernimmt die '
       'ganze Historie.'),
      ('Tabelle versionieren', 'Ebene wählen und „Die Ebene zur Versionierung vorbereiten“ '
       'klicken. Das Plugin prüft den Primärschlüssel und bietet bei Bedarf die Korrektur an.'),
      ('Bearbeiten und übergeben', 'Versionierte Ebene laden, wie gewohnt bearbeiten und mit '
       'einer Nachricht übergeben. Die Logs zeigen, wer was wann geändert hat.'),
  ],
  'sql_title': 'Auch ohne QGIS',
  'sql_text': 'pgvs ist reines PL/pgSQL in der Datenbank. Jede Funktion lässt sich direkt in '
              'SQL aufrufen, aus Skripten ebenso wie aus Webanwendungen.',
  'docs_title': 'Dokumentation',
  'docs_text': 'Die Anleitung beschreibt Installation, Rechtemodell, alle Funktionen und jedes '
               'Werkzeug des Plugins. Sie ist auch im Plugin eingebaut (Hilfe-Knopf).',
  'docs_link': 'Benutzeranleitung',
  'docs_more': 'Datenbankteil, Rechtemodell und Funktionen (GitHub, englisch)',
  'download_title': 'Download',
  'download_steps': ['In QGIS Erweiterungen → Erweiterungen verwalten und installieren öffnen.',
                     'Nach „PgVersion“ suchen und auf Installieren klicken.',
                     'Die Werkzeuge erscheinen in der Werkzeugleiste und unter Datenbank → PG Version.'],
  'download_repo': 'QGIS-Plugin-Repository',
  'download_source': 'Quellcode und Fehlermeldungen auf GitHub',
  'author_title': 'Autor und Support',
  'author_text': 'PgVersion wird von Dr. Horst Duester, Kappasys, entwickelt. Für Support, '
                 'Schulungen oder Anpassungen nehmen Sie gerne Kontakt auf.',
  'license': 'PgVersion ist freie Software unter der GNU General Public License, Version 2 oder später.',
 },
 'fr': {
  'legend': ['État de départ (gris, en tirets)', 'Ma version (orange)', 'Version de l\'autre éditeur (bleu)'],
  'title': 'PgVersion – gestion de versions pour les tables PostGIS',
  'description': 'PgVersion et pgvs : versionner des tables PostGIS comme du code source. '
                 'Révisions, historique, résolution des conflits et retour arrière, dans QGIS et en SQL.',
  'nav': ['Fonctions', 'Conflits', 'Démarrage', 'Documentation', 'Téléchargement'],
  'lead': 'Gestion de versions pour les tables PostGIS',
  'hero': 'Plusieurs personnes modifient les mêmes données. Chaque modification devient une '
          'révision, chaque état reste accessible et personne n\'écrase le travail des autres '
          'sans le savoir.',
  'cta_install': 'Installer dans QGIS',
  'cta_docs': 'Lire le manuel',
  'facts': ['QGIS 3.40 – 4.x', 'PostgreSQL 15+ / PostGIS 3', 'Open source, GPL'],
  'features_title': 'Ce que fait PgVersion',
  'features': [
      ('Vue de travail personnelle', 'Chaque éditeur voit l\'état courant avec ses propres '
       'modifications non validées. Les autres ne les voient qu\'après le commit.'),
      ('Révisions et historique', 'Un commit crée une révision. Tous les états sont conservés et '
       'peuvent être affichés, comparés, tagués et extraits.'),
      ('Conflits visibles', 'Si quelqu\'un d\'autre a modifié le même objet entre-temps, rien '
       'n\'est écrasé. Vous décidez pour chaque objet quelle version s\'applique.'),
      ('Retour arrière sans perte', 'Revenez à n\'importe quelle révision. Le retour arrière est '
       'une nouvelle révision : l\'historique intermédiaire reste complet.'),
      ('Modifier la structure', 'Ajoutez, renommez ou supprimez des colonnes avec pgvsalter. '
       'L\'historique suit la nouvelle structure.'),
      ('Curseur temporel', 'Une vue temporelle avec début et fin de chaque état rejoue '
       'l\'évolution des données dans le contrôleur temporel de QGIS.'),
      ('Sûr par conception', 'Les éditeurs passent uniquement par la vue de version. C\'est la '
       'base de données qui l\'impose, pas seulement l\'extension. Les applications web peuvent '
       'indiquer l\'éditeur réel.'),
      ('Mise à jour incrémentale', 'Amenez une table versionnée à l\'état d\'une nouvelle '
       'livraison (GeoPackage, shapefile …). Seules les différences sont reprises.'),
  ],
  'conflict_title': 'Des conflits que l\'on voit',
  'conflict_text': 'Lorsque deux personnes ont modifié le même objet, la fenêtre des conflits '
                   'montre l\'état de départ, votre version et l\'autre version côte à côte, sur la '
                   'carte et attribut par attribut. Décidez pour chaque objet, puis appliquez et '
                   'validez en une seule étape. Annuler ne change rien.',
  'conflict_alt': 'La fenêtre des conflits de PgVersion',
  'how_title': 'Comment ça marche',
  'how': [
      ('Installer pgvs', 'Un script SQL met en place le schéma versions avec toutes les fonctions '
       'et tous les rôles. L\'extension peut le faire pour vous. La mise à niveau depuis pgvs 2.x '
       'conserve tout l\'historique.'),
      ('Versionner une table', 'Sélectionnez la couche et cliquez sur « Préparer la couche pour '
       'le versionnement ». L\'extension vérifie la clé primaire et propose une correction si '
       'nécessaire.'),
      ('Modifier et valider', 'Chargez la couche versionnée, modifiez comme d\'habitude et validez '
       'avec un message. Le journal montre qui a modifié quoi et quand.'),
  ],
  'sql_title': 'Aussi sans QGIS',
  'sql_text': 'pgvs est du PL/pgSQL pur dans la base. Chaque fonction s\'utilise directement en '
              'SQL, dans des scripts comme dans des applications web.',
  'docs_title': 'Documentation',
  'docs_text': 'Le manuel décrit l\'installation, le modèle de droits, toutes les fonctions et '
               'chaque outil de l\'extension. Il est aussi intégré à l\'extension (bouton Aide).',
  'docs_link': 'Manuel d\'utilisation',
  'docs_more': 'Partie base de données, droits et fonctions (GitHub, en anglais)',
  'download_title': 'Téléchargement',
  'download_steps': ['Dans QGIS, ouvrez Extensions → Installer/Gérer les extensions.',
                     'Cherchez « PgVersion » et cliquez sur Installer.',
                     'Les outils apparaissent dans la barre d\'outils et sous Base de données → PG Version.'],
  'download_repo': 'Dépôt des extensions QGIS',
  'download_source': 'Code source et signalements sur GitHub',
  'author_title': 'Auteur et support',
  'author_text': 'PgVersion est développé par Dr. Horst Duester, Kappasys. Pour du support, des '
                 'formations ou des adaptations, n\'hésitez pas à prendre contact.',
  'license': 'PgVersion est un logiciel libre sous licence GNU General Public License, version 2 '
             'ou ultérieure.',
 },
 'es': {
  'legend': ['Estado inicial (gris, discontinuo)', 'Mi versión (naranja)', 'Versión del otro editor (azul)'],
  'title': 'PgVersion – control de versiones para tablas PostGIS',
  'description': 'PgVersion y pgvs: versionar tablas PostGIS como código fuente. Revisiones, '
                 'historial, resolución de conflictos y restablecimiento, en QGIS y en SQL.',
  'nav': ['Funciones', 'Conflictos', 'Inicio rápido', 'Documentación', 'Descarga'],
  'lead': 'Control de versiones para tablas PostGIS',
  'hero': 'Varias personas editan los mismos datos. Cada cambio se convierte en una revisión, '
          'cada estado sigue accesible y nadie sobrescribe sin darse cuenta el trabajo de otros.',
  'cta_install': 'Instalar en QGIS',
  'cta_docs': 'Leer el manual',
  'facts': ['QGIS 3.40 – 4.x', 'PostgreSQL 15+ / PostGIS 3', 'Código abierto, GPL'],
  'features_title': 'Qué hace PgVersion',
  'features': [
      ('Vista de trabajo propia', 'Cada editor ve el estado actual junto con sus propios cambios '
       'sin confirmar. Los demás solo los ven después del commit.'),
      ('Revisiones e historial', 'Un commit crea una revisión. Todos los estados se conservan y '
       'pueden mostrarse, compararse, etiquetarse y extraerse.'),
      ('Conflictos visibles', 'Si otra persona cambió el mismo objeto mientras tanto, no se '
       'sobrescribe nada. Usted decide para cada objeto qué versión vale.'),
      ('Restablecer sin pérdidas', 'Vuelva a cualquier revisión. El restablecimiento es una '
       'revisión nueva: el historial intermedio se conserva completo.'),
      ('Cambiar la estructura', 'Añada, renombre o elimine columnas con pgvsalter. El historial '
       'sigue la nueva estructura.'),
      ('Control temporal', 'Una vista temporal con inicio y fin de cada estado reproduce la '
       'evolución de los datos en el controlador temporal de QGIS.'),
      ('Seguro por diseño', 'Los editores solo trabajan a través de la vista de versión. Lo impone '
       'la base de datos, no solo el complemento. Las aplicaciones web pueden indicar el editor '
       'real.'),
      ('Actualización incremental', 'Lleve una tabla versionada al estado de una nueva entrega '
       '(GeoPackage, shapefile …). Solo se toman las diferencias.'),
  ],
  'conflict_title': 'Conflictos que se ven',
  'conflict_text': 'Cuando dos personas cambiaron el mismo objeto, la ventana de conflictos '
                   'muestra el estado inicial, su versión y la otra versión una junto a otra, en el '
                   'mapa y atributo por atributo. Decida para cada objeto y aplique y confirme en un '
                   'solo paso. Cancelar no cambia nada.',
  'conflict_alt': 'La ventana de conflictos de PgVersion',
  'how_title': 'Cómo funciona',
  'how': [
      ('Instalar pgvs', 'Un script SQL crea el esquema versions con todas las funciones y roles. '
       'El complemento puede hacerlo por usted. La actualización desde pgvs 2.x conserva todo el '
       'historial.'),
      ('Versionar una tabla', 'Seleccione la capa y pulse «Preparar la capa para el versionado». '
       'El complemento comprueba la clave primaria y ofrece una corrección si hace falta.'),
      ('Editar y confirmar', 'Cargue la capa versionada, edite como siempre y confirme con un '
       'mensaje. El registro muestra quién cambió qué y cuándo.'),
  ],
  'sql_title': 'También sin QGIS',
  'sql_text': 'pgvs es PL/pgSQL puro en la base de datos. Cada función se usa directamente en '
              'SQL, tanto en scripts como en aplicaciones web.',
  'docs_title': 'Documentación',
  'docs_text': 'El manual describe la instalación, el modelo de permisos, todas las funciones y '
               'cada herramienta del complemento. También está integrado en el complemento '
               '(botón Ayuda).',
  'docs_link': 'Manual de usuario',
  'docs_more': 'Parte de base de datos, permisos y funciones (GitHub, en inglés)',
  'download_title': 'Descarga',
  'download_steps': ['En QGIS, abra Complementos → Administrar e instalar complementos.',
                     'Busque «PgVersion» y pulse Instalar.',
                     'Las herramientas aparecen en la barra de herramientas y en Base de datos → PG Version.'],
  'download_repo': 'Repositorio de complementos de QGIS',
  'download_source': 'Código fuente e incidencias en GitHub',
  'author_title': 'Autor y soporte',
  'author_text': 'PgVersion lo desarrolla Dr. Horst Duester, Kappasys. Para soporte, formación o '
                 'adaptaciones, no dude en ponerse en contacto.',
  'license': 'PgVersion es software libre bajo la GNU General Public License, versión 2 o posterior.',
 },
}
