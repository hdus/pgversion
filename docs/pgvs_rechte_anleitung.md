# pgvs — Rechtesystem: Analyse und Anleitung

## Das Problem

Alle pgvs-Funktionen sind mit `SECURITY INVOKER` definiert. Das bedeutet: 
**jede Funktion läuft mit den Rechten des aufrufenden Users**, nicht mit den 
Rechten der `versions`-Role. 

Wenn ein normaler Datenbankuser `pgvsinit()` aufruft, muss dieser User selbst 
alle nötigen Rechte besitzen — CREATE TABLE, CREATE SEQUENCE, CREATE VIEW, 
INSERT auf `versions.*`-Tabellen usw.

Der leere View ist typischerweise auf **eines dieser zwei Probleme** 
zurückzuführen:

1. Der aufrufende User hat kein SELECT-Recht auf die Log-Tabelle  
   → Der View gibt 0 Zeilen zurück (kein Fehler, nur leer)
2. Der aufrufende User hatte beim `pgvsinit()`-Aufruf keine ausreichenden 
   Rechte → Die initialen Daten wurden nie in die Log-Tabelle geschrieben

---

## Schritt 1 — Diagnose

Führe diese Abfragen als Superuser oder als der User aus, der pgvsinit 
aufgerufen hat:

```sql
-- 1a. Wer bin ich gerade?
SELECT current_user, session_user;

-- 1b. Sind Zeilen in der Log-Tabelle?
SELECT count(*), min(revision), max(revision), bool_and(commit)
FROM versions.public_grenze_so_version_log;

-- 1c. Was sieht der View?
SELECT count(*) FROM public.grenze_so_version;

-- 1d. Welche Rechte hat der aktuelle User auf die Log-Tabelle?
SELECT grantee, privilege_type
FROM information_schema.role_table_grants
WHERE table_schema = 'versions'
  AND table_name   = 'public_grenze_so_version_log'
ORDER BY grantee, privilege_type;

-- 1e. Wem gehört der View?
SELECT viewowner FROM pg_views
WHERE schemaname = 'public'
  AND viewname   = 'grenze_so_version';

-- 1f. Wem gehört die Log-Tabelle?
SELECT tableowner FROM pg_tables
WHERE schemaname = 'versions'
  AND tablename  = 'public_grenze_so_version_log';
```

---

## Schritt 2 — Minimale Rechte für einen normalen User

Damit ein User (`<username>`) pgvs benutzen kann, braucht er:

```sql
-- Als Superuser ausführen

-- 2a. User der versions-Role zuweisen
--     (gibt ihm alle Rechte die versions hat)
GRANT versions TO <username>;

-- 2b. Schema-Zugriff
GRANT USAGE ON SCHEMA versions TO <username>;
GRANT USAGE ON SCHEMA public   TO <username>;

-- 2c. Rechte auf die Metadaten-Tabellen
GRANT SELECT, INSERT, UPDATE, DELETE
    ON versions.version_tables,
       versions.version_tables_logmsg,
       versions.version_tags
    TO <username>;

GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA versions TO <username>;
```

---

## Schritt 3 — Rechte nach pgvsinit setzen

Nach jedem `pgvsinit()` müssen für die neu erstellten Objekte 
(Log-Tabelle, Sequences, Views) explizit Rechte gesetzt werden.  
Das Setup-Script enthält `ALTER DEFAULT PRIVILEGES`, aber diese greifen 
nur für **zukünftig erstellte** Objekte durch den jeweiligen User.

```sql
-- Als Superuser oder als der User der pgvsinit aufgerufen hat:

-- Tabellenname anpassen: <schema>_<tabelle>_version_log
-- View-Name anpassen:    <schema>.<tabelle>_version

-- 3a. Log-Tabelle
GRANT ALL ON TABLE versions.public_grenze_so_version_log TO versions;
GRANT SELECT, INSERT, UPDATE, DELETE 
    ON TABLE versions.public_grenze_so_version_log TO PUBLIC;

-- 3b. Sequences
GRANT USAGE, SELECT, UPDATE 
    ON SEQUENCE versions.public_grenze_so_revision_seq TO versions;
GRANT USAGE, SELECT, UPDATE 
    ON SEQUENCE versions.public_grenze_so_version_log_id_seq TO versions;

-- 3c. Version-View (Lese- und Schreibrechte für INSTEAD OF Trigger)
GRANT ALL ON TABLE public.grenze_so_version      TO versions;
GRANT ALL ON TABLE public.grenze_so_version_time TO versions;

-- 3d. Originaltabelle (pgvscommit schreibt dorthin zurück)
GRANT SELECT, INSERT, UPDATE, DELETE 
    ON TABLE public.grenze_so TO versions;
```

---

## Schritt 4 — Empfehlung: pgvsinit auf SECURITY DEFINER umstellen

Die sauberste Lösung ist, `pgvsinit` (und die anderen DDL-ausführenden 
Funktionen) auf `SECURITY DEFINER` umzustellen. Die Funktion läuft dann 
immer als `versions`-Role, unabhängig davon wer sie aufruft.

```sql
-- Nur pgvsinit, pgvsdrop, pgvsrollback brauchen SECURITY DEFINER
-- (DDL-Operationen: CREATE TABLE, CREATE SEQUENCE, DROP, etc.)
-- Die anderen Funktionen (pgvscommit, pgvscheck etc.) können 
-- SECURITY INVOKER bleiben.

CREATE OR REPLACE FUNCTION versions.pgvsinit(_param1 character varying)
    ...
    SECURITY DEFINER  -- statt SECURITY INVOKER
    ...
```

Wichtig bei `SECURITY DEFINER`: Die Funktion läuft als der User dem sie 
gehört (`versions`). Der `versions`-User muss deshalb Superuser-ähnliche 
Rechte haben oder zumindest:
- `CREATEROLE` — nein, nicht nötig
- `CREATE` auf den Ziel-Schemas
- Alle nötigen Tabellen-/View-/Sequence-Rechte

---

## Schritt 5 — ALTER DEFAULT PRIVILEGES korrekt setzen

Damit zukünftig erstellte Objekte automatisch die richtigen Rechte haben:

```sql
-- Als der User der pgvsinit aufruft (z.B. postgres):
ALTER DEFAULT PRIVILEGES IN SCHEMA versions
    GRANT ALL ON TABLES TO versions;
ALTER DEFAULT PRIVILEGES IN SCHEMA versions
    GRANT USAGE, SELECT, UPDATE ON SEQUENCES TO versions;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
    GRANT ALL ON TABLES TO versions;

-- Als versions-User (für Objekte die versions selbst erstellt):
SET ROLE versions;
ALTER DEFAULT PRIVILEGES IN SCHEMA versions
    GRANT ALL ON TABLES TO PUBLIC;
ALTER DEFAULT PRIVILEGES IN SCHEMA versions
    GRANT USAGE, SELECT ON SEQUENCES TO PUBLIC;
RESET ROLE;
```

---

## Schnell-Checkliste für leeren View

```
[ ] SELECT count(*) FROM versions.public_grenze_so_version_log > 0?
      Nein → pgvsinit hat die Initialdaten nicht eingetragen
             → Rechte beim Aufruf von pgvsinit waren unzureichend
             → pgvsinit neu ausführen nach GRANT versions TO <user>

[ ] View-Owner = 'versions'?
      Nein → ALTER VIEW public.grenze_so_version OWNER TO versions;

[ ] Log-Tabellen-Owner = 'versions'?
      Nein → ALTER TABLE versions.public_grenze_so_version_log OWNER TO versions;

[ ] current_user hat SELECT auf Log-Tabelle?
      Nein → GRANT SELECT ON versions.public_grenze_so_version_log TO <user>;

[ ] SECURITY INVOKER Problem?
      → pgvsinit auf SECURITY DEFINER umstellen (Schritt 4)
```

---

## Warum der View leer ist (technische Erklärung)

Der `grenze_so_version`-View funktioniert so:

```sql
-- UNION 1: Zeilen aus Originaltabelle die current_user NICHT bearbeitet hat
SELECT ... FROM public.grenze_so v
WHERE v.id NOT IN (
    SELECT id FROM versions.public_grenze_so_version_log
    WHERE NOT commit AND project::name = current_user
)

UNION ALL

-- UNION 2: Uncommitted Änderungen von current_user
SELECT ... FROM versions.public_grenze_so_version_log
WHERE project::name = current_user AND NOT commit
```

Wenn die Log-Tabelle leer ist (Initialdaten fehlen), liefert UNION 1 alle 
Zeilen aus der Originaltabelle — **aber nur wenn current_user SELECT-Recht 
auf die Log-Tabelle hat**. Hat er dieses Recht nicht, schlägt die Subquery 
mit einem Berechtigungsfehler fehl oder gibt (je nach PostgreSQL-Version) 
stillschweigend 0 Zeilen zurück.
